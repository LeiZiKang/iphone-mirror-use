import AppKit
import CoreGraphics
import Foundation
import Metal
import MetalKit
import MirrorUseCore
import QuartzCore

/// Metal GPU-rendered, 100% click-through, non-activating floating window activity indicator.
///
/// Design highlights:
/// - Renders the flowing cyan-to-violet glowing border halo and expanding tap ripple purely on the GPU
///   via an inline Metal fragment shader (`MTKView`), keeping CPU usage near 0%.
/// - Sets `mtkView.isPaused = true` whenever idle/hidden -> strictly 0% GPU & 0% CPU at rest.
/// - Uses `NSVisualEffectView` (hardware vibrancy pill) for the compact status badge.
/// - Sets `panel.ignoresMouseEvents = true`, `canBecomeKey = false`, and `panel.sharingType = .none`
///   so it never steals focus, never blocks clicks, and never appears in ScreenCaptureKit screenshots/OCR.
@MainActor
final class WindowOverlayHUD {
    private final class PassthroughPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private struct ShaderUniforms {
        var resolution: SIMD2<Float>
        var time: Float
        var borderInset: Float
        var cornerRadius: Float
        var pausedFlag: Float
        var ripplePos: SIMD2<Float>
        var rippleAge: Float
        var intensity: Float
    }

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 resolution;
        float time;
        float borderInset;
        float cornerRadius;
        float pausedFlag;
        float2 ripplePos;
        float rippleAge;
        float intensity;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut hudVertex(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = (pos[vid] + 1.0) * 0.5;
        return out;
    }

    float sdRoundedBox(float2 p, float2 b, float r) {
        float2 q = abs(p) - b + r;
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    }

