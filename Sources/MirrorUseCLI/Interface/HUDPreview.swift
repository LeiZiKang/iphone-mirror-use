import MirrorUseCore
import AppKit
import MetalKit
import SwiftUI

/// Xcode Canvas (`⌥⌘P`) preview of the activity glow. Uses the exact live `GlowRenderer`.
struct GlowPreviewCanvas: NSViewRepresentable {
    var paused: Bool
    var busy: Bool
    var rippleTrigger: Int
    var scanTrigger: Int

    private static let windowInset = CGSize(width: 44, height: 64)

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: NSRect(x: 0, y: 0, width: 440, height: 820))
        if let renderer = GlowRenderer(view: view) {
            renderer.targetLevel = 1
            renderer.snapToTargets()
            context.coordinator.renderer = renderer
        }
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        guard let renderer = context.coordinator.renderer else { return }
        let inset = Self.windowInset
        let rect = CGRect(
            x: inset.width,
            y: inset.height,
            width: max(10, view.bounds.width - inset.width * 2),
            height: max(10, view.bounds.height - inset.height - inset.width)
        )
        renderer.windowRect = rect
        renderer.cornerRadius = (rect.width * 0.135).rounded()
        renderer.targetPaused = paused ? 1 : 0
        renderer.targetBusy = busy ? 1 : 0
        renderer.snapToTargets()
        view.needsDisplay = true
        if context.coordinator.lastRipple != rippleTrigger {
            context.coordinator.lastRipple = rippleTrigger
            renderer.ripple(at: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.35))
        }
        if context.coordinator.lastScan != scanTrigger {
            context.coordinator.lastScan = scanTrigger
            renderer.scan()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var renderer: GlowRenderer?
        var lastRipple = 0
        var lastScan = 0
    }
}

@MainActor
enum Samples {
    static func pill(_ state: Island.State, multi: Bool = false) -> PillContent {
        let date = Date()
        let rows = [
            ActivityBoard.Row(id: 1, app: "Notes", action: "type", detail: "Hello", caller: "Agent A", started: date),
            ActivityBoard.Row(id: 2, app: "Safari", action: "click", detail: "Search", caller: "Agent B", started: date)
        ]
        return PillContent(state: state, rows: multi ? rows : [rows[1]],
                         alert: state == .alert ? "Audit log integrity check failed. Review the log before resuming." : nil,
                         hover: multi)
    }

    static var window: MainView {
        let model = MirrorUseModel()
        model.presence = .dockAndMenuBar
        model.granted = [.accessibility: true, .screenRecording: true]
        return MainView(model: model, actions: .init(togglePause: {}, setPresence: { _ in },
                                                    setTheme: { _ in }, restart: {}, openPacks: {}, quit: {}))
    }
}

#Preview("Compact") { Samples.pill(.compact) }
#Preview("Expanded") { Samples.pill(.expanded) }
#Preview("Multiple lanes") { Samples.pill(.expanded, multi: true) }
#Preview("Paused") { Samples.pill(.paused) }
#Preview("Paused compact") { Samples.pill(.pausedCompact) }
#Preview("Done") { Samples.pill(.done) }
#Preview("Security alert") { Samples.pill(.alert) }
#Preview("Appearance") { Samples.window }
#Preview("Activity glow") {
    GlowPreviewCanvas(paused: false, busy: true, rippleTrigger: 0, scanTrigger: 0)
        .frame(width: 440, height: 820)
}
