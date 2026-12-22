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
    private let onOpenSettings: () -> Void
    private var screenObserver: NSObjectProtocol?

    init(onStop: @escaping () -> Void, onOpenSettings: @escaping () -> Void) {
        self.onOpenSettings = onOpenSettings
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
        case .paused: deadline = hovering ? nil : 4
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
        panel?.active = state == .expanded || state == .compact
        guard let panel else { return }
        let pill = PillContent(state: state, rows: rows, alert: alert, notice: notice,
                               hover: hovering, live: true, onStop: onStop)
        if fresh {
            panel.onHover = { [weak self] inside in
                guard let self, self.hovering != inside else { return }
                self.hovering = inside
                self.refresh()
            }
            panel.model.pill = pill
            panel.contentView = FirstMouseHostingView(rootView: BoardView(model: panel.model))
            layout()
            panel.orderFrontRegardless()
        } else {
            panel.update(pill)
        }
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
        guard let panel, !panel.dragging, panel.contentView != nil,
              let screen = Island.screen(NSScreen.screens, saved: defaults?.string(forKey: "islandScreenName"),
                                         main: NSScreen.main, name: { $0.localizedName }) else { return }
        panel.model.dockedLeft = defaults?.string(forKey: "islandDockSide") == "left"
        let frame = Island.frame(in: screen.visibleFrame, size: BoardPanel.canvas,
                                 left: panel.model.dockedLeft,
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
            contentRect: NSRect(origin: .zero, size: BoardPanel.canvas),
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
        p.onStop = onStop
        p.onOpenSettings = onOpenSettings
        p.snap = { [weak self] in self?.snap($0) }
        return p
    }
}

final class BoardPanel: NSPanel {
    static let canvas = CGSize(width: 320, height: 180)
    let model = BoardModel(PillContent(state: .hidden))
    weak var pillAnchor: PillAnchor.Anchor?
    var onHover: (Bool) -> Void = { _ in }

    func update(_ pill: PillContent) {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(reduced ? nil : .snappy(duration: 0.2, extraBounce: 0),
                      completionCriteria: .removed) {
            model.pill = pill
        } completion: { [weak self] in
            self?.invalidateShadow()
        }
    }

    var snap: ((CGPoint) -> Void)?
    weak var stopAnchor: NSView?
    var active = false
    var onStop: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    private var start = CGPoint.zero
    private var press: Island.Press?
    private var origin = CGPoint.zero
    var dragging: Bool { press?.dragging == true }

    // Own the whole mouse sequence so SwiftUI cannot fire a second action.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            guard let anchor = pillAnchor, anchor.window === self,
                  anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) else { return }
            start = convertPoint(toScreen: event.locationInWindow)
            origin = frame.origin
            let hit = active && stopAnchor.map { anchor in
                guard anchor.window === self else { return false }
                let radius = anchor.bounds.height / 2
                return NSBezierPath(roundedRect: anchor.bounds, xRadius: radius, yRadius: radius)
                    .contains(anchor.convert(event.locationInWindow, from: nil))
            } == true
            press = Island.Press(onStopButton: hit)
        case .leftMouseDragged, .leftMouseUp:
            guard var current = press else { return }
            let point = convertPoint(toScreen: event.locationInWindow)
            let dx = point.x - start.x, dy = point.y - start.y
            current.move(dx: dx, dy: dy)
            press = current
            if current.dragging {
                setFrameOrigin(CGPoint(x: origin.x + dx, y: origin.y + dy))
            }
            if event.type == .leftMouseUp {
                press = nil
                if current.dragging, let rect = pillAnchor?.screenRect {
                    snap?(CGPoint(x: rect.midX, y: rect.midY))
                    pillAnchor?.resolveExit()
                }
                current.finish(onStop: onStop, onOpenSettings: onOpenSettings)
            }
        default: super.sendEvent(event)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on an inactive panel press the button instead of only focusing the panel.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