    fragment float4 hudFragment(VertexOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        // Pixel coords with top-left origin matching window-local coordinates.
        float2 px = float2(in.uv.x * u.resolution.x, (1.0 - in.uv.y) * u.resolution.y);
        float2 center = u.resolution * 0.5;
        float2 halfSize = max(float2(10.0), center - float2(u.borderInset));

        float d = sdRoundedBox(px - center, halfSize, u.cornerRadius);
        float absD = abs(d);

        // Flowing iridescent gradient around perimeter (Apple Intelligence / cyan -> electric blue -> violet -> magenta)
        float angle = atan2(px.y - center.y, px.x - center.x);
        float w1 = 0.5 + 0.5 * sin(angle * 2.0 - u.time * 3.0);
        float w2 = 0.5 + 0.5 * cos(angle * 3.0 + u.time * 2.1);
        float breath = 0.84 + 0.16 * sin(u.time * 3.5);

        float3 cyan = float3(0.05, 0.92, 1.00);
        float3 sapphire = float3(0.22, 0.52, 1.00);
        float3 violet = float3(0.68, 0.28, 1.00);
        float3 orange = float3(1.00, 0.58, 0.14);
        float3 flowCol = mix(mix(cyan, sapphire, w1), violet, w2 * 0.75);
        float3 baseCol = (u.pausedFlag > 0.5) ? orange : flowCol;

        // Crisp 3.2px core stroke + vivid GPU inner/outer glow halo
        float coreLine = smoothstep(3.4, 0.9, absD);
        float outerHalo = exp(-absD * 0.20) * 0.62 * breath;
        float innerEdge = (d < 0.0) ? exp(-absD * 0.16) * 0.26 * breath : 0.0;
        float borderAlpha = clamp((coreLine * 0.98 + outerHalo + innerEdge) * u.intensity, 0.0, 1.0);
        float3 col = baseCol * (coreLine * 1.25 + outerHalo * 1.1 + innerEdge);
        float alpha = borderAlpha;

        // Vivid 60fps GPU double-ring tap ripple at synthetic click coordinate
        if (u.rippleAge >= 0.0 && u.rippleAge < 0.65) {
            float t = u.rippleAge / 0.65;
            float r1 = 8.0 + t * 34.0;
            float r2 = 4.0 + max(0.0, t - 0.14) * 26.0;
            float dist = length(px - u.ripplePos);
            float ring1 = smoothstep(3.0, 0.6, abs(dist - r1)) * (1.0 - t);
            float ring2 = smoothstep(2.2, 0.5, abs(dist - r2)) * max(0.0, 1.0 - t * 1.15) * 0.7;
            float dotCore = smoothstep(6.0, 1.2, dist) * (1.0 - t) * 0.95;
            float ripA = clamp((ring1 + ring2 + dotCore) * u.intensity, 0.0, 1.0);
            float3 ripCol = mix(cyan, violet, t);
            col = mix(col, ripCol * 1.2, ripA);
            alpha = max(alpha, ripA);
        }

        // Premultiplied alpha output for transparent Metal compositor layer
        return float4(col * alpha, alpha);
    }
    """

    @MainActor
    private final class MetalBorderRenderer: NSObject, MTKViewDelegate {
        private let device: MTLDevice
        private let queue: MTLCommandQueue
        private let pipeline: MTLRenderPipelineState
        private let startTime = CACurrentMediaTime()

        var borderInset: Float = 8.0
        var isPausedState: Bool = false
        var intensity: Float = 1.0
        private var ripplePos: SIMD2<Float> = .zero
        private var rippleStartTime: Double = -10.0

        init?(mtkView: MTKView) {
            guard let dev = MTLCreateSystemDefaultDevice(),
                  let q = dev.makeCommandQueue() else { return nil }
            self.device = dev
            self.queue = q

            do {
                let lib = try dev.makeLibrary(source: WindowOverlayHUD.metalShaderSource, options: nil)
                guard let vf = lib.makeFunction(name: "hudVertex"),
                      let ff = lib.makeFunction(name: "hudFragment") else { return nil }
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vf
                desc.fragmentFunction = ff
                desc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                self.pipeline = try dev.makeRenderPipelineState(descriptor: desc)
            } catch {
                fputs("[mirror-use hud] Metal shader compile failed: \(error)\n", stderr)
                return nil
            }
            super.init()

            mtkView.device = dev
            mtkView.layer?.isOpaque = false
            mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            mtkView.preferredFramesPerSecond = 60
            mtkView.enableSetNeedsDisplay = false
            mtkView.isPaused = true
            mtkView.delegate = self
        }

        func triggerRipple(at pxPoint: CGPoint) {
            ripplePos = SIMD2<Float>(Float(pxPoint.x), Float(pxPoint.y))
            rippleStartTime = CACurrentMediaTime()
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

            let now = CACurrentMediaTime()
            let scale = Float(view.window?.backingScaleFactor ?? 2.0)
            let w = Float(view.bounds.width)
            let h = Float(view.bounds.height)
            let ripAge = Float(now - rippleStartTime)

            var uniforms = ShaderUniforms(
                resolution: SIMD2<Float>(max(1, w), max(1, h)),
                time: Float(now - startTime),
                borderInset: borderInset,
                cornerRadius: 14.0,
                pausedFlag: isPausedState ? 1.0 : 0.0,
                ripplePos: ripplePos,
                rippleAge: (ripAge >= 0 && ripAge < 0.65) ? ripAge : -1.0,
                intensity: intensity
            )
            _ = scale

            enc.setRenderPipelineState(pipeline)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }

    private var panel: PassthroughPanel?
    private var mtkView: MTKView?
    private var renderer: MetalBorderRenderer?
    private var pillContainer: NSVisualEffectView?
    private var pillDot: NSView?
    private var pillLabel: NSTextField?
    private var hideWorkItem: DispatchWorkItem?
    var enabled: Bool = true
    private let pad: CGFloat = 14.0

    func show(windowFrame: RectDTO, label: String, clickLocalPoint: PointDTO?, isPaused: Bool, lingerSeconds: TimeInterval = 2.6) {
        guard enabled else {
            hideImmediately()
            return
        }

        // Ensure app is never hidden (without stealing foreground activation) so the floating panel renders.
        NSApp.unhideWithoutActivation()

        hideWorkItem?.cancel()
        let primaryH = NSScreen.screens.first?.frame.height ?? 1080.0
        let appKitFrame = NSRect(
            x: CGFloat(windowFrame.x) - pad,
            y: primaryH - CGFloat(windowFrame.y + windowFrame.height) - pad,
            width: CGFloat(windowFrame.width) + pad * 2,
            height: CGFloat(windowFrame.height) + pad * 2
        )

        ensurePanel(frame: appKitFrame)
        guard let p = panel, let mv = mtkView else { return }

        p.setFrame(appKitFrame, display: false)
        mv.frame = NSRect(origin: .zero, size: appKitFrame.size)

        renderer?.isPausedState = isPaused
        renderer?.intensity = 1.0
        if let pt = clickLocalPoint {
            renderer?.triggerRipple(at: CGPoint(x: pad + CGFloat(pt.x), y: pad + CGFloat(pt.y)))
        }
        updatePill(text: label, isPaused: isPaused, containerSize: appKitFrame.size)

        p.alphaValue = 1.0
        p.orderFrontRegardless()
        mv.isPaused = false

        let work = DispatchWorkItem { [weak self] in
            self?.fadeOut()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lingerSeconds, execute: work)
    }

    private func ensurePanel(frame: NSRect) {
        if panel != nil { return }

        let p = PassthroughPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        // Exclude overlay from ScreenCaptureKit so screenshots and Vision OCR never see it.
        p.sharingType = .none

        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]

        let mv = MTKView(frame: NSRect(origin: .zero, size: frame.size))
        mv.autoresizingMask = [.width, .height]
        mv.wantsLayer = true
        mv.layer?.backgroundColor = NSColor.clear.cgColor
        mv.colorPixelFormat = .bgra8Unorm
        let rend = MetalBorderRenderer(mtkView: mv)
        rend?.borderInset = Float(pad)
        root.addSubview(mv)

        // Hardware-composited vibrancy pill badge (zero CPU redraw)
        let pill = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        pill.material = .hudWindow
        pill.blendingMode = .behindWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 12
        pill.layer?.masksToBounds = true
        pill.layer?.borderWidth = 1.0
        pill.layer?.borderColor = NSColor(calibratedRed: 0.22, green: 0.88, blue: 1.0, alpha: 0.55).cgColor

        let dot = NSView(frame: NSRect(x: 9, y: 8.5, width: 7, height: 7))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = NSColor(calibratedRed: 0.16, green: 0.94, blue: 1.0, alpha: 1.0).cgColor
        pill.addSubview(dot)

        let lbl = NSTextField(labelWithString: "MirrorUse")
        lbl.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        lbl.textColor = .white
        lbl.lineBreakMode = .byTruncatingTail
        lbl.maximumNumberOfLines = 1
        pill.addSubview(lbl)

        root.addSubview(pill)
        p.contentView = root

        self.panel = p
        self.mtkView = mv
        self.renderer = rend
        self.pillContainer = pill
        self.pillDot = dot
        self.pillLabel = lbl
    }

    private func updatePill(text: String, isPaused: Bool, containerSize: CGSize) {
        guard let pill = pillContainer, let dot = pillDot, let lbl = pillLabel else { return }
        lbl.stringValue = text
        lbl.sizeToFit()

        let maxW = max(120, containerSize.width - pad * 2 - 20)
        let pillH: CGFloat = 24
        let pillW = min(maxW, lbl.frame.width + 32)
        let pillX = max(pad + 8, containerSize.width - pad - pillW - 10)
        let pillY = containerSize.height - pad - pillH - 10

        pill.frame = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
        dot.frame = NSRect(x: 9, y: (pillH - 7) / 2, width: 7, height: 7)
        dot.layer?.backgroundColor = isPaused
            ? NSColor.systemOrange.cgColor
            : NSColor(calibratedRed: 0.16, green: 0.94, blue: 1.0, alpha: 1.0).cgColor
        pill.layer?.borderColor = isPaused
            ? NSColor.systemOrange.withAlphaComponent(0.75).cgColor
            : NSColor(calibratedRed: 0.22, green: 0.88, blue: 1.0, alpha: 0.6).cgColor
        lbl.frame = NSRect(x: 21, y: (pillH - lbl.frame.height) / 2, width: pillW - 29, height: lbl.frame.height)
    }

    func fadeOut() {
        guard let p = panel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.35
            p.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, let p = self.panel else { return }
                if p.alphaValue <= 0.05 {
                    self.mtkView?.isPaused = true // 0% GPU & 0% CPU while idle
                    p.orderOut(nil)
                }
            }
        })
    }

    func hideImmediately() {
        hideWorkItem?.cancel()
        mtkView?.isPaused = true
        panel?.orderOut(nil)
    }
}
