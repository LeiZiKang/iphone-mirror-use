import AppKit
import MirrorUseCore
import SwiftUI

/// The list of apps agents are operating right now, floating above everything on every screen, with one
/// red button that stops all of them.
///
/// It appears by itself whenever an action starts and leaves a few seconds after the last one ends. It
/// never takes focus (clicking Stop doesn't activate MirrorUse or pull you out of your app), and it is kept
/// out of screenshots so it can't confuse what agents read.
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

    final class Model: ObservableObject {
        @Published var rows: [Row] = []
        @Published var paused = false
        @Published var alert: String?
        /// Shown while the list is up, without bringing it up by itself (e.g. the admin log helper is off).
        @Published var notice: String?
    }

    let model = Model()
    private var panels: [NSPanel] = []
    private var hideWork: DispatchWorkItem?
    private let onStop: () -> Void
    private var screenObserver: NSObjectProtocol?

    init(onStop: @escaping () -> Void) {
        self.onStop = onStop
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.panels.isEmpty else { return }
                self.rebuildPanels()
            }
        }
    }

    // MARK: Feeding

    func update(with event: ActivityEvent) {
        let id = event.windowID ?? 0
        if event.phase == "start" {
            var row = model.rows.first { $0.id == id } ?? Row(
                id: id, app: event.appName, action: event.action, detail: event.detail,
                caller: event.caller ?? "unknown caller", started: Date()
            )
            row.action = event.action
            row.detail = event.detail
            if let c = event.caller { row.caller = c }
            if let i = model.rows.firstIndex(where: { $0.id == id }) { model.rows[i] = row } else { model.rows.append(row) }
        } else {
            model.rows.removeAll { $0.id == id }
        }
        refreshVisibility()
    }

    func setPaused(_ paused: Bool) {
        model.paused = paused
        if paused { model.rows.removeAll() }
        refreshVisibility(linger: paused ? 4 : 3)
    }

    func setNotice(_ text: String?) {
        model.notice = text
        if !panels.isEmpty { layoutPanels() }
    }

    /// A problem the person must see (for example a tampered audit log). Stays until resumed.
    func setAlert(_ text: String?) {
        model.alert = text
        refreshVisibility()
    }

    // MARK: Showing

    private func refreshVisibility(linger: TimeInterval = 3) {
        hideWork?.cancel()
        if !model.rows.isEmpty || model.alert != nil {
            if panels.isEmpty { rebuildPanels() }
            layoutPanels()
            return
        }
        guard !panels.isEmpty else { return }
        layoutPanels()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.model.rows.isEmpty, self.model.alert == nil else { return }
                self.panels.forEach { $0.orderOut(nil) }
                self.panels.removeAll()
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: work)
    }

    private func rebuildPanels() {
        panels.forEach { $0.orderOut(nil) }
        panels = NSScreen.screens.map { _ in makePanel() }
        layoutPanels()
    }

    private func makePanel() -> NSPanel {
        let p = BoardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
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
        let host = FirstMouseHostingView(rootView: BoardView(model: model, onStop: { [weak self] in self?.onStop() }))
        p.contentView = host
        return p
    }

    private func layoutPanels() {
        for (panel, screen) in zip(panels, NSScreen.screens) {
            guard let host = panel.contentView else { continue }
            let size = host.fittingSize
            let vf = screen.visibleFrame
            panel.setFrame(NSRect(x: vf.maxX - size.width - 16, y: vf.maxY - size.height - 12,
                                  width: size.width, height: size.height), display: true)
            panel.orderFrontRegardless()
        }
    }
}

/// Never becomes key or main, so clicking it leaves your app focused.
private final class BoardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on an inactive panel press the button instead of only focusing the panel.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct BoardView: View {
    @ObservedObject var model: ActivityBoard.Model
    let onStop: () -> Void

    private var appCount: Int { Set(model.rows.map(\.app)).count }

    private var headline: String {
        if model.paused { return "Stopped. Agents can't operate apps." }
        if model.rows.isEmpty { return "Done" }
        let apps = appCount == 1 ? "1 app" : "\(appCount) apps"
        return model.rows.count == appCount ? "Agents are operating \(apps)" : "Agents are operating \(apps) (\(model.rows.count) windows)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(model.paused ? Color.orange : Color(red: 0.55, green: 0.42, blue: 1.0))
                    .frame(width: 9, height: 9)
                Text("MirrorUse").font(.system(size: 12, weight: .semibold))
                Text(headline).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
            }
            if let alert = model.alert {
                Text(alert)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = model.notice {
                Text(notice)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.rows.isEmpty {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.rows) { row in
                            VStack(alignment: .leading, spacing: 1) {
                                HStack {
                                    Text(row.app).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    Text("\(row.action) \(row.detail)").font(.system(size: 11))
                                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Text("\(max(0, Int(ctx.date.timeIntervalSince(row.started))))s")
                                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Text(row.caller).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            if !model.paused {
                Button(action: onStop) {
                    Text("Stop all agents")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .help("Stops every action now and blocks new ones until you resume MirrorUse (Touch ID or password).")
            } else {
                Text("Resume from the MirrorUse menu bar icon or window.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.red.opacity(model.paused ? 0 : 0.35), lineWidth: 1))
    }
}
