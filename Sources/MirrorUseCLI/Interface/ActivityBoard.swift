import AppKit
import MirrorUseCore
import SwiftUI

@MainActor
final class ActivityBoard {
    struct Row: Identifiable, Equatable {
        let id: UInt32 // window ID
        var app: String
        var action: String
        var detail: String
        var caller: String
        var started: Date
    }

    private var panel: BoardPanel?
    private var rows: [Row] = []
    private var paused = false
    private var notice: String?
    private var alert: String?
    private var hovering = false
    private var changed = ProcessInfo.processInfo.systemUptime
    private var timer: Task<Void, Never>?
    private let defaults = UserDefaults(suiteName: "group.io.github.leizikang.iphonemirroruse")
    private let onStop: () -> Void
    private var screenObserver: NSObjectProtocol?

    init(onStop: @escaping () -> Void) {
        self.onStop = onStop
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.layout()
            }
        }
    }

    // MARK: Feeding

    func update(with event: ActivityEvent) {
        let id = event.windowID ?? 0
        if event.phase == "start" {
            var row = rows.first { $0.id == id } ?? Row(
                id: id, app: event.appName, action: event.action, detail: event.detail,
                caller: event.caller ?? "unknown caller", started: Date()
            )
            row.action = event.action
            row.detail = event.detail
            if let c = event.caller { row.caller = c }
            if let i = rows.firstIndex(where: { $0.id == id }) { rows[i] = row } else { rows.append(row) }
        } else {
            rows.removeAll { $0.id == id }
        }
        if !paused { refresh(restart: true) }
    }

    func setPaused(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        if paused { rows.removeAll() }
        refresh(restart: true)
    }

    func setNotice(_ text: String?) {
        notice = text
        if panel != nil { refresh() }
    }

    func setAlert(_ text: String?) {
        guard alert != text else { return }
        alert = text
        refresh(restart: true)
    }

    func reset() {
        for key in ["islandScreenName", "islandDockSide", "islandNormalizedY"] {
            defaults?.removeObject(forKey: key)
        }
        layout(duration: 0.24)
    }

    private func refresh(restart: Bool = false) {
        timer?.cancel()
        let now = ProcessInfo.processInfo.systemUptime
        if restart { changed = now }
        let age = now - changed
        let state = Island.state(alert: alert != nil, paused: paused, active: !rows.isEmpty,
                                 hover: hovering, age: age)
        let deadline: Double?
        switch state {
        case .hidden:
            panel?.orderOut(nil)
            panel = nil
            hovering = false
            return
        case .done: deadline = 1.2
        case .paused: deadline = 4
        case .expanded: deadline = hovering ? nil : 1.8
        default: deadline = nil
        }
        if let deadline {
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, deadline - age)))
                if !Task.isCancelled { self?.refresh() }
            }
        }
        let fresh = panel == nil
        if fresh { panel = makePanel() }
        let view = BoardView(state: state, rows: rows, alert: alert, notice: notice,
                             hover: hovering, live: true, onStop: onStop) { [weak self] inside in
            guard let self, self.hovering != inside else { return }
            self.hovering = inside
            self.refresh()
        }
        if let host = panel?.contentView as? FirstMouseHostingView<BoardView> {
            host.rootView = view
        } else {
            panel?.contentView = FirstMouseHostingView(rootView: view)
        }
        layout(duration: fresh ? 0 : 0.18)
        if fresh { panel?.orderFrontRegardless() }
    }

    private func snap(_ center: CGPoint) {
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            let area = screen.visibleFrame
            defaults?.set(screen.localizedName, forKey: "islandScreenName")
            defaults?.set(center.x < area.midX ? "left" : "right", forKey: "islandDockSide")
            defaults?.set(Island.clamp((center.y - area.minY) / area.height), forKey: "islandNormalizedY")
        }
        layout(duration: 0.24)
    }

    private func layout(duration: Double = 0) {
        guard let panel, !panel.dragging, let host = panel.contentView,
              let screen = Island.screen(NSScreen.screens, saved: defaults?.string(forKey: "islandScreenName"),
                                         main: NSScreen.main, name: { $0.localizedName }) else { return }
        let frame = Island.frame(in: screen.visibleFrame, size: host.fittingSize,
                                 left: defaults?.string(forKey: "islandDockSide") == "left",
                                 y: defaults?.object(forKey: "islandNormalizedY") as? Double ?? 0.22)
        if duration == 0 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(frame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup {
                $0.duration = duration
                $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        }
    }

    private func makePanel() -> BoardPanel {
        let p = BoardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 76, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .screenSaver // above other apps, full-screen apps and the menu bar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.sharingType = .none
        p.snap = { [weak self] in self?.snap($0) }
        return p
    }
}

/// Never becomes key or main, so clicking it leaves your app focused.
private final class BoardPanel: NSPanel {
    var snap: ((CGPoint) -> Void)?
    private var start: CGPoint?
    private var origin = CGPoint.zero
    private(set) var dragging = false

    override func sendEvent(_ event: NSEvent) {
        let point = NSEvent.mouseLocation
        switch event.type {
        case .leftMouseDown:
            start = point
            origin = frame.origin
        case .leftMouseDragged:
            if let start {
                let dx = point.x - start.x, dy = point.y - start.y
                if dragging || hypot(dx, dy) > 4 {
                    dragging = true
                    setFrameOrigin(CGPoint(x: origin.x + dx, y: origin.y + dy))
                }
            }
        case .leftMouseUp:
            start = nil
            if dragging {
                dragging = false
                snap?(CGPoint(x: frame.midX, y: frame.midY))
                return
            }
        default: break
        }
        super.sendEvent(event)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on an inactive panel press the button instead of only focusing the panel.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
