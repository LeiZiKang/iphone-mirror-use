import ApplicationServices
import CoreGraphics
import Foundation

/// Serialized engine coordinating all iPhone Mirroring and registered Mac / iOS-on-Mac app operations,
/// per-app persistent `@ref` snapshots, adaptive visual transition settling, and non-stealing input delivery.
/// `MIRROR_USE_TIMING=1` prints per-phase timings to stderr.
enum Timing {
    static let enabled = ProcessInfo.processInfo.environment["MIRROR_USE_TIMING"] != nil
    static func mark(_ label: String, since t0: UInt64) {
        guard enabled else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
        fputs(String(format: "[timing] %@ +%.0fms\n", label, ms), stderr)
    }
}

/// Not an actor: requests for different windows run at the same time (see `LaneGate`); the only
/// shared state, the snapshot caches below, is guarded by `stateLock`.
public final class MirrorEngine: @unchecked Sendable {
    public static let shared = MirrorEngine()
    /// Set by the daemon app so `mirror-use window` can bring up its window.
    nonisolated(unsafe) public static var showWindowHandler: (@Sendable () -> Void)?
    private let modeName: String
    private let activitySink: (any ActivitySink)?
    private var snapshotStores: [String: SnapshotStore] = [:]
    /// Low-res fingerprint of the frame each app's latest snapshot was read from, to tell whether
    /// cached @refs / text= positions still describe what is on screen.
    private var snapshotFingerprints: [String: FrameDiff.Fingerprint] = [:]
    private let stateLock = NSLock()

    /// Written by the daemon for every request (nil only in tests and previews).
    public let audit: AuditLog?
    public let pasteboard: ManagedPasteboard

    public init(modeName: String = "daemon", activitySink: (any ActivitySink)? = nil, audit: AuditLog? = nil, pasteboard: ManagedPasteboard = .shared) {
        self.modeName = modeName; self.activitySink = activitySink; self.audit = audit; self.pasteboard = pasteboard
    }

    /// Who sent the request being handled, as the daemon read it from the socket.
    @TaskLocal public static var caller: CallerIdentity?
    /// The request types into a Mac password field: the glow and the log show only the length.
    @TaskLocal static var passwordInput = false

    static func macFillDetail(_ text: String, focusedSecure: Bool, targetSecure: Bool) -> String {
        focusedSecure || targetSecure ? AuditLog.passwordNote(text.count) : "\(text.count) characters"
    }

    static func changesFocus(_ method: String) -> Bool {
        ["fill", "batch", "pack_run"].contains(method)
    }

    func typesIntoPasswordField(_ req: DaemonRequest) -> Bool {
        guard ["type", "fill", "batch", "pack_run", "clipboard"].contains(req.method), let p = req.paramsJSON,
              let obj = try? JSONSerialization.jsonObject(with: p) as? [String: Any] else { return false }
        let (appPart, _) = WindowLocator.splitWindowSelector(obj["app"] as? String)
        // Write-ahead logs cannot know which field a later click will select.
        guard let target = try? AppRegistry.resolve(appPart) else { return true }
        if target.kind != .iphoneMirroring && Self.changesFocus(req.method) { return true }
        guard target.kind != .iphoneMirroring,
              let app = WindowLocator.runningApplication(for: target) else { return false }
        if AccessibilityText.focusedIsSecure(pid: app.processIdentifier) { return true }
        var refs: [String] = []
        if let t = obj["target"] as? String { refs.append(t) }
        if let steps = obj["actions"] as? [[String: Any]] { refs += steps.compactMap { $0["target"] as? String } }
        refs = refs.filter { $0.hasPrefix("@") }
        guard !refs.isEmpty else { return false }
        stateLock.lock()
        let stores = snapshotStores.filter { $0.key == target.id || $0.key.hasPrefix(target.id + "@") }.map(\.value)
        stateLock.unlock()
        return refs.contains { ref in stores.contains { (try? $0.resolve(target: ref))?.role == "password" } }
    }

    /// What the glow shows for typed text.
    static func typedDetail(_ text: String) -> String {
        passwordInput ? "\(text.count) characters (password field)" : text
    }

    /// Methods too frequent and harmless to log (health checks and the glow's own state).
    static let unaudited: Set<String> = ["ping", "hud_state"]

    /// Records something the daemon or the person did outside a request (Stop button, resume, shutdown).
    /// A failure to write calls the log's `onWriteFailure` (the daemon pauses and alerts).
    public func record(event: String, caller: CallerIdentity?, note: String? = nil, binary: String? = nil) {
        audit?.append(AuditEntry(seq: 0, time: "", event: event, prev: "", caller: caller,
                                 daemonPid: getpid(), daemonBuild: MirrorUseVersion.build, note: note, binary: binary))
    }

    func ensureNotPaused() throws {
        if activitySink?.isPaused() == true {
            throw MirrorUseError.permissionDenied(
                "MirrorUse is paused by the person (Stop). Stop and tell them; only they can resume it, from the MirrorUse menu bar icon or window."
            )
        }
    }

    /// Activities this request started and has not finished yet. When the request fails, each one is
    /// closed with a "failed" event so the glow never keeps saying "working" after an error.
    final class OpenActivities: @unchecked Sendable {
        private let lock = NSLock()
        private var open: [String: (MirrorWindowInfo, String, String)] = [:]
        func started(_ window: MirrorWindowInfo, _ action: String, _ detail: String) {
            lock.lock(); open["\(window.windowID):\(action)"] = (window, action, detail); lock.unlock()
        }
        func finished(_ window: MirrorWindowInfo, _ action: String) {
            lock.lock(); open["\(window.windowID):\(action)"] = nil; lock.unlock()
        }
        func drain() -> [(MirrorWindowInfo, String, String)] {
            lock.lock(); defer { open.removeAll(); lock.unlock() }
            return Array(open.values)
        }
    }
    @TaskLocal static var openActivities: OpenActivities?

    private func emitActivity(
        window: MirrorWindowInfo,
        action: String,
        detail: String,
        clickPoint: PointDTO? = nil,
        phase: String,
        elapsedMs: Int? = nil
    ) {
        if phase == "start" {
            Self.openActivities?.started(window, action, detail)
        } else {
            Self.openActivities?.finished(window, action)
        }
        activitySink?.handleActivity(ActivityEvent(
            caller: Self.caller?.label,
            appId: window.appId,
            appName: window.appName,
            action: action,
            detail: detail,
            windowFrame: window.frame,
            clickPoint: clickPoint,
            phase: phase,
            elapsedMs: elapsedMs,
            windowID: window.windowID,
            cornerRadius: Self.approxCornerRadius(for: window)
        ))
    }

    /// iPhone Mirroring draws the phone screen with the device's display corners (~14% of its width);
    /// regular macOS windows (including iOS-on-Mac apps) use the system window radius.
    static func approxCornerRadius(for window: MirrorWindowInfo) -> Double {
        if window.bundleId == MirrorUseVersion.bundleIdentifier {
            return (window.frame.width * 0.135).rounded()
        }
        return 16
    }

    private func store(for appId: String) -> SnapshotStore {
        stateLock.lock(); defer { stateLock.unlock() }
        if let existing = snapshotStores[appId] {
            return existing
        }
        let loaded = SnapshotStore(appId: appId, loadPersisted: true)
        snapshotStores[appId] = loaded
        return loaded
    }

    private func saveStore(_ store: SnapshotStore) {
        stateLock.lock(); defer { stateLock.unlock() }
        snapshotStores[store.appId] = store
    }

    private func fingerprint(for appId: String) -> FrameDiff.Fingerprint? {
        stateLock.lock(); defer { stateLock.unlock() }
        return snapshotFingerprints[appId]
    }

    /// Mac app windows: a signature of their Accessibility text taken before an action, so settle can
    /// tell that the app reacted even when few pixels change (a sidebar in a large Xcode window).
    private var axSignatures: [UInt32: Int] = [:]

    private static func axSignature(_ window: MirrorWindowInfo) -> Int {
        var hasher = Hasher()
        for item in AccessibilitySnapshot.readItems(in: window, budget: 0.5) {
            hasher.combine(item.text)
            hasher.combine(Int(item.box.y / 4))
        }
        return hasher.finalize()
    }

    private func isMacApp(_ window: MirrorWindowInfo) -> Bool {
        AppRegistry.load().apps.first { $0.id == window.appId }?.kind == .macosApp
    }

    /// State before an action, for settle: the frame fingerprint, plus the Accessibility signature for
    /// Mac apps.
    private func captureBefore(_ win: MirrorWindowInfo) async -> FrameDiff.Fingerprint? {
        if isMacApp(win) {
            let sig = Self.axSignature(win)
            stateLock.withLock { axSignatures[win.windowID] = sig }
        }
        return try? await ScreenCapturer.captureFingerprint(window: win)
    }

