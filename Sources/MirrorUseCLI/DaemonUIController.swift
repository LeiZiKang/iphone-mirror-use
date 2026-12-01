import AppKit
import Foundation
import MirrorUseCore

/// Thread-safe daemon UI controller managing the macOS Menu Bar status item (`NSStatusItem`),
/// emergency Pause switch, recent activity ring buffer, and floating `WindowOverlayHUD`.
final class DaemonUIController: NSObject, ActivitySink, NSMenuDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pausedFlag: Bool = false
    private var hudEnabledFlag: Bool = true
    private var activeAppName: String? = nil
    private var activeActionName: String? = nil
    private var recentEvents: [ActivityEvent] = []
    private let maxRecent = 12

    private var statusItem: NSStatusItem?
    private var hud: WindowOverlayHUD?
    private var idleRevertWorkItem: DispatchWorkItem?
    private let socketPath: String

    init(socketPath: String) {
        self.socketPath = socketPath
        super.init()
    }

    @MainActor
    func start() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
        self.hud = WindowOverlayHUD()
        refreshStatusButton()
    }

    // MARK: - ActivitySink

    func isPaused() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pausedFlag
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
            if paused {
                self?.hud?.fadeOut()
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

            if hudOn, let frame = event.windowFrame {
                let compactDetail = event.detail.count > 32
                    ? String(event.detail.prefix(32)) + "…"
                    : event.detail
                let actUpper = event.action.uppercased()
                let label: String
                if compactDetail.isEmpty {
                    label = "AI LINK · \(event.appName) · \(actUpper)"
                } else {
                    label = "AI LINK · \(event.appName) · \(actUpper) [\(compactDetail)]"
                }
                let isScan = (event.action == "snapshot" || event.action == "ocr")
                let linger: TimeInterval = (event.phase == "start") ? 8.0 : 2.2
                self.hud?.show(
                    windowFrame: frame,
                    label: label,
                    clickLocalPoint: event.clickPoint,
                    isPaused: currentlyPaused,
                    triggerScan: isScan,
                    lingerSeconds: linger
                )
            }

            if event.phase == "finish" {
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

    // MARK: - Menu Bar Rendering

    @MainActor
    private func refreshStatusButton(activeOverride: (String, String)? = nil) {
        guard let button = statusItem?.button else { return }
        lock.lock()
        let paused = pausedFlag
        let actApp = activeOverride?.0 ?? activeAppName
        lock.unlock()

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
        if state.paused {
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

        let pauseTitle = state.paused ? "Resume Agent Control" : "Pause Agent Control (Emergency Stop)"
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePause), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let hudItem = NSMenuItem(title: "Show Window Activity Border", action: #selector(toggleHUD), keyEquivalent: "")
        hudItem.target = self
        hudItem.state = state.hudEnabled ? .on : .off
        menu.addItem(hudItem)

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

    @objc private func togglePause() {
        setPaused(!isPaused())
    }

    @objc private func toggleHUD() {
        lock.lock()
        hudEnabledFlag.toggle()
        let on = hudEnabledFlag
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.hud?.enabled = on
            if !on { self?.hud?.hideImmediately() }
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

    @objc private func openPacksFolder() {
        let dir = ExperiencePackStore.userPacksDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func quitDaemon() {
        unlink(socketPath)
        NSApplication.shared.terminate(nil)
    }
}
