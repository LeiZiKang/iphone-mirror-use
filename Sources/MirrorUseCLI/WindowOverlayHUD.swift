import AppKit
import CoreGraphics
import Foundation
import Metal
import MetalKit
import MirrorUseCore
import QuartzCore

/// Metal GPU-rendered, 100% click-through, non-activating Sci-Fi tactical window activity HUD.
///
/// Visual design (pure Metal fragment shader on GPU):
/// - Razor-thin holographic perimeter rail with calibrated micro-ruler ticks.
/// - Dual high-velocity plasma comets orbiting the perimeter with HDR ice-white heads and cyan-indigo trails.
/// - Crisp L-shaped tactical corner reticle brackets at all 4 window corners.
/// - Translucent horizontal laser scan sweep triggered on OCR / snapshot actions.
/// - Multi-stage target-lock click reticle (spinning 4-arc bracket + hollow crosshair + shockwave + sightlines).
/// - Hardware vibrancy obsidian telemetry badge (`SF Mono`) with pulsing micro-LED.
/// - `mtkView.isPaused = true` when idle -> strictly 0% GPU & 0% CPU at rest.
/// - `ignoresMouseEvents = true`, `canBecomeKey = false`, `sharingType = .none` -> invisible to ScreenCaptureKit / OCR.
@MainActor
final class WindowOverlayHUD {
    private final class PassthroughPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    struct ShaderUniforms {
        var resolution: SIMD2<Float>
        var ripplePos: SIMD2<Float>
        var time: Float
        var borderInset: Float
        var cornerRadius: Float
        var pausedFlag: Float
        var rippleAge: Float
        var scanAge: Float
        var intensity: Float
        var pad0: Float = 0
    }

    static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 resolution;
        float2 ripplePos;
        float time;
        float borderInset;
        float cornerRadius;
        float pausedFlag;
        float rippleAge;
        float scanAge;
        float intensity;
        float pad0;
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

    // Approximate normalized clockwise perimeter progress in [0, 1) for uniform comet speed on any aspect ratio.
    float perimeterProgress(float2 p, float2 halfSize) {
        float w = halfSize.x * 2.0;
        float h = halfSize.y * 2.0;
        float perim = max(1.0, 2.0 * (w + h));
        float2 n = p / max(halfSize, float2(1.0));
        float dist = 0.0;
        if (abs(n.y) >= abs(n.x)) {
            if (p.y < 0.0) {
                // Top edge: left -> right
                dist = clamp(p.x + halfSize.x, 0.0, w);
            } else {
                // Bottom edge: right -> left
                dist = w + h + clamp(halfSize.x - p.x, 0.0, w);
            }
        } else {
            if (p.x >= 0.0) {
                // Right edge: top -> bottom
                dist = w + clamp(p.y + halfSize.y, 0.0, h);
            } else {
                // Left edge: bottom -> top
                dist = 2.0 * w + h + clamp(halfSize.y - p.y, 0.0, h);
            }
        }
        return fract(dist / perim);
    }

    float cometTrail(float pNorm, float head, float tailLen) {
        float delta = fract(head - pNorm);
        float inTail = smoothstep(tailLen, 0.0, delta);
        float headFlash = exp(-delta * 65.0);
        return pow(inTail, 3.2) * 0.85 + headFlash * 1.15;
    }