    /// Mac apps: waits until the Accessibility text differs from before the action and then holds
    /// still for ~300 ms (Xcode updates its tree a moment after drawing). Falls back to pixels for
    /// content Accessibility can't see. Returns whether anything changed.
    private func waitUntilSettledMacApp(window: MirrorWindowInfo, before: Int, baseline: FrameDiff.Fingerprint, timeoutMs: Int) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        var last = before
        var changedAt: UInt64?
        while DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 150_000_000)
            let sig = Self.axSignature(window)
            let now = DispatchTime.now().uptimeNanoseconds
            if sig != last { last = sig; changedAt = sig != before ? now : nil; continue }
            if let at = changedAt, now - at >= 300_000_000 { return true }
        }
        if changedAt != nil { return true }
        if let now = try? await ScreenCapturer.captureFingerprint(window: window) { return now.difference(from: baseline) >= 0.012 }
        return false
    }

    private func setFingerprint(_ fp: FrameDiff.Fingerprint, for appId: String) {
        stateLock.lock(); defer { stateLock.unlock() }
        snapshotFingerprints[appId] = fp
    }

    /// Resolves `app` (optionally `"app@window"`) to its config and window. For Mac apps, which can
    /// have several windows, the returned config's `id` names the window too ("xcode@33394"), so each
    /// window keeps its own @refs.
    private func resolveTarget(_ app: String?) throws -> (target: AppTargetConfig, window: MirrorWindowInfo) {
        let (appPart, selector) = WindowLocator.splitWindowSelector(app)
        var target = try AppRegistry.resolve(appPart)
        if ProtectedApps.isProtected(bundleID: target.bundleId, appName: target.name) {
            throw ProtectedApps.refusal(target.name)
        }
        let win = try WindowLocator.locateWindow(for: target, window: selector)
        if ProtectedApps.isProtected(bundleID: win.bundleId, appName: win.appName) {
            throw ProtectedApps.refusal(win.appName)
        }
        if target.kind == .macosApp || selector != nil {
            target.id = "\(target.id)@\(win.windowID)"
        }
        return (target, win)
    }

    /// Lane keys for a request: its window, plus the whole app for commands that act through the
    /// app's main window (menus and keys in a Mac app with several windows).
    private func laneKeys(method: String, paramsJSON: Data?) -> [String] {
        let laned: Set<String> = ["snapshot", "screenshot", "ocr", "click", "fill", "swipe", "scroll", "type", "key",
                                  "click_text", "wait_text", "wait_change", "batch", "pack_run", "menu", "clipboard"]
        guard laned.contains(method) else { return [] }
        let params = paramsJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if method == "clipboard", (params?["action"] as? String)?.lowercased() != "paste" { return [] }
        guard let (target, win) = try? resolveTarget(params?["app"] as? String) else { return [] }
        var keys = ["window:\(win.pid):\(win.windowID)"]
        // Mac app actions briefly make their window the app's active one: one at a time per app.
        if target.kind == .macosApp, ["menu", "key", "click", "fill", "type", "swipe", "scroll", "click_text", "batch", "pack_run", "clipboard"].contains(method) {
            keys.append("app:\(win.pid)")
        }
        if Self.requestNeedsPasteboardLane(method: method, target: target, params: params) {
            keys.append("pasteboard")
        }
        // Anything that really takes the front (a brief foreground command, an iPhone scroll) runs
        // one at a time across all apps.
        let wantsFront = params?["foreground"] as? Bool == true
            || ((params?["actions"] as? [[String: Any]])?.contains { $0["foreground"] as? Bool == true } ?? false)
            || (method == "scroll" && target.kind == .iphoneMirroring)
        if wantsFront { keys.append("foreground") }
        return keys
    }

    // MARK: - App Registry Commands

    public func listApps() -> [AppStatusEntry] {
        let reg = AppRegistry.load()
        // apps.json can be edited by hand: never report a protected app's windows.
        return reg.apps.filter { !ProtectedApps.isProtected(bundleID: $0.bundleId, appName: $0.name) }.map { cfg in
            let running = WindowLocator.runningApplication(for: cfg) != nil
            let win = try? WindowLocator.locateWindow(for: cfg)
            return AppStatusEntry(
                id: cfg.id,
                name: cfg.name,
                bundleId: cfg.bundleId,
                kind: cfg.kind,
                scrollMode: cfg.scrollMode,
                running: running,
                windowFound: win != nil,
                window: win,
                defaultPackId: cfg.defaultPackId
            )
        }
    }

    public func discoverApps() -> [DiscoveredAppEntry] {
        ProtectedApps.withoutProtected(AppRegistry.discoverRunningApps())
    }

    public func status(app: String? = nil, checkScreenState: Bool = true) async -> StatusResponse {
        let perms = WindowLocator.permissions()
        let (appPart, selector) = WindowLocator.splitWindowSelector(app)
        var target: AppTargetConfig
        do {
            target = try AppRegistry.resolve(appPart)
        } catch {
            return StatusResponse(
                mode: modeName,
                appId: app ?? "unknown",
                appName: app ?? "unknown",
                running: false,
                screenState: .unknown,
                stateHint: error.localizedDescription,
                window: nil,
                permissions: perms,
                homeIndicatorSafeMaxY: nil,
                activeSnapshotId: 0
            )
        }

        if ProtectedApps.isProtected(bundleID: target.bundleId, appName: target.name) {
            return StatusResponse(
                mode: modeName, appId: target.id, appName: target.name, running: false, screenState: .unknown,
                stateHint: ProtectedApps.refusal(target.name).localizedDescription, window: nil, permissions: perms,
                homeIndicatorSafeMaxY: nil, activeSnapshotId: 0
            )
        }
        let currentStore = store(for: target.id)
        guard WindowLocator.runningApplication(for: target) != nil else {
            return StatusResponse(
                mode: modeName,
                appId: target.id,
                appName: target.name,
                running: false,
                screenState: .notRunning,
                stateHint: "\(target.name) is not running.",
                window: nil,
                permissions: perms,
                homeIndicatorSafeMaxY: nil,
                activeSnapshotId: currentStore.currentSnapshotId
            )
        }

        let windows = target.kind == .macosApp ? try? WindowLocator.listWindows(for: target) : nil
        let win: MirrorWindowInfo
        do {
            win = try WindowLocator.locateWindow(for: target, window: selector)
        } catch {
            var res = StatusResponse(
                mode: modeName,
                appId: target.id,
                appName: target.name,
                running: true,
                screenState: .windowNotFound,
                stateHint: selector != nil ? readableError(error)
                    : "\(target.name) is running, but no normal window was found (it may be minimized).",
                window: nil,
                permissions: perms,
                homeIndicatorSafeMaxY: nil,
                activeSnapshotId: currentStore.currentSnapshotId
            )
            res.windows = windows
            return res
        }
        if target.kind == .macosApp || selector != nil { target.id = "\(target.id)@\(win.windowID)" }

        var state: MirrorScreenState = .ready
        var hint: String? = nil
        if checkScreenState && perms.screenRecording {
            if target.kind == .iphoneMirroring,
               let raw = try? await ScreenCapturer.captureRaw(window: win, scale: 1.0),
               let ocr = try? VisionOCR.recognize(in: raw.image, window: win, fast: false) {
                state = ocr.screenState
                hint = ocr.stateHint
            }
        } else if !perms.screenRecording {
            state = .unknown
            hint = "Grant Screen Recording permission to inspect screen state and capture screenshots."
        }

        return StatusResponse(
            mode: modeName,
            appId: target.id,
            appName: target.name,
            running: true,
            screenState: state,
            stateHint: hint,
            window: win,
            permissions: perms,
            homeIndicatorSafeMaxY: max(0, win.frame.height - target.homeIndicatorInset),
            activeSnapshotId: store(for: target.id).currentSnapshotId,
            windows: windows
        )
    }

    public func snapshot(_ options: SnapshotOptions = SnapshotOptions()) async throws -> SnapshotResult {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (target, win) = try resolveTarget(options.app)
        Timing.mark("resolve", since: t0)
        emitActivity(window: win, action: "snapshot", detail: "reading screen", phase: "start")
        Timing.mark("hud-start", since: t0)
        let ocrScale = options.fast ? 1.0 : max(1.5, min(win.backingScale, 2.0))
        // Mac apps: read everything from Accessibility (exact text, ~50 ms) unless OCR is requested
        // or Accessibility shows almost nothing; the frame is still fingerprinted for stale-ref checks.
        if target.kind == .macosApp, options.ocr != true {
            let fpTask = Task { try? await ScreenCapturer.captureFingerprint(window: win) }
            let items = AccessibilitySnapshot.readItems(in: win)
            Timing.mark("ax-read(\(items.count))", since: t0)
            if items.count >= 3 {
                if let fp = await fpTask.value { setFingerprint(fp, for: target.id) }
                let ocr = OCRResult(windowWidth: win.frame.width, windowHeight: win.frame.height,
                                    screenState: .ready, stateHint: nil, items: items)
                return try await finishSnapshot(options: options, target: target, win: win, ocr: ocr, raw: nil, ocrScale: ocrScale, t0: t0)
            }
        }
        // iOS-on-Mac / Mac apps: read labeled controls from Accessibility while OCR runs.
        let axTask: Task<[AccessibilitySnapshot.Control], Never>? = target.kind == .iphoneMirroring
            ? nil
            : Task.detached(priority: .userInitiated) { AccessibilitySnapshot.controls(in: win) }
        let raw = try await ScreenCapturer.captureRaw(window: win, scale: ocrScale)
        Timing.mark("capture", since: t0)
        var ocr = try VisionOCR.recognize(in: raw.image, window: win, fast: options.fast)
        Timing.mark("ocr", since: t0)
        if target.kind == .macosApp {
            // OCR requested for a Mac app: Accessibility text first, OCR adds what it can't see.
            let axItems = AccessibilitySnapshot.readItems(in: win)
            let extra = ocr.items.filter { item in
                !axItems.contains { CGRect(x: $0.box.x, y: $0.box.y, width: $0.box.width, height: $0.box.height)
                    .insetBy(dx: -2, dy: -2).contains(CGPoint(x: item.center.x, y: item.center.y)) }
            }
            ocr = OCRResult(windowWidth: ocr.windowWidth, windowHeight: ocr.windowHeight,
                            screenState: ocr.screenState, stateHint: ocr.stateHint,
                            items: (axItems + extra).sorted { abs($0.box.y - $1.box.y) > 6 ? $0.box.y < $1.box.y : $0.box.x < $1.box.x })
        } else if let axTask {
            let controls = await axTask.value
            ocr = OCRResult(
                windowWidth: ocr.windowWidth, windowHeight: ocr.windowHeight,
                screenState: ocr.screenState, stateHint: ocr.stateHint,
                items: AccessibilitySnapshot.merge(ocr: ocr.items, controls: controls)
            )
            Timing.mark("ax-merge(\(controls.count))", since: t0)
        }
        if let fp = FrameDiff.compute(from: raw.image) { setFingerprint(fp, for: target.id) }
        return try await finishSnapshot(options: options, target: target, win: win, ocr: ocr, raw: raw, ocrScale: ocrScale, t0: t0)
    }

    private func finishSnapshot(
        options: SnapshotOptions, target: AppTargetConfig, win: MirrorWindowInfo, ocr: OCRResult,
        raw: RawCapture?, ocrScale: Double, t0: UInt64
    ) async throws -> SnapshotResult {
        var st = store(for: target.id)
        let draft = st.build(
            from: ocr,
            window: win,
            homeIndicatorInset: target.homeIndicatorInset,
            screenshot: nil,
            elapsedMs: 0
        )
        saveStore(st)

        var shot: ScreenshotResult? = nil
        if options.withScreenshot {
            let shotOpts = ScreenshotOptions(
                app: options.app,
                scale: options.scale,
                format: options.format,
                quality: options.quality,
                crop: nil,
                grid: options.grid,
                gridStep: 50,
                annotate: options.annotate,
                outPath: options.outPath,
                includeBase64: options.includeBase64,
                detectState: false
            )
            let reuseRaw = raw.flatMap { abs(options.scale - ocrScale) < 0.05 ? $0 : nil }
            shot = try await ScreenCapturer.capture(
                window: win,
                options: shotOpts,
                preCaptured: reuseRaw,
                annotationNodes: options.annotate ? draft.nodes : nil
            )
        }

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
        emitActivity(window: win, action: "snapshot", detail: "\(draft.nodes.count) nodes", phase: "finish", elapsedMs: elapsedMs)
        return SnapshotResult(
            appId: target.id,
            appName: target.name,
            snapshotId: draft.snapshotId,
            capturedAt: draft.capturedAt,
            windowWidth: draft.windowWidth,
            windowHeight: draft.windowHeight,
            safeMaxY: draft.safeMaxY,
            screenState: target.kind == .iphoneMirroring ? draft.screenState : .ready,
            stateHint: target.kind == .iphoneMirroring ? draft.stateHint : nil,
            text: draft.text,
            nodes: draft.nodes,
            screenshot: shot,
            elapsedMs: elapsedMs
        )
    }

    public func screenshot(_ options: ScreenshotOptions) async throws -> ScreenshotResult {
        let (target, win) = try resolveTarget(options.app)
        var nodes: [SnapshotNode]? = nil
        var preCaptured: RawCapture? = nil

        if options.annotate {
            let raw = try await ScreenCapturer.captureRaw(window: win, scale: max(1.5, min(win.backingScale, 2.0)))
            let ocr = try VisionOCR.recognize(in: raw.image, window: win, fast: false)
            var st = store(for: target.id)
            let snap = st.build(
                from: ocr,
                window: win,
                homeIndicatorInset: target.homeIndicatorInset,
                screenshot: nil,
                elapsedMs: 0
            )
            saveStore(st)
            nodes = snap.nodes
            if abs(options.scale - max(1.5, min(win.backingScale, 2.0))) < 0.05 && options.crop == nil {
                preCaptured = raw
            }
        }

        return try await ScreenCapturer.capture(
            window: win,
            options: options,
            preCaptured: preCaptured,
            annotationNodes: nodes
        )
    }

    public func ocr(_ request: OCRRequest) async throws -> OCRResult {
        let (_, win) = try resolveTarget(request.app)
        let raw = try await ScreenCapturer.captureRaw(window: win, scale: request.fast ? 1.0 : max(1.5, win.backingScale))

        if let crop = request.crop, crop.count == 4 {
            let x1 = max(0, min(crop[0], win.frame.width))
            let y1 = max(0, min(crop[1], win.frame.height))
            let x2 = max(0, min(crop[2], win.frame.width))
            let y2 = max(0, min(crop[3], win.frame.height))
            guard x2 > x1 + 1, y2 > y1 + 1 else {
                throw MirrorUseError.invalidArgument("Invalid OCR crop rectangle.")
            }
            let sx = Double(raw.image.width) / win.frame.width
            let sy = Double(raw.image.height) / win.frame.height
            let pxRect = CGRect(
                x: floor(x1 * sx),
                y: floor(y1 * sy),
                width: max(1, ceil((x2 - x1) * sx)),
                height: max(1, ceil((y2 - y1) * sy))
            )
            guard let cropped = raw.image.cropping(to: pxRect) else {
                throw MirrorUseError.captureFailed("Failed to crop image for OCR.")
            }
            return try VisionOCR.recognize(
                in: cropped,
                window: win,
                cropOrigin: CGPoint(x: x1, y: y1),
                cropLogicalSize: CGSize(width: x2 - x1, height: y2 - y1),
                query: request.query,
                caseSensitive: request.caseSensitive,
                fast: request.fast
            )
        }

        return try VisionOCR.recognize(
            in: raw.image,
            window: win,
            query: request.query,
            caseSensitive: request.caseSensitive,
            fast: request.fast
        )
    }

    // MARK: - Target Resolution (`@ref`, `text=...`, or `(x, y)`)

    private func checkTypedTextVisible(_ text: String, in receipt: ActionReceipt, usedPaste: Bool = false) -> ActionReceipt {
        guard let snap = receipt.snapshot else { return receipt }
        guard !Self.isTypedTextVisible(text, in: snap.nodes) else { return receipt }
        let needle = String(text.filter { !$0.isWhitespace }.prefix(8))
        return receipt.with(warning: Self.iPhoneTypingWarning(needle, usedPaste: usedPaste))
    }

    /// Share of characters two short strings have in common (0...1), for tolerating OCR misreads.
    static func textSimilarity(_ a: String, _ b: String) -> Double {
        let ca = Array(a), cb = Array(b)
        guard !ca.isEmpty, !cb.isEmpty else { return 0 }
        var pool = cb
        var common = 0
        for ch in ca { if let i = pool.firstIndex(of: ch) { pool.remove(at: i); common += 1 } }
        return Double(common) / Double(max(ca.count, cb.count))
    }

    /// A plain tap on a Mac / iOS-on-Mac app presses the control through Accessibility when there is one
    /// (synthetic mouse events are ignored by some UIKit controls); everything else uses mouse events.
    private func tap(target: AppTargetConfig, window: MirrorWindowInfo, request: ClickRequest, expectedLabel: String? = nil) throws -> ActionReceipt {
        let plainTap = request.clicks <= 1 && request.holdMs < 300 && request.button.lowercased() != "right"
        func deliver() throws -> ActionReceipt {
            if target.kind != .iphoneMirroring, plainTap,
               let pressed = try BackgroundInput.pressViaAccessibility(window: window, request: request, expectedLabel: expectedLabel) {
                return pressed
            }
            return try BackgroundInput.click(window: window, request: request)
        }
        // A background Mac app (Xcode) flips a control's state on AXPress but only applies it once it
        // is active, so the press happens while it treats this window as its active one.
        if target.kind == .macosApp {
            if request.foreground == true { return try BackgroundInput.inForeground(window: window) { try deliver() } }
            return try BackgroundInput.withMainWindow(window, refuseWhileInUse: false, restoreDelayUs: 200_000) { try deliver() }
        }
        return try deliver()
    }

    private func item(from node: SnapshotNode) -> OCRItem {
        OCRItem(text: node.text, confidence: node.confidence, box: node.box, center: node.center, role: node.role)
    }

    /// ~20-60 ms check that the window still looks like the frame the latest snapshot was read from.
    private func screenUnchangedSinceSnapshot(appId: String, appParam: String?) async -> Bool {
        guard let saved = fingerprint(for: appId),
              let (_, win) = try? resolveTarget(appParam),
              let now = try? await ScreenCapturer.captureFingerprint(window: win) else { return false }
        let diff = now.difference(from: saved)
        if Timing.enabled { fputs(String(format: "[timing] screen diff since snapshot = %.4f\n", diff), stderr) }
        return diff < 0.015
    }

    private func resolveTargetPoint(
        appId: String,
        appParam: String?,
        target: String?,
        occurrence: Int,
        x: Double?,
        y: Double?,
        normalized: Bool
    ) async throws -> (x: Double, y: Double, normalized: Bool, matched: OCRItem?) {
        if let t = target, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            let st = store(for: appId)
            let isRef = trimmed.hasPrefix("@") || trimmed.lowercased().hasPrefix("ref=")
            let unchanged = await screenUnchangedSinceSnapshot(appId: appId, appParam: appParam)

            if isRef {
                let node = try st.resolve(target: trimmed, occurrence: occurrence)
                if unchanged {
                    return (node.center.x, node.center.y, false, item(from: node))
                }
                // The screen changed since that snapshot: find the same text again, nearest to where it was,
                // instead of tapping a position that may now hold something else.
                let oldSnapshot = st.currentSnapshotId
                _ = try await snapshot(SnapshotOptions(app: appParam, fast: false, withScreenshot: false))
                let fresh = store(for: appId).nodes
                var candidates = fresh.filter { $0.text == node.text }
                if candidates.isEmpty {
                    // OCR can read a character differently between frames: accept a close match near the old spot.
                    candidates = fresh.filter {
                        hypot($0.center.x - node.center.x, $0.center.y - node.center.y) < 40
                            && Self.textSimilarity($0.text, node.text) >= 0.6
                    }
                }
                guard let moved = candidates.min(by: {
                    hypot($0.center.x - node.center.x, $0.center.y - node.center.y)
                        < hypot($1.center.x - node.center.x, $1.center.y - node.center.y)
                }) else {
                    throw MirrorUseError.textNotFound(
                        "\(trimmed) (\"\(node.text)\") is no longer on screen: it changed since snapshot #\(oldSnapshot). Read the new snapshot and pick again."
                    )
                }
                return (moved.center.x, moved.center.y, false, item(from: moved))
            }
            if unchanged, let cached = try? st.resolve(target: trimmed, occurrence: occurrence) {
                return (cached.center.x, cached.center.y, false, item(from: cached))
            }
            _ = try await snapshot(SnapshotOptions(app: appParam, fast: false, withScreenshot: false))
            let fresh = try store(for: appId).resolve(target: trimmed, occurrence: occurrence)
            return (fresh.center.x, fresh.center.y, false, item(from: fresh))
        }

        guard let rx = x, let ry = y else {
            throw MirrorUseError.invalidArgument("Provide either 'target' (@ref or text=...) or both 'x' and 'y' coordinates.")
        }
        return (rx, ry, normalized, nil)
    }

    public func click(_ request: ClickRequest) async throws -> ActionReceipt {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (target, win) = try resolveTarget(request.app)
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (await captureBefore(win)) : nil

        let resolved = try await resolveTargetPoint(
            appId: target.id,
            appParam: request.app,
            target: request.target,
            occurrence: request.occurrence,
            x: request.x,
            y: request.y,
            normalized: request.normalized
        )
        let localPt = PointDTO(
            x: resolved.normalized ? resolved.x * win.frame.width : resolved.x,
            y: resolved.normalized ? resolved.y * win.frame.height : resolved.y
        )
        let label = resolved.matched?.text ?? request.target ?? "\(Int(round(localPt.x))),\(Int(round(localPt.y)))"
        emitActivity(window: win, action: "click", detail: label, clickPoint: localPt, phase: "start")

        let concrete = ClickRequest(
            app: request.app,
            x: resolved.x,
            y: resolved.y,
            normalized: resolved.normalized,
            clicks: request.clicks,
            button: request.button,
            holdMs: request.holdMs
        )
        var concreteWithMode = concrete
        concreteWithMode.foreground = request.foreground
        let raw = try tap(target: target, window: win, request: concreteWithMode, expectedLabel: resolved.matched?.text)
        let detail = resolved.matched.map { "app=\(target.id) target=\"\($0.text)\" \(raw.detail)" } ?? "app=\(target.id) \(raw.detail)"
        let base = ActionReceipt(
            ok: raw.ok,
            action: raw.action,
            detail: detail,
            focusStolen: raw.focusStolen,
            cursorMoved: raw.cursorMoved,
            frontmostAppBefore: raw.frontmostAppBefore,
            frontmostAppAfter: raw.frontmostAppAfter,
            deliveryMethod: raw.deliveryMethod,
            matchedItem: resolved.matched
        )
        let finalReceipt = try await finalize(
            appParam: request.app,
            receipt: base,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
        emitActivity(window: win, action: "click", detail: label, phase: "finish", elapsedMs: finalReceipt.elapsedMs)
        return finalReceipt
    }

    public func fill(_ request: FillRequest) async throws -> ActionReceipt {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (target, win) = try resolveTarget(request.app)
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (await captureBefore(win)) : nil

        let resolved = try await resolveTargetPoint(
            appId: target.id,
            appParam: request.app,
            target: request.target,
            occurrence: request.occurrence,
            x: request.x,
            y: request.y,
            normalized: request.normalized
        )
        let localPt = PointDTO(
            x: resolved.normalized ? resolved.x * win.frame.width : resolved.x,
            y: resolved.normalized ? resolved.y * win.frame.height : resolved.y
        )
        var fillDetail = target.kind == .iphoneMirroring ? Self.typedDetail(request.text) : "\(request.text.count) characters"
        emitActivity(window: win, action: "fill", detail: fillDetail, clickPoint: localPt, phase: "start")

        let typeRequest = TypeRequest(
            app: request.app, text: request.text, pressEnter: request.pressEnter,
            clearFirst: request.clearFirst, charDelayMs: request.charDelayMs,
            clearLength: resolved.matched?.text.count, inputMode: request.inputMode
        )
        let usePaste = Self.shouldUseManagedPaste(target: target, text: request.text, mode: request.inputMode)
        let focusDelayNs = UInt64(max(60, min(request.focusDelayMs, 3_000))) * 1_000_000
        let clickRequest = ClickRequest(app: request.app, x: resolved.x, y: resolved.y, normalized: resolved.normalized, clicks: 1, holdMs: 40)
        let clickReceipt: ActionReceipt
        let typeReceipt: ActionReceipt
        if target.kind == .iphoneMirroring {
            clickReceipt = try BackgroundInput.click(window: win, request: clickRequest)
            try await Task.sleep(nanoseconds: focusDelayNs)
            typeReceipt = usePaste
                ? try BackgroundInput.pasteText(window: win, target: target, request: typeRequest, pasteboard: pasteboard)
                : try BackgroundInput.typeText(window: win, request: typeRequest)
        } else {
            let local = CGPoint(x: localPt.x, y: localPt.y)
            var field = AccessibilityText.element(at: local, in: win)
            if field == nil || usePaste {
                clickReceipt = try tap(target: target, window: win, request: clickRequest)
                try await Task.sleep(nanoseconds: focusDelayNs)
                field = AccessibilityText.waitForFocusedElement(pid: win.pid, timeout: usePaste ? 0.5 : 1.5)
                    ?? AccessibilityText.element(at: local, in: win)
            } else {
                clickReceipt = ActionReceipt(
                    ok: true, action: "focus", detail: "AX text field at point",
                    focusStolen: false, cursorMoved: false,
                    frontmostAppBefore: WindowLocator.frontmostAppName(), frontmostAppAfter: WindowLocator.frontmostAppName(),
                    deliveryMethod: "AX"
                )
            }
            fillDetail = Self.macFillDetail(request.text,
                                            focusedSecure: AccessibilityText.focusedIsSecure(pid: win.pid),
                                            targetSecure: AccessibilityText.secureElement(field))
            typeReceipt = usePaste
                ? try BackgroundInput.pasteText(window: win, target: target, request: typeRequest, element: field, pasteboard: pasteboard)
                : try BackgroundInput.typeTextViaAccessibility(window: win, element: field, request: typeRequest)
        }

        let label = resolved.matched.map { "\"\($0.text)\" " } ?? ""
        let base = ActionReceipt(
            ok: true, action: "fill",
            detail: "app=\(target.id) \(label)(\(Int(round(resolved.x))),\(Int(round(resolved.y)))) len=\(request.text.count) enter=\(request.pressEnter)",
            focusStolen: clickReceipt.focusStolen || typeReceipt.focusStolen,
            cursorMoved: clickReceipt.cursorMoved || typeReceipt.cursorMoved,
            frontmostAppBefore: clickReceipt.frontmostAppBefore,
            frontmostAppAfter: typeReceipt.frontmostAppAfter,
            deliveryMethod: typeReceipt.deliveryMethod,
            matchedItem: resolved.matched, warning: typeReceipt.warning
        )
        let finalReceipt = try await finalize(
            appParam: request.app, receipt: base, startedAtNs: t0, window: win, beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs, settle: request.settle, observe: request.observe, screenshotOptions: request.screenshotOptions
        )
        emitActivity(window: win, action: "fill", detail: fillDetail, phase: "finish", elapsedMs: finalReceipt.elapsedMs)
        return target.kind == .iphoneMirroring ? checkTypedTextVisible(request.text, in: finalReceipt, usedPaste: usePaste) : finalReceipt
    }

    public func swipe(_ request: SwipeRequest) async throws -> ActionReceipt {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (_, win) = try resolveTarget(request.app)
        emitActivity(window: win, action: "swipe", detail: "\(Int(request.x1)),\(Int(request.y1))->\(Int(request.x2)),\(Int(request.y2))", phase: "start")
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (await captureBefore(win)) : nil
        let receipt = try BackgroundInput.swipe(window: win, request: request)
        let finalReceipt = try await finalize(
            appParam: request.app,
            receipt: receipt,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
        emitActivity(window: win, action: "swipe", detail: "done", phase: "finish", elapsedMs: finalReceipt.elapsedMs)
        return finalReceipt
    }

    public func scroll(_ request: ScrollRequest) async throws -> ActionReceipt {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (target, win) = try resolveTarget(request.app)
        let dirLabel = request.direction ?? (request.deltaY < 0 ? "down" : "up")
        emitActivity(window: win, action: "scroll", detail: dirLabel, phase: "start")
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (await captureBefore(win)) : nil
        let receipt = try BackgroundInput.scroll(window: win, target: target, request: request)
        let finalReceipt = try await finalize(
            appParam: request.app,
            receipt: receipt,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
        emitActivity(window: win, action: "scroll", detail: dirLabel, phase: "finish", elapsedMs: finalReceipt.elapsedMs)
        return finalReceipt
    }

    public func typeText(_ request: TypeRequest) async throws -> ActionReceipt {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (target, win) = try resolveTarget(request.app)
        let usePaste = Self.shouldUseManagedPaste(target: target, text: request.text, mode: request.inputMode)
        let secure = target.kind != .iphoneMirroring && AccessibilityText.focusedIsSecure(pid: win.pid)
        let detail = secure ? AuditLog.passwordNote(request.text.count) : Self.typedDetail(request.text)
        let activityKind = usePaste ? "paste" : "type"
        emitActivity(window: win, action: activityKind, detail: detail, phase: "start")
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (await captureBefore(win)) : nil
        let receipt: ActionReceipt
        if usePaste {
            receipt = try BackgroundInput.pasteText(window: win, target: target, request: request, pasteboard: pasteboard)
        } else {
            receipt = target.kind == .iphoneMirroring
                ? try BackgroundInput.typeText(window: win, request: request)
                : try BackgroundInput.typeTextViaAccessibility(window: win, element: nil, request: request)
        }
        let finalReceipt = try await finalize(
            appParam: request.app, receipt: receipt, startedAtNs: t0, window: win, beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs, settle: request.settle, observe: request.observe, screenshotOptions: request.screenshotOptions
        )
        emitActivity(window: win, action: activityKind, detail: detail, phase: "finish", elapsedMs: finalReceipt.elapsedMs)
        if target.kind == .iphoneMirroring, finalReceipt.snapshot == nil {
            if let snap = try? await snapshot(SnapshotOptions(app: request.app, fast: false, withScreenshot: false)),
               !Self.isTypedTextVisible(request.text, in: snap.nodes) {
                let needle = String(request.text.filter { !$0.isWhitespace }.prefix(8))
                return finalReceipt.with(warning: Self.iPhoneTypingWarning(needle, usedPaste: usePaste))
            }
            return finalReceipt
        }
        return target.kind == .iphoneMirroring ? checkTypedTextVisible(request.text, in: finalReceipt, usedPaste: usePaste) : finalReceipt
    }

    public func pressKey(_ request: KeyRequest) async throws -> ActionReceipt {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (target, win) = try resolveTarget(request.app)
        emitActivity(window: win, action: "key", detail: request.key, phase: "start")
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (await captureBefore(win)) : nil
        let receipt: ActionReceipt
        if target.kind == .macosApp {
            receipt = request.foreground == true
                ? try BackgroundInput.pressKeyInMacAppForeground(window: win, request: request)
                : try BackgroundInput.pressKeyInMacApp(window: win, request: request)
        } else {
            receipt = try BackgroundInput.pressKey(window: win, request: request, hardwareEvents: target.kind != .iphoneMirroring)
        }
        let finalReceipt = try await finalize(
            appParam: request.app,
            receipt: receipt,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
        emitActivity(window: win, action: "key", detail: request.key, phase: "finish", elapsedMs: finalReceipt.elapsedMs)
        return finalReceipt
    }

    /// Mac apps: press a menu item by path for the target window ("Product > Build").
    public func menu(_ request: MenuRequest) async throws -> ActionReceipt {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (target, win) = try resolveTarget(request.app)
        guard target.kind != .iphoneMirroring else {
            throw MirrorUseError.invalidArgument("menu is for Mac apps; on iPhone Mirroring use key (home, app_switcher, spotlight).")
        }
        emitActivity(window: win, action: "menu", detail: request.path, phase: "start")
        let settle = request.settle ?? false
        let beforeFP: FrameDiff.Fingerprint? = settle ? (await captureBefore(win)) : nil
        let receipt = request.foreground == true
            ? try BackgroundInput.pressMenuInForeground(window: win, path: request.path)
            : try BackgroundInput.pressMenu(window: win, path: request.path)
        let finalReceipt = try await finalize(
            appParam: request.app, receipt: receipt, startedAtNs: t0, window: win, beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs ?? 0, settle: settle, observe: request.observe ?? .none, screenshotOptions: nil
        )
        emitActivity(window: win, action: "menu", detail: request.path, phase: "finish", elapsedMs: finalReceipt.elapsedMs)
        return finalReceipt
    }

    public func clickText(_ request: ClickTextRequest) async throws -> ActionReceipt {
        let selector = request.exact ? "text=\"\(request.query)\"" : "text=\(request.query)"
        return try await click(ClickRequest(
            app: request.app,
            target: selector,
            occurrence: request.occurrence,
            clicks: request.clicks,
            holdMs: request.holdMs,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        ))
    }

    public func waitForText(_ request: WaitTextRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let deadline = Date().addingTimeInterval(Double(max(200, request.timeoutMs)) / 1000.0)
        let pollNs = UInt64(max(120, request.pollIntervalMs)) * 1_000_000
        let frontBefore = WindowLocator.frontmostAppName()

        while true {
            try ensureNotPaused() // Stop ends a wait too
            let res = try await ocr(OCRRequest(app: request.app, query: request.query, caseSensitive: false, fast: false))
            let found = !res.items.isEmpty
            if (!request.disappear && found) || (request.disappear && !found) {
                let (_, win) = try resolveTarget(request.app)
                let base = ActionReceipt(
                    ok: true,
                    action: request.disappear ? "wait_text_disappear" : "wait_text",
                    detail: request.disappear
                        ? "text \"\(request.query)\" disappeared"
                        : "found \"\(res.items.first?.text ?? request.query)\"",
                    focusStolen: false,
                    cursorMoved: false,
                    frontmostAppBefore: frontBefore,
                    frontmostAppAfter: WindowLocator.frontmostAppName(),
                    deliveryMethod: "ScreenCaptureKit+Vision",
                    matchedItem: res.items.first
                )
                return try await finalize(
                    appParam: request.app,
                    receipt: base,
                    startedAtNs: t0,
                    window: win,
                    beforeFP: nil,
                    waitAfterMs: 0,
                    settle: false,
                    observe: request.observe,
                    screenshotOptions: request.screenshotOptions
                )
            }
            if Date() >= deadline {
                throw MirrorUseError.timeout(
                    request.disappear
                        ? "Text \"\(request.query)\" did not disappear within \(request.timeoutMs)ms."
                        : "Text \"\(request.query)\" did not appear within \(request.timeoutMs)ms."
                )
            }
            try await Task.sleep(nanoseconds: pollNs)
        }
    }

    public func waitForChange(_ request: WaitChangeRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (_, win) = try resolveTarget(request.app)
        let frontBefore = WindowLocator.frontmostAppName()
        let baseline = try await ScreenCapturer.captureFingerprint(window: win)

        let changed = await waitUntilSettled(
            window: win,
            baseline: baseline,
            timeoutMs: request.timeoutMs,
            stableMs: request.stableMs,
            changeThreshold: request.changeThreshold
        )
        let base = ActionReceipt(
            ok: true,
            action: "wait_change",
            detail: changed ? "screen changed and settled" : "screen stayed stable until timeout",
            focusStolen: false,
            cursorMoved: false,
            frontmostAppBefore: frontBefore,
            frontmostAppAfter: WindowLocator.frontmostAppName(),
            deliveryMethod: "ScreenCaptureKit+FrameDiff"
        )
        return try await finalize(
            appParam: request.app,
            receipt: base,
            startedAtNs: t0,
            window: win,
            beforeFP: nil,
            waitAfterMs: 0,
            settle: false,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
    }

    public func batch(_ request: BatchRequest) async throws -> BatchResult {
        try ensureNotPaused()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (_, win) = try resolveTarget(request.app)
        let beforeFP: FrameDiff.Fingerprint? = request.settleAfter ? (await captureBefore(win)) : nil

        var receipts: [ActionReceipt] = []
        var anyFocusStolen = false
        var anyCursorMoved = false

        for step in request.actions {
            try ensureNotPaused() // the Stop button ends a running batch (and pack) before its next step
            let op = step.op.lowercased()
            let receipt: ActionReceipt
            switch op {
            case "click", "tap", "long_press":
                let hold = step.holdMs ?? (op == "long_press" ? 600 : 40)
                receipt = try await click({ var r = ClickRequest(
                    app: request.app,
                    target: step.target,
                    occurrence: step.occurrence ?? 0,
                    x: step.x,
                    y: step.y,
                    normalized: step.normalized ?? false,
                    clicks: step.clicks ?? 1,
                    holdMs: hold,
                    observe: .none
                ); r.foreground = step.foreground; return r }())
            case "fill":
                guard let text = step.text else {
                    throw MirrorUseError.invalidArgument("Batch step 'fill' requires text.")
                }
                receipt = try await fill(FillRequest(
                    app: request.app, target: step.target, occurrence: step.occurrence ?? 0,
                    x: step.x, y: step.y, normalized: step.normalized ?? false, text: text,
                    clearFirst: step.clearFirst ?? false, pressEnter: step.pressEnter ?? false,
                    observe: .none, inputMode: step.inputMode
                ))
            case "swipe", "drag":
                guard let x1 = step.x1, let y1 = step.y1, let x2 = step.x2, let y2 = step.y2 else {
                    throw MirrorUseError.invalidArgument("Batch step '\(op)' requires x1, y1, x2, y2.")
                }
                receipt = try await swipe(SwipeRequest(
                    app: request.app,
                    x1: x1, y1: y1, x2: x2, y2: y2,
                    normalized: step.normalized ?? false,
                    durationMs: step.durationMs ?? 320,
                    steps: step.steps ?? 20,
                    observe: .none
                ))
            case "scroll":
                receipt = try await scroll(ScrollRequest(
                    app: request.app,
                    x: step.x, y: step.y,
                    normalized: step.normalized ?? false,
                    direction: step.direction,
                    deltaX: step.deltaX ?? 0,
                    deltaY: step.deltaY ?? -45,
                    steps: step.steps ?? 8,
                    observe: .none
                ))
            case "type":
                guard let text = step.text else {
                    throw MirrorUseError.invalidArgument("Batch step 'type' requires text.")
                }
                receipt = try await typeText(TypeRequest(
                    app: request.app, text: text, pressEnter: step.pressEnter ?? false,
                    clearFirst: step.clearFirst ?? false, observe: .none, inputMode: step.inputMode
                ))
            case "paste":
                let res = try await clipboard(ClipboardRequest(
                    action: "paste", slot: step.slot, text: step.text, app: request.app,
                    target: step.target, occurrence: step.occurrence ?? 0, x: step.x, y: step.y,
                    normalized: step.normalized ?? false, clearFirst: step.clearFirst ?? false,
                    pressEnter: step.pressEnter ?? false, observe: .none
                ))
                guard let pasteReceipt = res.receipt else { throw MirrorUseError.inputFailed("Paste step produced no receipt.") }
                receipt = pasteReceipt
            case "menu":
                guard let path = step.path ?? step.text else {
                    throw MirrorUseError.invalidArgument("Batch step 'menu' requires path, e.g. \"Product > Build\".")
                }
                receipt = try await menu(MenuRequest(app: request.app, path: path, foreground: step.foreground))
            case "key":
                guard let key = step.key else {
                    throw MirrorUseError.invalidArgument("Batch step 'key' requires key.")
                }
                receipt = try await pressKey({ var r = KeyRequest(
                    app: request.app,
                    key: key,
                    repeatCount: step.repeatCount ?? 1,
                    observe: .none
                ); r.foreground = step.foreground; return r }())
            case "click_text":
                guard let query = step.query else {
                    throw MirrorUseError.invalidArgument("Batch step 'click_text' requires query.")
                }
                receipt = try await clickText(ClickTextRequest(app: request.app, query: query, occurrence: step.occurrence ?? 0, observe: .none))
            case "wait_text":
                guard let query = step.query else {
                    throw MirrorUseError.invalidArgument("Batch step 'wait_text' requires query.")
                }
                receipt = try await waitForText(WaitTextRequest(
                    app: request.app,
                    query: query,
                    disappear: step.disappear ?? false,
                    timeoutMs: step.timeoutMs ?? 8_000,
                    observe: .none
                ))
            case "wait_change":
                receipt = try await waitForChange(WaitChangeRequest(
                    app: request.app,
                    timeoutMs: step.timeoutMs ?? 3_500,
                    observe: .none
                ))
            case "wait", "sleep":
                let ms = max(10, min(step.ms ?? 300, 30_000))
                try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                receipt = ActionReceipt(
                    action: "wait",
                    detail: "slept \(ms)ms",
                    focusStolen: false,
                    cursorMoved: false,
                    frontmostAppBefore: WindowLocator.frontmostAppName(),
                    frontmostAppAfter: WindowLocator.frontmostAppName(),
                    deliveryMethod: "sleep",
                    elapsedMs: ms
                )
            default:
                throw MirrorUseError.invalidArgument("Unsupported batch op: \(step.op)")
            }

            anyFocusStolen = anyFocusStolen || receipt.focusStolen
            anyCursorMoved = anyCursorMoved || receipt.cursorMoved
            receipts.append(receipt)
        }

        var changed = false
        if request.settleAfter, let fp = beforeFP {
            let axBefore = stateLock.withLock { axSignatures.removeValue(forKey: win.windowID) }
            if let axBefore {
                changed = await waitUntilSettledMacApp(window: win, before: axBefore, baseline: fp, timeoutMs: 2_200)
            } else {
                changed = await waitUntilSettled(window: win, baseline: fp, timeoutMs: 2_200, stableMs: 220, changeThreshold: 0.012)
            }
        }

        let (snap, shot) = try await collectObservation(appParam: request.app, mode: request.observe, screenshotOptions: request.screenshotOptions, waitPastLoading: changed)
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)

        return BatchResult(
            ok: true,
            completed: receipts.count,
            total: request.actions.count,
            focusStolen: anyFocusStolen,
            cursorMoved: anyCursorMoved,
            elapsedMs: elapsedMs,
            receipts: receipts,
            snapshot: snap,
            screenshot: shot
        )
    }

    // MARK: - Adaptive Settle & Observation Helpers

    private func waitUntilSettled(
        window: MirrorWindowInfo,
        baseline: FrameDiff.Fingerprint,
        timeoutMs: Int,
        stableMs: Int,
        changeThreshold: Double
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(max(300, timeoutMs)) / 1000.0)
        let pollNs: UInt64 = 85_000_000
        let stableThreshold = 0.004
        let requiredStablePolls = max(2, stableMs / 85)

        var sawChange = false
        var prev = baseline
        var stablePolls = 0

        while Date() < deadline {
            try? await Task.sleep(nanoseconds: pollNs)
            guard let cur = try? await ScreenCapturer.captureFingerprint(window: window) else {
                break
            }
            if !sawChange {
                if cur.difference(from: baseline) >= changeThreshold {
                    sawChange = true
                    stablePolls = 0
                }
            } else {
                if cur.difference(from: prev) <= stableThreshold {
                    stablePolls += 1
                    if stablePolls >= requiredStablePolls {
                        return true
                    }
                } else {
                    stablePolls = 0
                }
            }
            prev = cur
        }
        return sawChange
    }

    private static let loadingWords = ["加载中", "搜索中", "正在加载", "努力加载", "请稍候", "loading"]

    /// A frame caught mid-transition: (almost) nothing in the content area, or a loading message
    /// with little else around it.
    static func looksLoading(_ snap: SnapshotResult) -> Bool {
        let content = snap.nodes.filter { $0.zone == .content }
        if content.count <= 2 { return true }
        guard content.count <= 8 else { return false }
        return content.contains { node in loadingWords.contains { node.text.lowercased().contains($0) } }
    }

    /// After an action changed the screen, a snapshot that still shows a blank or loading frame is
    /// retaken for up to ~1.5 s, so the agent gets the page it navigated to instead of a spinner.
    private func collectObservation(
        appParam: String?,
        mode: ObserveMode,
        screenshotOptions: ScreenshotOptions?,
        waitPastLoading: Bool
    ) async throws -> (SnapshotResult?, ScreenshotResult?) {
        var result = try await collectObservation(appParam: appParam, mode: mode, screenshotOptions: screenshotOptions)
        guard waitPastLoading else { return result }
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
        while let snap = result.0, Self.looksLoading(snap), DispatchTime.now().uptimeNanoseconds < deadline {
            try await Task.sleep(nanoseconds: 250_000_000)
            result = try await collectObservation(appParam: appParam, mode: mode, screenshotOptions: screenshotOptions)
        }
        return result
    }

    private func collectObservation(
        appParam: String?,
        mode: ObserveMode,
        screenshotOptions: ScreenshotOptions?
    ) async throws -> (SnapshotResult?, ScreenshotResult?) {
        switch mode {
        case .none:
            return (nil, nil)
        case .snapshot:
            let snap = try await snapshot(SnapshotOptions(app: appParam, fast: false, withScreenshot: false))
            return (snap, nil)
        case .screenshot:
            var opts = screenshotOptions ?? ScreenshotOptions()
            opts.app = appParam
            let shot = try await screenshot(opts)
            return (nil, shot)
        case .both:
            let opts = screenshotOptions ?? ScreenshotOptions(app: appParam, annotate: true)
            let snap = try await snapshot(SnapshotOptions(
                app: appParam,
                fast: false,
                withScreenshot: true,
                annotate: opts.annotate,
                grid: opts.grid,
                scale: opts.scale,
                format: opts.format,
                quality: opts.quality,
                outPath: opts.outPath,
                includeBase64: opts.includeBase64
            ))
            return (snap, snap.screenshot)
        }
    }

    private func finalize(
        appParam: String?,
        receipt: ActionReceipt,
        startedAtNs: UInt64,
        window: MirrorWindowInfo,
        beforeFP: FrameDiff.Fingerprint?,
        waitAfterMs: Int,
        settle: Bool,
        observe: ObserveMode,
        screenshotOptions: ScreenshotOptions?
    ) async throws -> ActionReceipt {
        if waitAfterMs > 0 {
            let clamped = UInt64(min(waitAfterMs, 30_000)) * 1_000_000
            try await Task.sleep(nanoseconds: clamped)
        }
        var warning = receipt.warning
        var changed = false
        if settle, let fp = beforeFP {
            let axBefore = stateLock.withLock { axSignatures.removeValue(forKey: window.windowID) }
            if let axBefore {
                changed = await waitUntilSettledMacApp(window: window, before: axBefore, baseline: fp, timeoutMs: 2_500)
            } else {
                changed = await waitUntilSettled(window: window, baseline: fp, timeoutMs: 2_500, stableMs: 220, changeThreshold: 0.012)
            }
            // Typing changes too few pixels to count; its own read-back / visibility check covers it.
            if !changed && warning == nil && !["type", "fill", "paste"].contains(receipt.action) {
                warning = "The screen did not change within 2.5 s after this \(receipt.action); it may not have taken effect. Check the screen before going on."
            }
        }
        let (snap, shot) = try await collectObservation(appParam: appParam, mode: observe, screenshotOptions: screenshotOptions, waitPastLoading: changed)
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startedAtNs) / 1_000_000)

        return ActionReceipt(
            ok: receipt.ok,
            action: receipt.action,
            detail: receipt.detail,
            focusStolen: receipt.focusStolen || (shot?.focusStolen ?? false),
            cursorMoved: receipt.cursorMoved || (shot?.cursorMoved ?? false),
            frontmostAppBefore: receipt.frontmostAppBefore,
            frontmostAppAfter: WindowLocator.frontmostAppName(),
            deliveryMethod: receipt.deliveryMethod,
            elapsedMs: elapsedMs,
            snapshot: snap,
            screenshot: shot,
            matchedItem: receipt.matchedItem,
            warning: warning
        )
    }

    // MARK: - RPC Dispatcher

    public func dispatch(_ req: DaemonRequest, caller: CallerIdentity? = nil) async -> DaemonResponse {
        let audited = audit != nil && !Self.unaudited.contains(req.method)
        let app = req.paramsJSON
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { $0["app"] as? String }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let password = typesIntoPasswordField(req)
        if audited, let audit {
            // Written before anything happens, so even an action that never returns leaves a trace. A request
            // that can't be recorded doesn't run, and the daemon pauses (`onWriteFailure`).
            do {
                try audit.write(AuditEntry(
                    seq: 0, time: "", event: "request", prev: "", requestId: req.id, method: req.method, app: app,
                    params: AuditLog.summarize(params: req.paramsJSON, passwordField: password, uncertainFocus: Self.changesFocus(req.method)), caller: caller,
                    daemonPid: getpid(), daemonBuild: MirrorUseVersion.build
                ))
            } catch {
                audit.onWriteFailure?("\(error)")
                return DaemonResponse(
                    id: req.id, ok: false,
                    error: "Refused: MirrorUse couldn't record this request in its audit log (\(error)), so it didn't run it and has paused. Stop and tell the person; only they can resume it."
                )
            }
        }
        let open = OpenActivities()
        let resp = await Self.$caller.withValue(caller) {
            await Self.$passwordInput.withValue(password) {
            await Self.$openActivities.withValue(open) {
                await LaneGate.shared.run(laneKeys(method: req.method, paramsJSON: req.paramsJSON)) {
                    await dispatchUnlocked(req)
                }
            }
            }
        }
        if audited {
            audit?.append(AuditEntry(
                seq: 0, time: "", event: "result", prev: "", requestId: req.id, method: req.method, app: app,
                caller: caller, ok: resp.ok, error: resp.error.map { String($0.prefix(500)) },
                result: AuditLog.summarize(result: resp.resultJSON),
                elapsedMs: Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000),
                daemonPid: getpid(), daemonBuild: MirrorUseVersion.build
            ))
        }
        // An action that started (glow on) and then threw: show it as failed instead of busy.
        for (window, action, _) in open.drain() {
            let reason = (resp.error ?? "error").prefix(60)
            emitActivity(window: window, action: action, detail: "failed: \(reason)", phase: "failed")
        }
        return resp
    }

    /// Everything that reads or operates an app. Stop blocks all of it, reads included: after Stop no agent
    /// should still be looking at the person's apps.
    /// `status`, `apps_list` and `apps_discover` are included: they show which apps run, their window titles
    /// and (iPhone) what is on screen. `health` stays available so `doctor` can still show permissions.
    static let appMethods: Set<String> = [
        "snapshot", "screenshot", "ocr", "click", "fill", "swipe", "scroll", "type", "key", "menu",
        "click_text", "wait_text", "wait_change", "batch", "pack_run", "status", "apps_list", "apps_discover", "clipboard",
    ]

    private func dispatchUnlocked(_ req: DaemonRequest) async -> DaemonResponse {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        do {
            if Self.appMethods.contains(req.method) { try ensureNotPaused() }
            switch req.method {
            case "show_window":
                MirrorEngine.showWindowHandler?()
                return DaemonResponse(id: req.id, ok: true, resultJSON: Data("{\"ok\":true}".utf8))
            case "request_permissions":
                // Registers this process (the daemon app) in System Settings' Accessibility and
                // Screen Recording lists and shows the system prompts, so the user only flips two switches.
                let trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                let screen = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
                let data = try encoder.encode(["accessibility": trusted, "screenRecording": screen])
                return DaemonResponse(id: req.id, ok: true, resultJSON: data)
            case "health":
                // Allowed while paused: no app, window or screen content, only MirrorUse's own state.
                var out: [String: Any] = [
                    "version": MirrorUseVersion.current, "build": MirrorUseVersion.buildStamp, "mode": modeName,
                    "paused": activitySink?.isPaused() == true,
                ]
                let perms = WindowLocator.permissions()
                out["permissions"] = ["accessibility": perms.accessibility, "postEvent": perms.postEvent,
                                      "screenRecording": perms.screenRecording]
                let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
                return DaemonResponse(id: req.id, ok: true, resultJSON: data)
            case "ping":
                let data = try encoder.encode(["pong": MirrorUseVersion.current])
                return DaemonResponse(id: req.id, ok: true, resultJSON: data)
            case "hud_state":
                let state = activitySink?.currentHUDState()
                    ?? HUDStateResponse(paused: false, hudEnabled: false, activeApp: nil, activeAction: nil, recent: [])
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(state))
            case "set_paused":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing set_paused params") }
                let pr = try decoder.decode(PauseStateRequest.self, from: p)
                // Anyone may stop MirrorUse; only the person can start it again (menu bar or window).
                // Otherwise an agent could undo the person's pause.
                if !pr.paused, activitySink?.isPaused() == true {
                    throw MirrorUseError.permissionDenied(
                        "Only the person can resume MirrorUse: click Resume in the menu bar or the MirrorUse window."
                    )
                }
                if pr.paused != (activitySink?.isPaused() == true) {
                    record(event: pr.paused ? "pause" : "resume", caller: Self.caller)
                }
                activitySink?.setPaused(pr.paused)
                let state = activitySink?.currentHUDState()
                    ?? HUDStateResponse(paused: pr.paused, hudEnabled: false, activeApp: nil, activeAction: nil, recent: [])
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(state))
            case "apps_list":
                let res = listApps()
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "apps_discover":
                let res = discoverApps()
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "apps_add":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing apps_add params") }
                let add = try decoder.decode(AppAddRequest.self, from: p)
                if ProtectedApps.isProtected(bundleID: add.bundleId, appName: add.name) { throw ProtectedApps.refusal(add.name) }
                let saved = try AppRegistry.upsert(add)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(saved))
            case "apps_remove":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing apps_remove params") }
                let rem = try decoder.decode(AppRemoveRequest.self, from: p)
                let removed = try AppRegistry.remove(id: rem.id)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(["removed": removed]))
            case "audit":
                let params = req.paramsJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                guard let audit else { throw MirrorUseError.invalidArgument("This process keeps no audit log.") }
                let count = max(1, min(params["tail"] as? Int ?? 20, 500))
                // Quick by default (checkpoints for finished day files); `--verify` re-reads everything.
                let full = params["full"] as? Bool ?? false
                let report = audit.verify(full: full)
                let entries = audit.tail(count).compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
                var admin: [String: Any] = ["status": AuditHelper.status]
                let install = InstallTrust.evaluateCurrent()
                admin["installTrusted"] = install.trusted
                admin["install"] = install.summary
                admin["signing"] = CodeSigningInfo.current().summary
                if let advice = AuditHelper.statusAdvice { admin["advice"] = advice }
                let client = AuditHelperClient.shared
                admin["sentThisSession"] = client.sent
                admin["failedThisSession"] = client.failed
                if let e = client.lastError { admin["lastError"] = e }
                if let r = client.report(full: full, timeout: full ? 120 : 3) { admin["log"] = r }
                let out: [String: Any] = [
                    "fullCheck": full, "filesRead": report.filesRead ?? 0, "filesFromCheckpoint": report.filesFromCheckpoint ?? 0,
                    "ok": report.ok, "entries": report.entries, "lastSeq": report.lastSeq, "problems": report.problems,
                    "paused": report.paused, "directory": report.directory, "tail": entries, "adminProtectedLog": admin,
                ]
                let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                return DaemonResponse(id: req.id, ok: true, resultJSON: data)
            case "status":
                let stReq = try req.paramsJSON.map { try decoder.decode(StatusRequest.self, from: $0) } ?? StatusRequest()
                let res = await status(app: stReq.app, checkScreenState: true)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "snapshot":
                let opts = try req.paramsJSON.map { try decoder.decode(SnapshotOptions.self, from: $0) } ?? SnapshotOptions()
                let res = try await snapshot(opts)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "screenshot":
                let opts = try req.paramsJSON.map { try decoder.decode(ScreenshotOptions.self, from: $0) } ?? ScreenshotOptions()
                let res = try await screenshot(opts)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "ocr":
                let opts = try req.paramsJSON.map { try decoder.decode(OCRRequest.self, from: $0) } ?? OCRRequest()
                let res = try await ocr(opts)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "click":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing click params") }
                let res = try await click(try decoder.decode(ClickRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "fill":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing fill params") }
                let res = try await fill(try decoder.decode(FillRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "swipe":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing swipe params") }
                let res = try await swipe(try decoder.decode(SwipeRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "scroll":
                let opts = try req.paramsJSON.map { try decoder.decode(ScrollRequest.self, from: $0) } ?? ScrollRequest()
                let res = try await scroll(opts)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "type":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing type params") }
                let res = try await typeText(try decoder.decode(TypeRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "clipboard":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing clipboard params") }
                let res = try await clipboard(try decoder.decode(ClipboardRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "key":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing key params") }
                let res = try await pressKey(try decoder.decode(KeyRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "menu":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing menu params") }
                let res = try await menu(try decoder.decode(MenuRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "click_text":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing click_text params") }
                let res = try await clickText(try decoder.decode(ClickTextRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "wait_text":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing wait_text params") }
                let res = try await waitForText(try decoder.decode(WaitTextRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "wait_change":
                let opts = try req.paramsJSON.map { try decoder.decode(WaitChangeRequest.self, from: $0) } ?? WaitChangeRequest()
                let res = try await waitForChange(opts)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "batch":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing batch params") }
                let res = try await batch(try decoder.decode(BatchRequest.self, from: p))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(res))
            case "pack_list":
                let opts = try req.paramsJSON.map { try decoder.decode(PackListRequest.self, from: $0) } ?? PackListRequest()
                var screenText: String? = nil
                if opts.matchCurrentScreen {
                    if let snap = try? await snapshot(SnapshotOptions(app: opts.app, fast: false, withScreenshot: false)) {
                        screenText = snap.nodes.map(\.text).joined(separator: " ")
                    }
                }
                let list = ExperiencePackStore.listPacks(screenText: screenText)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(list))
            case "pack_get":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing pack_get params") }
                let getReq = try decoder.decode(PackGetRequest.self, from: p)
                let loaded = try ExperiencePackStore.loadPack(id: getReq.id)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(loaded.pack))
            case "pack_save":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing pack_save params") }
                let saveReq = try decoder.decode(PackSaveRequest.self, from: p)
                let saved = try ExperiencePackStore.save(saveReq)
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(saved.pack))
            case "pack_run":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing pack_run params") }
                let runReq = try decoder.decode(PackRunRequest.self, from: p)
                let loaded = try ExperiencePackStore.loadPack(id: runReq.packId)
                guard let recipe = loaded.pack.recipes.first(where: { $0.id == runReq.recipeId }) else {
                    throw MirrorUseError.invalidArgument("Recipe '\(runReq.recipeId)' not found in pack '\(runReq.packId)'.")
                }
                let expanded = try ExperiencePackStore.expandSteps(recipe.steps, params: runReq.params)
                let batchRes = try await batch(BatchRequest(
                    app: runReq.app,
                    actions: expanded,
                    settleAfter: runReq.settleAfter,
                    observe: runReq.observe ?? recipe.observe
                ))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(batchRes))
            default:
                return DaemonResponse(id: req.id, ok: false, error: "Unknown method: \(req.method)")
            }
        } catch {
            return DaemonResponse(id: req.id, ok: false, error: readableError(error))
        }
    }
}
