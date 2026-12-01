import CoreGraphics
import Foundation

/// Serialized engine coordinating all iPhone Mirroring operations, persistent `@ref` snapshots,
/// adaptive visual transition settling, and non-stealing input delivery.
public actor MirrorEngine {
    public static let shared = MirrorEngine()
    private let modeName: String
    private var snapshotStore = SnapshotStore(loadPersisted: true)

    public init(modeName: String = "daemon") {
        self.modeName = modeName
    }

    public func status(checkScreenState: Bool = true) async -> StatusResponse {
        let perms = WindowLocator.permissions()
        guard let _ = WindowLocator.runningApplication() else {
            return StatusResponse(
                mode: modeName,
                running: false,
                screenState: .notRunning,
                stateHint: "iPhone Mirroring.app is not running.",
                window: nil,
                permissions: perms,
                homeIndicatorSafeMaxY: nil,
                activeSnapshotId: snapshotStore.currentSnapshotId
            )
        }

        guard let win = try? WindowLocator.locateWindow() else {
            return StatusResponse(
                mode: modeName,
                running: true,
                screenState: .windowNotFound,
                stateHint: "iPhone Mirroring is running, but no normal window was found (it may be minimized).",
                window: nil,
                permissions: perms,
                homeIndicatorSafeMaxY: nil,
                activeSnapshotId: snapshotStore.currentSnapshotId
            )
        }

        var state: MirrorScreenState = .unknown
        var hint: String? = nil
        if checkScreenState && perms.screenRecording {
            if let raw = try? await ScreenCapturer.captureRaw(window: win, scale: 1.0),
               let ocr = try? VisionOCR.recognize(in: raw.image, window: win, fast: true) {
                state = ocr.screenState
                hint = ocr.stateHint
            }
        } else if !perms.screenRecording {
            hint = "Grant Screen Recording permission to inspect screen state and capture screenshots."
        }

        return StatusResponse(
            mode: modeName,
            running: true,
            screenState: state,
            stateHint: hint,
            window: win,
            permissions: perms,
            homeIndicatorSafeMaxY: max(0, win.frame.height - 34.0),
            activeSnapshotId: snapshotStore.currentSnapshotId
        )
    }

    /// Ego-lite-style fast semantic snapshot: captures via cached ScreenCaptureKit, runs native Apple Vision OCR,
    /// assigns `@1..@N` refs persisted in memory, and optionally attaches a Set-of-Mark annotated screenshot.
    public func snapshot(_ options: SnapshotOptions = SnapshotOptions()) async throws -> SnapshotResult {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let ocrScale = options.fast ? 1.0 : max(1.5, min(win.backingScale, 2.0))
        let raw = try await ScreenCapturer.captureRaw(window: win, scale: ocrScale)
        let ocr = try VisionOCR.recognize(in: raw.image, window: win, fast: options.fast)

        // Build snapshot nodes first so we can render Set-of-Mark `@1..@N` badges if requested.
        let draft = snapshotStore.build(from: ocr, window: win, screenshot: nil, elapsedMs: 0)

        var shot: ScreenshotResult? = nil
        if options.withScreenshot {
            let shotOpts = ScreenshotOptions(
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
            // If requested scale matches OCR scale closely, reuse `raw` to avoid a second ScreenCaptureKit call!
            let reuseRaw = abs(options.scale - ocrScale) < 0.05 ? raw : nil
            shot = try await ScreenCapturer.capture(
                window: win,
                options: shotOpts,
                preCaptured: reuseRaw,
                annotationNodes: options.annotate ? draft.nodes : nil
            )
        }

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
        return SnapshotResult(
            snapshotId: draft.snapshotId,
            capturedAt: draft.capturedAt,
            windowWidth: draft.windowWidth,
            windowHeight: draft.windowHeight,
            safeMaxY: draft.safeMaxY,
            screenState: draft.screenState,
            stateHint: draft.stateHint,
            text: draft.text,
            nodes: draft.nodes,
            screenshot: shot,
            elapsedMs: elapsedMs
        )
    }

    public func screenshot(_ options: ScreenshotOptions) async throws -> ScreenshotResult {
        let win = try WindowLocator.locateWindow()
        var nodes: [SnapshotNode]? = nil
        var preCaptured: RawCapture? = nil

        if options.annotate {
            let raw = try await ScreenCapturer.captureRaw(window: win, scale: max(1.5, min(win.backingScale, 2.0)))
            let ocr = try VisionOCR.recognize(in: raw.image, window: win, fast: false)
            let snap = snapshotStore.build(from: ocr, window: win, screenshot: nil, elapsedMs: 0)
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
        let win = try WindowLocator.locateWindow()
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

    private func resolveTargetPoint(
        target: String?,
        occurrence: Int,
        x: Double?,
        y: Double?,
        normalized: Bool
    ) async throws -> (x: Double, y: Double, normalized: Bool, matched: OCRItem?) {
        if let t = target, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("@") || trimmed.lowercased().hasPrefix("ref=") {
                let node = try snapshotStore.resolve(target: trimmed, occurrence: occurrence)
                let item = OCRItem(text: node.text, confidence: node.confidence, box: node.box, center: node.center)
                return (node.center.x, node.center.y, false, item)
            }
            // For `text=...`, try cached snapshot first; if empty or not found, run a live OCR scan automatically!
            if let cached = try? snapshotStore.resolve(target: trimmed, occurrence: occurrence) {
                let item = OCRItem(text: cached.text, confidence: cached.confidence, box: cached.box, center: cached.center)
                return (cached.center.x, cached.center.y, false, item)
            }
            _ = try await snapshot(SnapshotOptions(fast: false, withScreenshot: false))
            let fresh = try snapshotStore.resolve(target: trimmed, occurrence: occurrence)
            let item = OCRItem(text: fresh.text, confidence: fresh.confidence, box: fresh.box, center: fresh.center)
            return (fresh.center.x, fresh.center.y, false, item)
        }

        guard let rx = x, let ry = y else {
            throw MirrorUseError.invalidArgument("Provide either 'target' (@ref or text=...) or both 'x' and 'y' coordinates.")
        }
        return (rx, ry, normalized, nil)
    }

    public func click(_ request: ClickRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (try? await ScreenCapturer.captureFingerprint(window: win)) : nil

        let resolved = try await resolveTargetPoint(
            target: request.target,
            occurrence: request.occurrence,
            x: request.x,
            y: request.y,
            normalized: request.normalized
        )
        let concrete = ClickRequest(
            x: resolved.x,
            y: resolved.y,
            normalized: resolved.normalized,
            clicks: request.clicks,
            button: request.button,
            holdMs: request.holdMs
        )
        let raw = try BackgroundInput.click(window: win, request: concrete)
        let detail = resolved.matched.map { "target=\"\($0.text)\" \(raw.detail)" } ?? raw.detail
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
        return try await finalize(
            receipt: base,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
    }

    /// Atomic ego-lite-style `fill`: clicks target (`@ref` / `text=...` / `(x,y)`), waits briefly for iOS keyboard focus,
    /// optionally clears existing text, types Unicode text in background, optionally presses Enter, and observes.
    public func fill(_ request: FillRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (try? await ScreenCapturer.captureFingerprint(window: win)) : nil

        let resolved = try await resolveTargetPoint(
            target: request.target,
            occurrence: request.occurrence,
            x: request.x,
            y: request.y,
            normalized: request.normalized
        )
        let clickReceipt = try BackgroundInput.click(
            window: win,
            request: ClickRequest(x: resolved.x, y: resolved.y, normalized: resolved.normalized, clicks: 1, holdMs: 40)
        )
        let focusDelayNs = UInt64(max(60, min(request.focusDelayMs, 3_000))) * 1_000_000
        try await Task.sleep(nanoseconds: focusDelayNs)

        let typeReceipt = try BackgroundInput.typeText(
            window: win,
            request: TypeRequest(
                text: request.text,
                pressEnter: request.pressEnter,
                clearFirst: request.clearFirst,
                charDelayMs: request.charDelayMs
            )
        )

        let label = resolved.matched.map { "\"\($0.text)\" " } ?? ""
        let base = ActionReceipt(
            ok: true,
            action: "fill",
            detail: "\(label)(\(Int(round(resolved.x))),\(Int(round(resolved.y)))) len=\(request.text.count) enter=\(request.pressEnter)",
            focusStolen: clickReceipt.focusStolen || typeReceipt.focusStolen,
            cursorMoved: clickReceipt.cursorMoved || typeReceipt.cursorMoved,
            frontmostAppBefore: clickReceipt.frontmostAppBefore,
            frontmostAppAfter: typeReceipt.frontmostAppAfter,
            deliveryMethod: "postToPid(privateState)",
            matchedItem: resolved.matched
        )
        return try await finalize(
            receipt: base,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
    }

    public func swipe(_ request: SwipeRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (try? await ScreenCapturer.captureFingerprint(window: win)) : nil
        let receipt = try BackgroundInput.swipe(window: win, request: request)
        return try await finalize(
            receipt: receipt,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
    }

    public func scroll(_ request: ScrollRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (try? await ScreenCapturer.captureFingerprint(window: win)) : nil
        let receipt = try BackgroundInput.scroll(window: win, request: request)
        return try await finalize(
            receipt: receipt,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
    }

    public func typeText(_ request: TypeRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (try? await ScreenCapturer.captureFingerprint(window: win)) : nil
        let receipt = try BackgroundInput.typeText(window: win, request: request)
        return try await finalize(
            receipt: receipt,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
    }

    public func pressKey(_ request: KeyRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let beforeFP: FrameDiff.Fingerprint? = request.settle ? (try? await ScreenCapturer.captureFingerprint(window: win)) : nil
        let receipt = try BackgroundInput.pressKey(window: win, request: request)
        return try await finalize(
            receipt: receipt,
            startedAtNs: t0,
            window: win,
            beforeFP: beforeFP,
            waitAfterMs: request.waitAfterMs,
            settle: request.settle,
            observe: request.observe,
            screenshotOptions: request.screenshotOptions
        )
    }

    public func clickText(_ request: ClickTextRequest) async throws -> ActionReceipt {
        let selector = request.exact ? "text=\"\(request.query)\"" : "text=\(request.query)"
        return try await click(ClickRequest(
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
            let res = try await ocr(OCRRequest(query: request.query, caseSensitive: false, fast: true))
            let found = !res.items.isEmpty
            if (!request.disappear && found) || (request.disappear && !found) {
                let win = try WindowLocator.locateWindow()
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

    /// Waits for the screen to visibly change from its current frame and settle into a stable state.
    public func waitForChange(_ request: WaitChangeRequest) async throws -> ActionReceipt {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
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
        let t0 = DispatchTime.now().uptimeNanoseconds
        let win = try WindowLocator.locateWindow()
        let beforeFP: FrameDiff.Fingerprint? = request.settleAfter ? (try? await ScreenCapturer.captureFingerprint(window: win)) : nil

        var receipts: [ActionReceipt] = []
        var anyFocusStolen = false
        var anyCursorMoved = false

        for step in request.actions {
            let op = step.op.lowercased()
            let receipt: ActionReceipt
            switch op {
            case "click", "tap", "long_press":
                let hold = step.holdMs ?? (op == "long_press" ? 600 : 40)
                receipt = try await click(ClickRequest(
                    target: step.target,
                    occurrence: step.occurrence ?? 0,
                    x: step.x,
                    y: step.y,
                    normalized: step.normalized ?? false,
                    clicks: step.clicks ?? 1,
                    holdMs: hold,
                    observe: .none
                ))
            case "fill":
                guard let text = step.text else {
                    throw MirrorUseError.invalidArgument("Batch step 'fill' requires text.")
                }
                receipt = try await fill(FillRequest(
                    target: step.target,
                    occurrence: step.occurrence ?? 0,
                    x: step.x,
                    y: step.y,
                    normalized: step.normalized ?? false,
                    text: text,
                    clearFirst: step.clearFirst ?? false,
                    pressEnter: step.pressEnter ?? false,
                    observe: .none
                ))
            case "swipe", "drag":
                guard let x1 = step.x1, let y1 = step.y1, let x2 = step.x2, let y2 = step.y2 else {
                    throw MirrorUseError.invalidArgument("Batch step '\(op)' requires x1, y1, x2, y2.")
                }
                receipt = try await swipe(SwipeRequest(
                    x1: x1, y1: y1, x2: x2, y2: y2,
                    normalized: step.normalized ?? false,
                    durationMs: step.durationMs ?? 320,
                    steps: step.steps ?? 20,
                    observe: .none
                ))
            case "scroll":
                receipt = try await scroll(ScrollRequest(
                    x: step.x, y: step.y,
                    normalized: step.normalized ?? false,
                    direction: step.direction,
                    deltaX: step.deltaX ?? 0,
                    deltaY: step.deltaY ?? -40,
                    steps: step.steps ?? 6,
                    observe: .none
                ))
            case "type":
                guard let text = step.text else {
                    throw MirrorUseError.invalidArgument("Batch step 'type' requires text.")
                }
                receipt = try await typeText(TypeRequest(
                    text: text,
                    pressEnter: step.pressEnter ?? false,
                    clearFirst: step.clearFirst ?? false,
                    observe: .none
                ))
            case "key":
                guard let key = step.key else {
                    throw MirrorUseError.invalidArgument("Batch step 'key' requires key.")
                }
                receipt = try await pressKey(KeyRequest(
                    key: key,
                    repeatCount: step.repeatCount ?? 1,
                    observe: .none
                ))
            case "click_text":
                guard let query = step.query else {
                    throw MirrorUseError.invalidArgument("Batch step 'click_text' requires query.")
                }
                receipt = try await clickText(ClickTextRequest(query: query, occurrence: step.occurrence ?? 0, observe: .none))
            case "wait_text":
                guard let query = step.query else {
                    throw MirrorUseError.invalidArgument("Batch step 'wait_text' requires query.")
                }
                receipt = try await waitForText(WaitTextRequest(
                    query: query,
                    disappear: step.disappear ?? false,
                    timeoutMs: step.timeoutMs ?? 8_000,
                    observe: .none
                ))
            case "wait_change":
                receipt = try await waitForChange(WaitChangeRequest(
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

        if request.settleAfter, let fp = beforeFP {
            _ = await waitUntilSettled(window: win, baseline: fp, timeoutMs: 2_200, stableMs: 220, changeThreshold: 0.012)
        }

        let (snap, shot) = try await collectObservation(mode: request.observe, screenshotOptions: request.screenshotOptions)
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

    private func collectObservation(
        mode: ObserveMode,
        screenshotOptions: ScreenshotOptions?
    ) async throws -> (SnapshotResult?, ScreenshotResult?) {
        switch mode {
        case .none:
            return (nil, nil)
        case .snapshot:
            let snap = try await snapshot(SnapshotOptions(fast: false, withScreenshot: false))
            return (snap, nil)
        case .screenshot:
            let shot = try await screenshot(screenshotOptions ?? ScreenshotOptions())
            return (nil, shot)
        case .both:
            let opts = screenshotOptions ?? ScreenshotOptions(annotate: true)
            let snap = try await snapshot(SnapshotOptions(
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
        if settle, let fp = beforeFP {
            _ = await waitUntilSettled(window: window, baseline: fp, timeoutMs: 2_500, stableMs: 220, changeThreshold: 0.012)
        }
        let (snap, shot) = try await collectObservation(mode: observe, screenshotOptions: screenshotOptions)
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
            matchedItem: receipt.matchedItem
        )
    }

    // MARK: - RPC Dispatcher

    public func dispatch(_ req: DaemonRequest) async -> DaemonResponse {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        do {
            switch req.method {
            case "ping":
                let data = try encoder.encode(["pong": MirrorUseVersion.current])
                return DaemonResponse(id: req.id, ok: true, resultJSON: data)
            case "status":
                let res = await status(checkScreenState: true)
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
            case "key":
                guard let p = req.paramsJSON else { throw MirrorUseError.invalidArgument("Missing key params") }
                let res = try await pressKey(try decoder.decode(KeyRequest.self, from: p))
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
                    if let snap = try? await snapshot(SnapshotOptions(fast: false, withScreenshot: false)) {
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
                    actions: expanded,
                    settleAfter: runReq.settleAfter,
                    observe: runReq.observe ?? recipe.observe
                ))
                return DaemonResponse(id: req.id, ok: true, resultJSON: try encoder.encode(batchRes))
            default:
                return DaemonResponse(id: req.id, ok: false, error: "Unknown method: \(req.method)")
            }
        } catch {
            return DaemonResponse(id: req.id, ok: false, error: error.localizedDescription)
        }
    }
}
