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
        view.isPaused = false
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

private struct GlowPreviewContainer: View {
    @State private var paused = false
    @State private var busy = true
    @State private var ripple = 0
    @State private var scan = 0

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.08, blue: 0.10)
            RoundedRectangle(cornerRadius: 48, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(red: 0.12, green: 0.13, blue: 0.17), Color(red: 0.05, green: 0.05, blue: 0.07)],
                    startPoint: .top, endPoint: .bottom
                ))
                .padding(EdgeInsets(top: 64, leading: 44, bottom: 44, trailing: 44))
            GlowPreviewCanvas(paused: paused, busy: busy, rippleTrigger: ripple, scanTrigger: scan)
            VStack {
                Spacer()
                HStack(spacing: 8) {
                    Button("Tap") { ripple += 1 }
                    Button("Read") { scan += 1 }
                    Button(busy ? "Idle" : "Busy") { busy.toggle() }
                    Button(paused ? "Resume" : "Pause") { paused.toggle() }
                }
                .padding(.bottom, 80)
            }
        }
        .frame(width: 440, height: 820)
    }
}

#Preview("MirrorUse activity glow") {
    GlowPreviewContainer()
}
