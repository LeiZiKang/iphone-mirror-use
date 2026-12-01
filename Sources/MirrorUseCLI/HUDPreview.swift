import AppKit
import Metal
import MetalKit
import SwiftUI

/// Interactive SwiftUI `#Preview` for inspecting and tuning the Metal GPU activity HUD
/// directly inside Xcode Canvas (`⌥⌘P`).
struct MetalHUDPreviewCanvas: NSViewRepresentable {
    var paused: Bool = false
    var statusText: String = "MirrorUse · BOSS直聘 · click \"Node.js\""
    var rippleTrigger: Int = 0

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 740))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.13, alpha: 1.0).cgColor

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
            context.coordinator.triggerRipple(at: CGPoint(x: nsView.bounds.midX, y: nsView.bounds.midY * 0.72))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        struct Uniforms {
            var resolution: SIMD2<Float>
            var time: Float
            var borderInset: Float
            var cornerRadius: Float
            var pausedFlag: Float
            var ripplePos: SIMD2<Float>
            var rippleAge: Float
            var intensity: Float
        }

        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private let startTime = CACurrentMediaTime()
        var pausedState: Bool = false
        var lastRippleTrigger: Int = 0
        private var ripplePos: SIMD2<Float> = SIMD2<Float>(210, 260)
        private var rippleStart: Double = CACurrentMediaTime()

        private static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Uniforms {
            float2 resolution; float time; float borderInset; float cornerRadius;
            float pausedFlag; float2 ripplePos; float rippleAge; float intensity;
        };
        struct VOut { float4 position [[position]]; float2 uv; };
        vertex VOut vmain(uint vid [[vertex_id]]) {
            float2 pos[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
            VOut o; o.position = float4(pos[vid], 0, 1); o.uv = (pos[vid] + 1) * 0.5; return o;
        }
        float sdRoundedBox(float2 p, float2 b, float r) {
            float2 q = abs(p) - b + r;
            return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
        }
        fragment float4 fmain(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
            float2 px = float2(in.uv.x * u.resolution.x, (1.0 - in.uv.y) * u.resolution.y);
            float2 center = u.resolution * 0.5;
            float2 halfSize = max(float2(10.0), center - float2(u.borderInset));
            float d = sdRoundedBox(px - center, halfSize, u.cornerRadius);
            float absD = abs(d);
            float angle = atan2(px.y - center.y, px.x - center.x);
            float w1 = 0.5 + 0.5 * sin(angle * 2.0 - u.time * 3.0);
            float w2 = 0.5 + 0.5 * cos(angle * 3.0 + u.time * 2.1);
            float breath = 0.84 + 0.16 * sin(u.time * 3.5);
            float3 cyan = float3(0.05, 0.92, 1.00);
            float3 sapphire = float3(0.22, 0.52, 1.00);
            float3 violet = float3(0.68, 0.28, 1.00);
            float3 orange = float3(1.00, 0.58, 0.14);
            float3 baseCol = (u.pausedFlag > 0.5) ? orange : mix(mix(cyan, sapphire, w1), violet, w2 * 0.75);
            float coreLine = smoothstep(3.4, 0.9, absD);
            float outerHalo = exp(-absD * 0.20) * 0.62 * breath;
            float innerEdge = (d < 0.0) ? exp(-absD * 0.16) * 0.26 * breath : 0.0;
            float alpha = clamp((coreLine * 0.98 + outerHalo + innerEdge) * u.intensity, 0.0, 1.0);
            float3 col = baseCol * (coreLine * 1.25 + outerHalo * 1.1 + innerEdge);
            if (u.rippleAge >= 0.0 && u.rippleAge < 0.65) {
                float t = u.rippleAge / 0.65;
                float r1 = 8.0 + t * 34.0;
                float r2 = 4.0 + max(0.0, t - 0.14) * 26.0;
                float dist = length(px - u.ripplePos);
                float ring1 = smoothstep(3.0, 0.6, abs(dist - r1)) * (1.0 - t);
                float ring2 = smoothstep(2.2, 0.5, abs(dist - r2)) * max(0.0, 1.0 - t * 1.15) * 0.7;
                float dotCore = smoothstep(6.0, 1.2, dist) * (1.0 - t) * 0.95;
                float ripA = clamp((ring1 + ring2 + dotCore) * u.intensity, 0.0, 1.0);
                col = mix(col, mix(cyan, violet, t) * 1.2, ripA);
                alpha = max(alpha, ripA);
            }
            return float4(col * alpha, alpha);
        }
        """

        func setup(device: MTLDevice, queue: MTLCommandQueue, view: MTKView) {
            self.queue = queue
            guard let lib = try? device.makeLibrary(source: Self.shader, options: nil),
                  let vf = lib.makeFunction(name: "vmain"),
                  let ff = lib.makeFunction(name: "fmain") else { return }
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

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let queue, let pipeline,
                  let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }
            let now = CACurrentMediaTime()
            let ripAge = Float(now - rippleStart)
            var u = Uniforms(
                resolution: SIMD2<Float>(Float(max(1, view.bounds.width)), Float(max(1, view.bounds.height))),
                time: Float(now - startTime),
                borderInset: 14,
                cornerRadius: 16,
                pausedFlag: pausedState ? 1.0 : 0.0,
                ripplePos: ripplePos,
                rippleAge: (ripAge >= 0 && ripAge < 0.65) ? ripAge : -1.0,
                intensity: 1.0
            )
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}

private struct MetalHUDInteractivePreview: View {
    @State private var paused = false
    @State private var rippleCount = 0

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MetalHUDPreviewCanvas(paused: paused, rippleTrigger: rippleCount)
                .frame(width: 400, height: 700)

            HStack(spacing: 6) {
                Circle()
                    .fill(paused ? Color.orange : Color.cyan)
                    .frame(width: 7, height: 7)
                Text(paused ? "MirrorUse · PAUSED" : "MirrorUse · BOSS直聘 · click \"Node.js\"")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke((paused ? Color.orange : Color.cyan).opacity(0.65), lineWidth: 1))
            .padding(.top, 24)
            .padding(.trailing, 24)

            VStack {
                Spacer()
                HStack(spacing: 12) {
                    Button("Trigger Tap Ripple") { rippleCount += 1 }
                    Button(paused ? "Resume Glow" : "Preview Paused") { paused.toggle() }
                }
                .padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(width: 400, height: 700)
    }
}

#Preview("MirrorUse Metal HUD") {
    MetalHUDInteractivePreview()
}
