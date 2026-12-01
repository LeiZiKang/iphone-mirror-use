import AppKit
import Metal
import MetalKit
import SwiftUI

/// Interactive SwiftUI `#Preview` for inspecting and tuning the Sci-Fi Metal GPU activity HUD
/// directly inside Xcode Canvas (`⌥⌘P`). Shares the exact live shader from `WindowOverlayHUD`.
struct MetalHUDPreviewCanvas: NSViewRepresentable {
    var paused: Bool = false
    var rippleTrigger: Int = 0
    var scanTrigger: Int = 0

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 740))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.09, alpha: 1.0).cgColor

        let mtk = MTKView(frame: container.bounds)
        mtk.autoresizingMask = [.width, .height]
        mtk.wantsLayer = true
        mtk.layer?.isOpaque = false
        mtk.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtk.colorPixelFormat = .bgra8Unorm
        mtk.preferredFramesPerSecond = 60

        if let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() {
            mtk.device = dev
            context.coordinator.setup(device: dev, queue: q, view: mtk)
            mtk.delegate = context.coordinator
        }
        container.addSubview(mtk)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.pausedState = paused
        if context.coordinator.lastRippleTrigger != rippleTrigger {
            context.coordinator.lastRippleTrigger = rippleTrigger
            context.coordinator.triggerRipple(at: CGPoint(x: nsView.bounds.midX, y: nsView.bounds.midY * 0.65))
        }
        if context.coordinator.lastScanTrigger != scanTrigger {
            context.coordinator.lastScanTrigger = scanTrigger
            context.coordinator.triggerScan()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private let startTime = CACurrentMediaTime()
        var pausedState: Bool = false
        var lastRippleTrigger: Int = 0
        var lastScanTrigger: Int = 0
        private var ripplePos: SIMD2<Float> = SIMD2<Float>(210, 260)
        private var rippleStart: Double = CACurrentMediaTime()
        private var scanStart: Double = CACurrentMediaTime()

        func setup(device: MTLDevice, queue: MTLCommandQueue, view: MTKView) {
            self.queue = queue
            guard let lib = try? device.makeLibrary(source: WindowOverlayHUD.metalShaderSource, options: nil),
                  let vf = lib.makeFunction(name: "hudVertex"),
                  let ff = lib.makeFunction(name: "hudFragment") else { return }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.pipeline = try? device.makeRenderPipelineState(descriptor: desc)
        }

        func triggerRipple(at pt: CGPoint) {
            ripplePos = SIMD2<Float>(Float(pt.x), Float(pt.y))
            rippleStart = CACurrentMediaTime()
        }

        func triggerScan() {
            scanStart = CACurrentMediaTime()
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let queue, let pipeline,
                  let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
            let now = CACurrentMediaTime()
            let ripAge = Float(now - rippleStart)
            let scanAge = Float(now - scanStart)
            var u = WindowOverlayHUD.ShaderUniforms(
                resolution: SIMD2<Float>(Float(max(1, view.bounds.width)), Float(max(1, view.bounds.height))),
                ripplePos: ripplePos,
                time: Float(now - startTime),
                borderInset: 14.0,
                cornerRadius: 14.0,
                pausedFlag: pausedState ? 1.0 : 0.0,
                rippleAge: (ripAge >= 0 && ripAge < 0.85) ? ripAge : -1.0,
                scanAge: (scanAge >= 0 && scanAge < 1.15) ? scanAge : -1.0,
                intensity: 1.0
            )
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentBytes(&u, length: MemoryLayout<WindowOverlayHUD.ShaderUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}

private struct MirrorUseHUDPreviewContainer: View {
    @State private var paused = false
    @State private var rippleCount = 0
    @State private var scanCount = 0

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MetalHUDPreviewCanvas(paused: paused, rippleTrigger: rippleCount, scanTrigger: scanCount)

            // Mock target window content inside the HUD frame
            VStack(spacing: 12) {
                Spacer()
                Text("BOSS直聘 / iPhone Mirroring")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                HStack(spacing: 8) {
                    Button("Target Lock") { rippleCount += 1 }
                    Button("Laser Scan") { scanCount += 1 }
                    Button(paused ? "Resume" : "Pause") { paused.toggle() }
                }
                .buttonStyle(.borderedProminent)
                .tint(paused ? .orange : .cyan)
                .padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Matching obsidian tactical telemetry badge
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(paused ? Color.orange : Color(red: 0.14, green: 0.95, blue: 1.0))
                    .frame(width: 6, height: 6)
                Text(paused ? "❚❚ PAUSED · AI LINK" : "AI LINK · BOSS直聘 · CLICK [Node.js]")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(paused ? Color.orange.opacity(0.95) : Color(red: 0.88, green: 0.98, blue: 1.0))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke((paused ? Color.orange : Color.cyan).opacity(0.65), lineWidth: 0.85)
            )
            .padding(.top, 26)
            .padding(.trailing, 26)
        }
        .frame(width: 420, height: 740)
    }
}

#Preview("MirrorUse Sci-Fi Metal HUD") {
    MirrorUseHUDPreviewContainer()
}
