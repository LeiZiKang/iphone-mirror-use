import AppKit
import ApplicationServices
import Foundation
import LocalAuthentication
import MirrorUseCore

/// Thread-safe daemon UI controller managing the macOS Menu Bar status item (`NSStatusItem`),
/// emergency Pause switch, recent activity ring buffer, and floating `WindowOverlayHUD`.
final class DaemonUIController: NSObject, ActivitySink, NSMenuDelegate, NSApplicationDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pausedFlag: Bool = false
    /// Always on: every action MirrorUse performs is shown on the window it touches. There is deliberately
    /// no switch, so neither a person by accident nor an agent can make actions invisible.
    private let hudEnabledFlag: Bool = true
    private var activeAppName: String? = nil
    private var activeActionName: String? = nil
    private var recentEvents: [ActivityEvent] = []
    private let maxRecent = 12

    private var statusItem: NSStatusItem?
    /// One glow per window, so several agents working at once each light up their own window.
    private var huds: [UInt32: WindowOverlayHUD] = [:]
    private var hudLastUsed: [UInt32: Date] = [:]
    @MainActor private var model: MirrorUseModel?
    @MainActor private var mainWindow: MainWindowController?
    @MainActor private var dockState: DockIconState = .idle
    private var permissionTimer: Timer?
    private var idleRevertWorkItem: DispatchWorkItem?
    private let socketPath: String
    /// The floating list of operated apps with the Stop button.
    @MainActor private var board: ActivityBoard?
    /// Set once the engine exists, so the person's Stop / Pause / Resume get recorded in the audit log.
    var engine: MirrorEngine?
    /// The executable on disk was replaced while running: the hash and build waiting for the person's OK.
    private var pendingBinary: (hash: String?, build: String)?

    var binaryReplacementPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return pendingBinary != nil
    }

    init(socketPath: String) {
        self.socketPath = socketPath
        super.init()
    }

    @MainActor
    func start(showWindow: Bool) {
        let model = MirrorUseModel()
        model.refreshPermissions()
        self.model = model
        self.mainWindow = MainWindowController(model: model, actions: MirrorUseActions(
            resetPosition: { [weak self] in self?.board?.reset() },
            togglePause: { [weak self] in self?.togglePause() },
            setPresence: { [weak self] in self?.setPresence($0) },
            setTheme: { [weak self] id in
                guard let theme = GlowTheme.named(id) else { return }
                GlowTheme.save(theme)
                self?.forEachHUD { $0.theme = theme }
                self?.model?.themeID = id
            },
            restart: { BinaryWatcher().reexec() },
            openPacks: { [weak self] in self?.openPacksFolder() },
            quit: { [weak self] in self?.quitDaemon() }
        ))
        board = ActivityBoard(onStop: { [weak self] in self?.stopAll() },
                              onOpenSettings: { [weak self] in self?.mainWindow?.show(activate: true) })
        installMainMenu()
        applyPresence()
        refreshStatusButton()

        // Permission state can change in System Settings at any time; keep the UI in step (cheap calls).
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let model = self.model else { return }
                let before = model.allGranted
                model.refreshPermissions()
                if before != model.allGranted { self.refreshStatusButton() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionTimer = timer

        // Only a person launching the app (double-click) opens the window; agent-started daemons stay quiet.
        if showWindow { mainWindow?.show() }
    }

    /// Shows the window without activating MirrorUse (for `mirror-use window`, e.g. from an agent).
    func showWindowQuietly() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.mainWindow?.show(activate: false) }
        }
    }

    // MARK: - Presence (Dock and menu bar)

    @MainActor
    private func applyPresence() {
        let presence = Presence.current
        model?.presence = presence
        switch presence {
        case .dockOnly:
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            NSApp.setActivationPolicy(.regular)
            updateDockIcon(force: true)
        case .menuBarOnly, .dockAndMenuBar:
            let accessory = presence == .menuBarOnly && mainWindow?.isVisible != true
            NSApp.setActivationPolicy(accessory ? .accessory : .regular)
            if accessory { NSApp.applicationIconImage = nil }
            else { updateDockIcon(force: true) }
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                let menu = NSMenu()
                menu.delegate = self
                item.menu = menu
                item.autosaveName = Presence.statusName
                item.isVisible = true
                statusItem = item
            }
        }
        refreshStatusButton()
    }

    @MainActor
    func setPresence(_ presence: Presence) {
        guard presence != Presence.current else { return }
        Presence.current = presence
        applyPresence()
        if presence != .menuBarOnly { mainWindow?.show() }
    }

    @MainActor
    private func updateDockIcon(force: Bool = false) {
        guard Presence.current != .menuBarOnly else { return }
        lock.lock()
        let state: DockIconState = pausedFlag ? .paused : (activeAppName != nil ? .active : .idle)
        lock.unlock()
        guard force || state != dockState else { return }
        dockState = state
        NSApp.applicationIconImage = DockIconRenderer.image(for: state) // nil restores the plain icon
    }

    @MainActor
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About MirrorUse", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let showItem = NSMenuItem(title: "Show MirrorUse Window", action: #selector(showMainWindowAction), keyEquivalent: "0")
        showItem.target = self
        appMenu.addItem(showItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide MirrorUse", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let quit = NSMenuItem(title: "Quit MirrorUse", action: #selector(quitDaemon), keyEquivalent: "q")
        quit.target = self
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    @objc private func showMainWindowAction() {
        MainActor.assumeIsolated { mainWindow?.show() }
    }

    // MARK: - NSApplicationDelegate

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { mainWindow?.show() }
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menuNeedsUpdate(menu)
        return menu
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: - ActivitySink

    func isPaused() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pausedFlag
    }

    /// Applies what the audit log says at startup: a pause that was in effect before the daemon restarted
    /// (so quitting or killing the daemon can't undo Stop), and any sign the log was tampered with.
    func applyStartup(_ report: AuditLog.Report) {
        let advice = AuditHelper.statusAdvice
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.board?.setNotice(advice) }
        }
        guard report.paused else { return }
        setPaused(true)
        var alert: String?
        if !report.problems.isEmpty {
            alert = "Audit log check failed: \(report.problems.first ?? ""). MirrorUse is paused until you resume it."
        } else if let replaced = report.binaryReplaced {
            alert = "MirrorUse was replaced (\(replaced)). Agents are paused; resume (Touch ID or password) only if you installed this build."
        } else if let reason = report.pauseReasons.first(where: { !$0.hasPrefix("MirrorUse was paused") }) {
            alert = "\(reason) MirrorUse is paused until you resume it."
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.board?.setAlert(alert) }
        }
    }

    /// The executable was replaced on disk while the daemon runs. Nothing switches to it on its own: agents
    /// are paused until the person resumes (Touch ID or password), which then restarts into the new build.
    func binaryReplaced(oldBuild: String, newBuild: String, newHash: String?) {
        lock.lock(); pendingBinary = (newHash, newBuild); lock.unlock()
        setPaused(true)
        engine?.record(event: "binary_replaced", caller: nil,
                       note: "MirrorUse was replaced (\(oldBuild) → \(newBuild)); paused until the person resumes it.",
                       binary: newHash)
        let alert = "MirrorUse was replaced (\(oldBuild) → \(newBuild)). Agents are paused; resume (Touch ID or password) only if you installed this build."
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.board?.setAlert(alert) }
        }
    }

    /// An audit entry couldn't be written: stop everything (requests are refused anyway) and tell the person.
    /// Deliberately doesn't try to record this (the log is what failed).
    func auditWriteFailed(_ message: String) {
        let wasPaused = isPaused()
        setPaused(true)
        if !wasPaused { fputs("[mirror-use daemon] audit log write failed: \(message); paused\n", stderr) }
        let alert = "The audit log can't be written (\(message)). MirrorUse is paused; resume after fixing it."
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.board?.setAlert(alert) }
        }
    }

    /// The red Stop button: blocks every new action and ends running batches and waits at their next step.
    func stopAll() {
        let wasPaused = isPaused()
        setPaused(true)
        if !wasPaused { engine?.record(event: "stop_pressed", caller: .person) }
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        pausedFlag = paused
        if paused {
            activeAppName = nil
            activeActionName = nil
        }
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.refreshStatusButton()
            MainActor.assumeIsolated {
                self?.board?.setPaused(paused)
                if !paused { self?.board?.setAlert(nil) }
            }
            if paused {
                self?.forEachHUD { $0.fadeOut() }
            }
        }
    }

    func currentHUDState() -> HUDStateResponse {
        lock.lock()
        defer { lock.unlock() }
        return HUDStateResponse(
            paused: pausedFlag,
            hudEnabled: hudEnabledFlag,
            activeApp: activeAppName,
            activeAction: activeActionName,
            recent: recentEvents
        )
    }

    func handleActivity(_ event: ActivityEvent) {
        lock.lock()
        if event.phase == "start" {
            activeAppName = event.appName
            activeActionName = event.action
        } else {
            recentEvents.insert(event, at: 0)
            if recentEvents.count > maxRecent {
                recentEvents.removeLast(recentEvents.count - maxRecent)
            }
        }
        let currentlyPaused = pausedFlag
        let hudOn = hudEnabledFlag
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.idleRevertWorkItem?.cancel()
            self.refreshStatusButton(activeOverride: (event.appName, event.action))
            MainActor.assumeIsolated { self.board?.update(with: event) }

            if hudOn, let frame = event.windowFrame {
                let finished = event.phase != "start"
                let isScan = (event.action == "snapshot" || event.action == "ocr") && !finished
                self.hud(for: event.windowID ?? 0).show(
                    windowFrame: frame,
                    windowID: event.windowID,
                    cornerRadius: event.cornerRadius,
                    activity: HUDActivity(
                        appName: event.appName,
                        action: event.action,
                        detail: event.detail,
                        finished: finished,
                        elapsedMs: event.elapsedMs
                    ),
                    clickLocalPoint: event.clickPoint,
                    isPaused: currentlyPaused,
                    triggerScan: isScan,
                    // A start without a finish means the action threw; don't glow forever.
                    lingerSeconds: finished ? 1.8 : 8.0
                )
            }

            if event.phase != "start" {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    self.activeAppName = nil
                    self.activeActionName = nil
                    self.lock.unlock()
                    self.refreshStatusButton()
                }
                self.idleRevertWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
            }
        }
    }

    @MainActor private func forEachHUD(_ body: (WindowOverlayHUD) -> Void) {
        huds.values.forEach(body)
    }

    /// The glow for one window, created on first use. Glows unused for a minute are dropped once
    /// more than a few exist.
    @MainActor private func hud(for windowID: UInt32) -> WindowOverlayHUD {
        hudLastUsed[windowID] = Date()
        if let existing = huds[windowID] { return existing }
        if huds.count >= 6 {
            for (id, last) in hudLastUsed where Date().timeIntervalSince(last) > 60 && id != windowID {
                huds[id]?.hideImmediately()
                huds[id] = nil
                hudLastUsed[id] = nil
            }
        }
        let hud = WindowOverlayHUD()
        lock.lock()
        hud.enabled = hudEnabledFlag
        lock.unlock()
        huds[windowID] = hud
        return hud
    }

    // MARK: - Menu Bar Rendering

    @MainActor
    private func refreshStatusButton(activeOverride: (String, String)? = nil) {
        lock.lock()
        let paused = pausedFlag
        let actApp = activeOverride?.0 ?? activeAppName
        let actAction = activeOverride?.1 ?? activeActionName
        let recent = recentEvents
        let hudOn = hudEnabledFlag
        lock.unlock()

        if let model {
            model.paused = paused
            model.activeApp = actApp
            model.activeAction = actAction
            model.recent = recent
            model.glowEnabled = hudOn
        }
        if Presence.current != .menuBarOnly {
            let state: DockIconState = paused ? .paused : (actApp != nil ? .active : .idle)
            if state != dockState {
                dockState = state
                NSApp.applicationIconImage = DockIconRenderer.image(for: state)
            }
        }
        guard let button = statusItem?.button else { return }

        let symbolName: String
        let title: String
        if paused {
            symbolName = "pause.circle.fill"
            title = " Paused"
        } else if let app = actApp {
            symbolName = "iphone.gen3.radiowaves.left.and.right"
            title = " \(app)"
        } else {
            symbolName = "iphone.gen3"
            title = ""
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MirrorUse") {
            img.isTemplate = true
            button.image = img
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        button.title = title
        button.toolTip = paused
            ? "MirrorUse — Agent Control Paused"
            : (actApp.map { "MirrorUse — Operating \($0)" } ?? "MirrorUse — Ready (Idle)")
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = currentHUDState()

        let statusText: String
        if let pending = (lock.withLock { pendingBinary }) {
            statusText = "MirrorUse was replaced (new build \(pending.build)) — PAUSED"
        } else if state.paused {
            statusText = "MirrorUse v\(MirrorUseVersion.current) — PAUSED"
        } else if let app = state.activeApp, let act = state.activeAction {
            statusText = "MirrorUse — Active: \(app) (\(act))"
        } else {
            statusText = "MirrorUse v\(MirrorUseVersion.current) — Idle"
        }
        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let axOK = AXIsProcessTrusted()
        let screenOK = CGPreflightScreenCaptureAccess()
        if !axOK || !screenOK {
            let missing = [axOK ? nil : "Accessibility", screenOK ? nil : "Screen Recording"].compactMap { $0 }
            let grant = NSMenuItem(title: "Grant Permissions… (missing: \(missing.joined(separator: ", ")))", action: #selector(grantPermissions), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
            menu.addItem(.separator())
        }

        let pauseTitle = state.paused
            ? (binaryReplacementPending ? "Accept New Build and Resume…" : "Resume Agent Control")
            : "Pause Agent Control (Emergency Stop)"
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePause), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let windowItem = NSMenuItem(title: "Open MirrorUse Window…", action: #selector(showMainWindowAction), keyEquivalent: "")
        windowItem.target = self
        menu.addItem(windowItem)
        menu.addItem(withTitle: "Reset Floating Pill Position", action: #selector(resetPill), keyEquivalent: "").target = self
        for mode in Presence.allCases {
            let item = menu.addItem(withTitle: mode.title, action: #selector(switchPresence(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = mode == Presence.current ? .on : .off
        }

        let styleItem = NSMenuItem(title: "Glow Style", action: nil, keyEquivalent: "")
        let styleMenu = NSMenu()
        let currentTheme = GlowTheme.current
        for theme in GlowTheme.all {
            let item = NSMenuItem(title: theme.name, action: #selector(pickTheme(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = theme.id
            item.state = theme == currentTheme ? .on : .off
            styleMenu.addItem(item)
        }
        styleItem.submenu = styleMenu
        menu.addItem(styleItem)

        menu.addItem(.separator())

        let recentHeader = NSMenuItem(title: "Recent Activity", action: nil, keyEquivalent: "")
        recentHeader.isEnabled = false
        menu.addItem(recentHeader)

        if state.recent.isEmpty {
            let empty = NSMenuItem(title: "  (No actions yet)", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for ev in state.recent.prefix(8) {
                let timePart = ev.timestamp.count >= 19
                    ? String(ev.timestamp.dropFirst(11).prefix(8))
                    : ev.timestamp
                let msPart = ev.elapsedMs.map { " (\($0)ms)" } ?? ""
                let line = "  \(timePart) · \(ev.appName) · \(ev.action)\(msPart)"
                let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let openApps = NSMenuItem(title: "Reveal apps.json in Finder", action: #selector(revealAppsJSON), keyEquivalent: "")
        openApps.target = self
        menu.addItem(openApps)

        let openPacks = NSMenuItem(title: "Open Experience Packs Folder", action: #selector(openPacksFolder), keyEquivalent: "")
        openPacks.target = self
        menu.addItem(openPacks)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit MirrorUse", action: #selector(quitDaemon), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    /// Pausing is immediate. Resuming needs the person's Touch ID or login password, so an agent that can
    /// click the menu bar or the window still can't turn itself back on.
    @objc func togglePause() {
        guard isPaused() else {
            setPaused(true)
            engine?.record(event: "pause", caller: .person)
            return
        }
        let context = LAContext()
        context.localizedFallbackTitle = "Use Password"
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: "let agents operate apps through MirrorUse again") { [weak self] ok, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.lock.lock(); let pending = self.pendingBinary; self.pendingBinary = nil; self.lock.unlock()
                    if let pending {
                        // The person accepted the new build: record it, then restart into it.
                        self.engine?.record(event: "resume", caller: .person,
                                            note: "confirmed with Touch ID or password; accepted new build \(pending.build)",
                                            binary: pending.hash)
                        fputs("[mirror-use daemon] new build accepted by the person, restarting\n", stderr)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { BinaryWatcher().reexec() }
                        return
                    }
                    self.setPaused(false)
                    self.engine?.record(event: "resume", caller: .person, note: "confirmed with Touch ID or password")
                } else {
                    self.engine?.record(event: "resume_denied", caller: .person,
                                        note: error.map { "authentication failed: \($0.localizedDescription)" })
                }
            }
        }
    }


    @objc private func resetPill() { MainActor.assumeIsolated { board?.reset() } }

    @objc private func switchPresence(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        MainActor.assumeIsolated { setPresence(.stored(raw)) }
    }

    @objc private func grantPermissions() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func pickTheme(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let theme = GlowTheme.named(id) else { return }
        GlowTheme.save(theme)
        DispatchQueue.main.async { [weak self] in
            self?.forEachHUD { $0.theme = theme }
            self?.model?.themeID = theme.id
        }
    }

    @objc private func revealAppsJSON() {
        let url = AppRegistry.configURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    @objc func openPacksFolder() {
        let dir = ExperiencePackStore.userPacksDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc func quitDaemon() {
        unlink(socketPath)
        NSApplication.shared.terminate(nil)
    }
}