    fragment float4 hudFragment(VertexOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        // Pixel coordinates with top-left origin matching macOS window-local coordinates.
        float2 px = float2(in.uv.x * u.resolution.x, (1.0 - in.uv.y) * u.resolution.y);
        float2 center = u.resolution * 0.5;
        float2 halfSize = max(float2(16.0), center - float2(u.borderInset));
        float2 p = px - center;

        float d = sdRoundedBox(p, halfSize, u.cornerRadius);
        float absD = abs(d);
        bool isPaused = (u.pausedFlag > 0.5);

        // Tactical color palette: Arctic Cyan / Electric Sapphire / Ice-White HDR core (Amber when paused)
        float3 iceWhite = float3(0.88, 0.98, 1.00);
        float3 cyberCyan = float3(0.06, 0.90, 1.00);
        float3 deepIndigo = float3(0.18, 0.42, 1.00);
        float3 amberHot = float3(1.00, 0.84, 0.42);
        float3 amberCore = float3(1.00, 0.54, 0.10);

        float3 primaryCol = isPaused ? amberCore : cyberCyan;
        float3 secondaryCol = isPaused ? float3(0.85, 0.28, 0.05) : deepIndigo;
        float3 hotCol = isPaused ? amberHot : iceWhite;

        float3 col = float3(0.0);
        float alpha = 0.0;

        // 1) Razor-sharp 1.1px holographic perimeter rail + subtle micro-ruler ticks
        float rail = smoothstep(1.35, 0.35, absD) * 0.34;
        float pNorm = perimeterProgress(p, halfSize);
        float perimPx = 2.0 * (halfSize.x * 2.0 + halfSize.y * 2.0);
        float tickWave = smoothstep(0.86, 0.98, abs(sin(pNorm * perimPx * (3.14159265 / 18.0))));
        float tickMask = smoothstep(4.0, 1.2, absD) * step(0.0, d) * tickWave * 0.22;

        // 2) Dual high-velocity plasma comets orbiting the perimeter
        float speed = isPaused ? 0.09 : 0.28;
        float c1 = cometTrail(pNorm, fract(u.time * speed), 0.20);
        float c2 = cometTrail(pNorm, fract(u.time * speed + 0.5), 0.16);
        float comet = max(c1, c2 * 0.85);
        float cometCore = smoothstep(2.2, 0.5, absD) * comet;
        float cometBloom = exp(-absD * 0.24) * comet * 0.55;
        float innerRim = (d < 0.0) ? exp(-absD * 0.28) * (0.10 + 0.22 * comet) : 0.0;

        float3 railCol = mix(secondaryCol, primaryCol, 0.65);
        col += railCol * (rail + tickMask + innerRim);
        col += mix(primaryCol, hotCol, clamp(comet * 0.85, 0.0, 1.0)) * (cometCore * 1.15 + cometBloom);
        alpha = max(alpha, clamp(rail + tickMask + innerRim + cometCore * 0.95 + cometBloom * 0.85, 0.0, 1.0));

        // 3) Four-corner L-shaped tactical reticle brackets (JARVIS / VisionOS lock-on frame)
        float2 cornerDist = halfSize - abs(p);
        float bracketLen = min(30.0, min(halfSize.x, halfSize.y) * 0.38);
        float inCornerZone = step(min(cornerDist.x, cornerDist.y), 6.0) * step(max(cornerDist.x, cornerDist.y), bracketLen);
        float cornerBreath = 0.78 + 0.22 * sin(u.time * (isPaused ? 2.4 : 4.2));
        float bracketStroke = smoothstep(2.4, 0.7, abs(d - 2.0)) * inCornerZone * cornerBreath;
        float bracketGlow = exp(-abs(d - 2.0) * 0.35) * inCornerZone * 0.42 * cornerBreath;
        float3 bracketCol = mix(primaryCol, hotCol, 0.45);
        col += bracketCol * (bracketStroke * 1.25 + bracketGlow);
        alpha = max(alpha, clamp(bracketStroke * 0.98 + bracketGlow, 0.0, 1.0));

        // 4) Holographic laser scan sweep (on snapshot/OCR or periodic subtle ambient telemetry pass)
        float scanT = -1.0;
        if (u.scanAge >= 0.0 && u.scanAge < 1.15) {
            scanT = u.scanAge / 1.15;
        } else if (!isPaused) {
            float cycle = fract(u.time * 0.19);
            if (cycle < 0.24) {
                scanT = cycle / 0.24;
            }
        }
        if (scanT >= 0.0 && d < 0.0) {
            float scanY = mix(-halfSize.y + 8.0, halfSize.y - 8.0, scanT);
            float dy = scanY - p.y; // > 0 means above the downward-moving laser line
            float fadeEnds = sin(scanT * 3.14159265);
            float beamLine = smoothstep(1.8, 0.2, abs(dy)) * 0.42 * fadeEnds;
            float wake = (dy > 0.0 && dy < 44.0) ? exp(-dy * 0.085) * 0.095 * fadeEnds : 0.0;
            // Subtle micro-grid shimmer inside the scan wake
            float gridX = 0.75 + 0.25 * smoothstep(0.85, 1.0, abs(sin(px.x * 0.35)));
            float scanA = (beamLine + wake * gridX);
            // Bright edge sparks where the laser beam intersects left & right rails
            float edgeSpark = smoothstep(18.0, 0.0, abs(abs(p.x) - halfSize.x)) * smoothstep(3.5, 0.3, abs(dy)) * 0.85 * fadeEnds;
            col += mix(primaryCol, hotCol, 0.5) * (beamLine * 1.15 + edgeSpark * 1.4) + primaryCol * (wake * gridX);
            alpha = max(alpha, clamp(scanA + edgeSpark * 0.9, 0.0, 1.0));
        }

        // 5) Precision Sci-Fi Target-Lock click reticle (rotating 4-arc lock ring + hollow crosshair + shockwave)
        if (u.rippleAge >= 0.0 && u.rippleAge < 0.85) {
            float t = u.rippleAge / 0.85;
            float env = smoothstep(0.0, 0.06, t) * (1.0 - smoothstep(0.62, 1.0, t));
            float2 rp = px - u.ripplePos;
            float dist = length(rp);
            float ang = atan2(rp.y, rp.x);

            // Stage A: Rotating 4-segment tactical lock ring snapping inward from r=38 -> r=15
            float snapT = 1.0 - pow(1.0 - min(1.0, t * 2.1), 3.0);
            float lockR = mix(38.0, 15.0, snapT) + max(0.0, t - 0.55) * 14.0;
            float rotAng = ang + (1.0 - snapT) * 2.2 + t * 0.8;
            float segMask = smoothstep(-0.15, 0.25, cos(rotAng * 4.0));
            float lockRing = smoothstep(2.1, 0.45, abs(dist - lockR)) * segMask * env;

            // Stage B: Expanding thin shockwave ring
            float waveR = 6.0 + t * 46.0;
            float shockwave = smoothstep(1.8, 0.3, abs(dist - waveR)) * pow(1.0 - t, 1.5) * 0.72;

            // Stage C: Crisp 4-way hollow crosshair ticks + subtle targeting sightlines
            float onAxisX = smoothstep(1.3, 0.25, abs(rp.y)) * step(5.0, abs(rp.x)) * step(abs(rp.x), 14.0);
            float onAxisY = smoothstep(1.3, 0.25, abs(rp.x)) * step(5.0, abs(rp.y)) * step(abs(rp.y), 14.0);
            float crosshair = max(onAxisX, onAxisY) * env * 0.95;

            float guideX = smoothstep(0.9, 0.15, abs(rp.y)) * step(18.0, abs(rp.x)) * exp(-(abs(rp.x) - 18.0) * 0.065);
            float guideY = smoothstep(0.9, 0.15, abs(rp.x)) * step(18.0, abs(rp.y)) * exp(-(abs(rp.y) - 18.0) * 0.065);
            float sightlines = max(guideX, guideY) * (1.0 - t) * 0.30;

            // Stage D: Hot center impact diamond flash
            float impactFlash = smoothstep(4.5, 0.6, dist) * pow(1.0 - t, 2.2) * 1.1;

            float retA = clamp(lockRing + shockwave + crosshair + sightlines + impactFlash, 0.0, 1.0);
            float3 retCol = mix(primaryCol, hotCol, clamp(impactFlash * 0.9 + crosshair * 0.6, 0.0, 1.0));
            col = mix(col, retCol * 1.25, retA);
            alpha = max(alpha, retA);
        }

        alpha = clamp(alpha * u.intensity, 0.0, 1.0);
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

        var borderInset: Float = 14.0
        var isPausedState: Bool = false
        var intensity: Float = 1.0
        private var ripplePos: SIMD2<Float> = .zero
        private var rippleStartTime: Double = -10.0
        private var scanStartTime: Double = -10.0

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

        func triggerScan() {
            scanStartTime = CACurrentMediaTime()
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

            let now = CACurrentMediaTime()
            let w = Float(view.bounds.width)
            let h = Float(view.bounds.height)
            let ripAge = Float(now - rippleStartTime)
            let scanAge = Float(now - scanStartTime)

            var uniforms = ShaderUniforms(
                resolution: SIMD2<Float>(max(1, w), max(1, h)),
                ripplePos: ripplePos,
                time: Float(now - startTime),
                borderInset: borderInset,
                cornerRadius: 14.0,
                pausedFlag: isPausedState ? 1.0 : 0.0,
                rippleAge: (ripAge >= 0 && ripAge < 0.85) ? ripAge : -1.0,
                scanAge: (scanAge >= 0 && scanAge < 1.15) ? scanAge : -1.0,
                intensity: intensity
            )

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

    func show(
        windowFrame: RectDTO,
        label: String,
        clickLocalPoint: PointDTO?,
        isPaused: Bool,
        triggerScan: Bool = false,
        lingerSeconds: TimeInterval = 2.6
    ) {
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
        if triggerScan {
            renderer?.triggerScan()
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

        // Sleek obsidian tactical telemetry badge (hardware vibrancy + SF Mono)
        let pill = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 180, height: 22))
        pill.material = .hudWindow
        pill.appearance = NSAppearance(named: .darkAqua)
        pill.blendingMode = .behindWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 6
        pill.layer?.masksToBounds = true
        pill.layer?.borderWidth = 0.85
        pill.layer?.borderColor = NSColor(calibratedRed: 0.08, green: 0.90, blue: 1.0, alpha: 0.65).cgColor

        let dot = NSView(frame: NSRect(x: 8, y: 8, width: 6, height: 6))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 1.5
        dot.layer?.backgroundColor = NSColor(calibratedRed: 0.14, green: 0.95, blue: 1.0, alpha: 1.0).cgColor
        pill.addSubview(dot)

        let lbl = NSTextField(labelWithString: "AI LINK")
        lbl.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        lbl.textColor = NSColor(calibratedRed: 0.88, green: 0.98, blue: 1.0, alpha: 0.96)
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
        lbl.stringValue = isPaused ? "❚❚ PAUSED · \(text)" : text
        lbl.sizeToFit()

        let maxW = max(140, containerSize.width - pad * 2 - 24)
        let pillH: CGFloat = 22
        let pillW = min(maxW, lbl.frame.width + 28)
        let pillX = max(pad + 10, containerSize.width - pad - pillW - 12)
        let pillY = containerSize.height - pad - pillH - 12

        pill.frame = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
        dot.frame = NSRect(x: 8, y: (pillH - 6) / 2, width: 6, height: 6)
        dot.layer?.backgroundColor = isPaused
            ? NSColor(calibratedRed: 1.0, green: 0.60, blue: 0.12, alpha: 1.0).cgColor
            : NSColor(calibratedRed: 0.14, green: 0.95, blue: 1.0, alpha: 1.0).cgColor
        pill.layer?.borderColor = isPaused
            ? NSColor(calibratedRed: 1.0, green: 0.60, blue: 0.12, alpha: 0.8).cgColor
            : NSColor(calibratedRed: 0.08, green: 0.90, blue: 1.0, alpha: 0.65).cgColor
        lbl.textColor = isPaused
            ? NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.64, alpha: 0.98)
            : NSColor(calibratedRed: 0.88, green: 0.98, blue: 1.0, alpha: 0.96)
        lbl.frame = NSRect(x: 19, y: (pillH - lbl.frame.height) / 2, width: pillW - 25, height: lbl.frame.height)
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
