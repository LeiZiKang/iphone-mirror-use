import AppKit
import CoreGraphics
import Foundation
import Metal
import MetalKit
import MirrorUseCore
import QuartzCore

// MARK: - Activity description

/// What the HUD capsule says about the action in progress.
struct HUDActivity {
    var appName: String
    var action: String
    var detail: String
    var finished: Bool
    var elapsedMs: Int?

    private static let verbs: [String: (active: String, done: String)] = [
        "click": ("Tapping", "Tapped"),
        "fill": ("Filling", "Filled"), "type": ("Typing", "Typed"), "paste": ("Pasting", "Pasted"),
        "key": ("Pressing", "Pressed"),
        "swipe": ("Swiping", "Swiped"),
        "scroll": ("Scrolling", "Scrolled"),
        "snapshot": ("Reading screen", "Read screen"),
        "ocr": ("Reading text", "Read text"),
        "screenshot": ("Capturing", "Captured"),
    ]

    var verb: String {
        let v = Self.verbs[action] ?? (action.capitalized, action.capitalized)
        return finished ? v.done : v.active
    }

    var detailText: String? {
        var d = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if d.isEmpty || d == "done" || d == "reading screen" { d = "" }
        if d.count > 28 { d = String(d.prefix(28)) + "…" }
        var parts: [String] = []
        if !d.isEmpty {
            parts.append(["click", "fill", "type", "paste"].contains(action) ? "“\(d)”" : d)
        }
        if finished, let ms = elapsedMs { parts.append("\(ms) ms") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Themes

/// A glow look: two close hues the light drifts between. Paused is always amber.
struct GlowTheme: Equatable {
    let id: String
    let name: String
    let a: SIMD3<Float>
    let b: SIMD3<Float>

    static let frost = GlowTheme(id: "frost", name: "Frost", a: SIMD3(0.80, 0.88, 1.00), b: SIMD3(1.00, 1.00, 1.00))
    static let sapphire = GlowTheme(id: "sapphire", name: "Sapphire", a: SIMD3(0.04, 0.46, 1.00), b: SIMD3(0.40, 0.74, 1.00))
    static let violet = GlowTheme(id: "violet", name: "Violet", a: SIMD3(0.40, 0.28, 1.00), b: SIMD3(0.70, 0.56, 1.00))
    static let mint = GlowTheme(id: "mint", name: "Mint", a: SIMD3(0.08, 0.82, 0.56), b: SIMD3(0.56, 1.00, 0.84))
    static let all: [GlowTheme] = [.violet, .sapphire, .frost, .mint]

    private static let defaultsKey = "glowTheme"
    /// Shared by the menu-bar daemon and the CLI (a suite named after the app's own bundle ID is unsupported).
    private static let defaults = UserDefaults(suiteName: "group.io.github.leizikang.iphonemirroruse")

    /// The theme picked in the menu bar. Violet unless changed.
    static var current: GlowTheme {
        named(defaults?.string(forKey: defaultsKey) ?? "") ?? .violet
    }

    static func save(_ theme: GlowTheme) {
        defaults?.set(theme.id, forKey: defaultsKey)
    }

    static func named(_ id: String) -> GlowTheme? { all.first { $0.id == id.lowercased() } }

    var colorA: NSColor { NSColor(srgbRed: CGFloat(a.x), green: CGFloat(a.y), blue: CGFloat(a.z), alpha: 1) }
    var colorB: NSColor { NSColor(srgbRed: CGFloat(b.x), green: CGFloat(b.y), blue: CGFloat(b.z), alpha: 1) }
}

// MARK: - GPU glow renderer (shared by the live HUD and the Xcode #Preview)

/// Renders the activity glow: a soft light in the current theme that flows around the target window's outline,
/// a tap ripple, and a light sweep for screen reads. Visibility, "busy" and "paused" are eased on the
/// CPU every frame so every transition is smooth, and the view pauses itself once fully faded.
@MainActor
final class GlowRenderer: NSObject, MTKViewDelegate {
    struct Uniforms {
        var resolution: SIMD2<Float>
        var winOrigin: SIMD2<Float>
        var winSize: SIMD2<Float>
        var ripplePos: SIMD2<Float>
        var time: Float
        var cornerRadius: Float
        var paused: Float
        var rippleAge: Float
        var scanAge: Float
        var level: Float
        var busy: Float
        var pad0: Float = 0
        var colorA: SIMD4<Float>
        var colorB: SIMD4<Float>
    }

    static let rippleDuration: Double = 0.9
    static let scanDuration: Double = 1.1

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 resolution;
        float2 winOrigin;
        float2 winSize;
        float2 ripplePos;
        float time;
        float cornerRadius;
        float paused;
        float rippleAge;
        float scanAge;
        float level;
        float busy;
        float pad0;
        float4 colorA;
        float4 colorB;
    };

    struct VOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VOut glowVertex(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        VOut o;
        o.position = float4(pos[vid], 0.0, 1.0);
        o.uv = (pos[vid] + 1.0) * 0.5;
        return o;
    }

    static float sdRoundRect(float2 p, float2 b, float r) {
        float2 q = abs(p) - b + r;
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    }

    // Theme duotone: drifts smoothly between two close hues (seamless, period 1).
    static float3 tint(constant Uniforms &u, float t) {
        float k = 0.5 + 0.5 * sin(t * 6.2831853);
        return mix(u.colorA.rgb, u.colorB.rgb, k);
    }

    // Paused palette: warm amber that slowly shifts toward honey.
    static float3 ember(float t) {
        float s = 0.5 + 0.5 * sin(t * 6.2831853);
        return mix(float3(1.00, 0.52, 0.16), float3(1.00, 0.76, 0.36), s);
    }

    fragment float4 glowFragment(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        // Top-left origin, in points, matching the panel layout.
        float2 px = float2(in.uv.x, 1.0 - in.uv.y) * u.resolution;
        float2 halfSize = max(u.winSize * 0.5, float2(8.0));
        float2 p = px - (u.winOrigin + halfSize);
        float radius = min(u.cornerRadius, min(halfSize.x, halfSize.y));
        float d = sdRoundRect(p, halfSize, radius); // < 0 inside the window, > 0 outside

        float lvl = clamp(u.level, 0.0, 1.0);
        float busy = clamp(u.busy, 0.0, 1.0);
        float paused = clamp(u.paused, 0.0, 1.0);
        float t = u.time;

        // Angle around the window, aspect-corrected so the flow moves evenly on tall windows.
        float2 n = p / halfSize;
        float ang = atan2(n.y, n.x) / 6.2831853 + 0.5;
        float theta = ang * 6.2831853;

        // Light pools that drift along the outline. Integer harmonics keep the loop seamless.
        float speed = mix(0.45, 1.0, busy) * (1.0 - 0.75 * paused);
        float e = 0.50 * sin(theta * 2.0 - t * 1.25 * speed)
                + 0.30 * sin(theta * 3.0 + t * 0.85 * speed + 1.7)
                + 0.20 * sin(theta * 5.0 - t * 1.90 * speed + 4.1);
        float energy = 0.64 + 0.36 * e;
        energy *= 0.93 + 0.07 * sin(t * mix(1.4, 2.4, busy));
        energy *= mix(1.0, 0.85, paused);

        float3 hue = tint(u, ang + t * mix(0.025, 0.06, busy));
        hue = mix(hue, ember(ang * 2.0 + t * 0.05), paused);

        // The halo "ignites" outward as the level rises, and widens while an action is running.
        float grow = smoothstep(0.0, 1.0, lvl);
        float outside = max(d, 0.0);
        float inside = max(-d, 0.0);
        float haloW = mix(3.0, mix(11.0, 16.0, busy), grow) * (0.7 + 0.3 * energy);
        float isOut = step(0.0, d);
        float halo = exp(-outside / haloW) * isOut * 0.80;
        float haze = exp(-outside / (haloW * 1.8)) * isOut * 0.26;
        float innerW = mix(1.5, mix(4.5, 7.0, busy), grow);
        float inner = exp(-inside / innerW) * (1.0 - isOut) * 0.42;
        float rim = smoothstep(1.3, 0.1, abs(d));

        // Fade to nothing before the panel edge so the halo never shows a hard cut.
        float edgeDist = min(min(px.x, px.y), min(u.resolution.x - px.x, u.resolution.y - px.y));
        float edgeFade = smoothstep(0.0, 14.0, edgeDist);
        halo *= edgeFade;
        haze *= edgeFade;

        float glow = (halo + haze + inner) * energy;
        float3 col = hue * glow;
        float rimA = rim * (0.50 + 0.50 * energy);
        col += mix(hue, float3(1.0), 0.40) * rimA * 1.15;
        // Low alpha for the soft parts: they add light instead of dimming what is behind them.
        float alpha = (halo + haze) * energy * 0.35 + inner * energy * 0.6 + rimA;
        col *= lvl;
        alpha *= lvl;

        // Screen read: a soft band of light sweeps down the window, flaring the edges as it passes.
        if (u.scanAge >= 0.0) {
            float st = clamp(u.scanAge / \(scanDuration), 0.0, 1.0);
            float ease = st * st * (3.0 - 2.0 * st);
            float y = mix(-halfSize.y - 24.0, halfSize.y + 24.0, ease);
            float dy = p.y - y;
            float fade = sin(st * 3.14159265);
            float insideMask = smoothstep(1.0, -3.0, d);
            float leading = exp(-dy * dy / 3.0) * 0.30;
            float trail = (dy < 0.0) ? exp(dy / 46.0) * 0.10 : 0.0;
            float scanA = (leading + trail) * fade * insideMask;
            float3 sc = mix(tint(u, n.x * 0.30 + 0.12 + t * 0.04), float3(1.0), 0.35);
            sc = mix(sc, ember(0.2), paused);
            float flare = exp(-dy * dy / (2.0 * 34.0 * 34.0)) * fade * exp(-abs(d) / 5.0) * 0.9;
            col += sc * scanA + hue * flare;
            alpha += scanA + flare * 0.6;
        }

        // Tap: a crisp ring that eases outward, an echo ring, and a soft bloom at the touch point.
        if (u.rippleAge >= 0.0) {
            float dur = \(rippleDuration);
            float2 rp = px - u.ripplePos;
            float dist = length(rp);
            float rt = clamp(u.rippleAge / dur, 0.0, 1.0);
            float r1 = mix(4.0, 42.0, 1.0 - pow(1.0 - rt, 3.0));
            float w1 = mix(1.1, 3.2, rt);
            float ring1 = exp(-pow((dist - r1) / w1, 2.0)) * pow(1.0 - rt, 1.5);
            float age2 = u.rippleAge - 0.12;
            float rt2 = clamp(age2 / dur, 0.0, 1.0);
            float r2 = mix(3.0, 26.0, 1.0 - pow(1.0 - rt2, 3.0));
            float ring2 = exp(-pow((dist - r2) / 2.0, 2.0)) * pow(1.0 - rt2, 2.0) * 0.5 * step(0.0, age2);
            float bloom = exp(-dist * dist / (2.0 * 8.0 * 8.0)) * pow(1.0 - rt, 2.4) * 0.55;
            float pin = smoothstep(3.4, 1.8, dist) * (1.0 - smoothstep(0.35, 0.8, rt));
            float3 rc = tint(u, atan2(rp.y, rp.x) / 6.2831853 + t * 0.25);
            rc = mix(rc, ember(0.3), paused);
            col += mix(rc, float3(1.0), 0.35) * ring1 * 1.1 + rc * (ring2 + bloom) + float3(1.0) * pin;
            alpha += ring1 + ring2 + bloom + pin;
        }

        // Premultiplied output. Color may exceed alpha: glow adds light rather than covering content,
        // and on EDR displays the brightest parts get real highlight headroom.
        return float4(col, clamp(alpha, 0.0, 1.0));
    }
    """

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let startTime = CACurrentMediaTime()
    private var lastFrame = CACurrentMediaTime()
    private static let debug = ProcessInfo.processInfo.environment["MIRROR_USE_HUD_DEBUG"] != nil
    private var lastDebugLog: Double = 0
    private var rippleStart: Double = -100
    private var scanStart: Double = -100

    /// Target window rectangle inside the view, in points, top-left origin.
    var windowRect: CGRect = .zero
    var cornerRadius: CGFloat = 16
    var ripplePoint: CGPoint = .zero
    var theme: GlowTheme = .current

    var targetLevel: Float = 0
    var targetBusy: Float = 0
    var targetPaused: Float = 0
    private(set) var level: Float = 0
    private var busy: Float = 0
    private var paused: Float = 0

    /// Called once the glow has fully faded out and nothing is animating.
    var onFadedOut: (() -> Void)?

    init?(view: MTKView) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.queue = queue

        view.device = device
        view.colorPixelFormat = .rgba16Float
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedSRGB)
            metalLayer.isOpaque = false
        }

        do {
            let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "glowVertex")
            desc.fragmentFunction = lib.makeFunction(name: "glowFragment")
            let att = desc.colorAttachments[0]!
            att.pixelFormat = view.colorPixelFormat
            att.isBlendingEnabled = true
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            self.pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            fputs("[mirror-use hud] Metal shader compile failed: \(error)\n", stderr)
            return nil
        }
        super.init()
        view.delegate = self
    }

    func ripple(at point: CGPoint) {
        ripplePoint = point
        rippleStart = CACurrentMediaTime()
    }

    func scan() {
        scanStart = CACurrentMediaTime()
    }

    /// Jumps straight to the targets (used by previews and when re-showing an already visible HUD).
    func snapToTargets() {
        level = targetLevel
        busy = targetBusy
        paused = targetPaused
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastFrame, 0), 0.1))
        lastFrame = now

        // Fast attack, softer release.
        let levelRate: Float = targetLevel > level ? 9 : 4.5
        level += (targetLevel - level) * (1 - exp(-dt * levelRate))
        busy += (targetBusy - busy) * (1 - exp(-dt * 5))
        paused += (targetPaused - paused) * (1 - exp(-dt * 6))

        let rippleAge = now - rippleStart
        let scanAge = now - scanStart
        let rippleLive = rippleAge >= 0 && rippleAge < Self.rippleDuration
        let scanLive = scanAge >= 0 && scanAge < Self.scanDuration
        if Self.debug, now - lastDebugLog > 0.2 {
            lastDebugLog = now
            fputs(String(format: "[hud] t=%.2f level=%.3f busy=%.2f paused=%.2f target=%.0f\n",
                         now - startTime, level, busy, paused, targetLevel), stderr)
        }

        if targetLevel == 0 && level < 0.004 && !rippleLive && !scanLive {
            level = 0
            onFadedOut?()
            return
        }

        guard let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        var u = Uniforms(
            resolution: SIMD2(Float(max(1, view.bounds.width)), Float(max(1, view.bounds.height))),
            winOrigin: SIMD2(Float(windowRect.minX), Float(windowRect.minY)),
            winSize: SIMD2(Float(windowRect.width), Float(windowRect.height)),
            ripplePos: SIMD2(Float(ripplePoint.x), Float(ripplePoint.y)),
            time: Float(now - startTime),
            cornerRadius: Float(cornerRadius),
            paused: paused,
            rippleAge: rippleLive ? Float(rippleAge) : -1,
            scanAge: scanLive ? Float(scanAge) : -1,
            level: level,
            busy: busy,
            colorA: SIMD4(theme.a, 1),
            colorB: SIMD4(theme.b, 1)
        )
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

// MARK: - Status capsule

/// Small dark capsule floating above the window: spinning theme-colored orb + "App  Verb “detail”".
@MainActor
final class ActivityPill: NSView {
    static let height: CGFloat = 26

    private let blur = NSVisualEffectView()
    private let orbHost = NSView()
    private let orb = CAGradientLayer()
    private let label = NSTextField(labelWithString: "")

    private static let emberColors: [CGColor] = [
        NSColor(srgbRed: 1.00, green: 0.52, blue: 0.16, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.76, blue: 0.36, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.52, blue: 0.16, alpha: 1),
    ].map(\.cgColor)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.wantsLayer = true
        blur.layer?.cornerRadius = Self.height / 2
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 0.5
        blur.layer?.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        addSubview(blur)

        orbHost.wantsLayer = true
        orb.type = .conic
        orb.startPoint = CGPoint(x: 0.5, y: 0.5)
        orb.endPoint = CGPoint(x: 0.5, y: 0)
        orb.cornerRadius = 4.5
        orb.masksToBounds = true
        orbHost.layer?.addSublayer(orb)
        blur.addSubview(orbHost)

        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        blur.addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Updates the content and returns the ideal width.
    @discardableResult
    func update(_ activity: HUDActivity, paused: Bool, theme: GlowTheme, maxWidth: CGFloat) -> CGFloat {
        let text = NSMutableAttributedString()
        let secondary = NSColor(white: 1, alpha: 0.55)
        if paused {
            text.append(NSAttributedString(string: "Paused", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor(srgbRed: 1.0, green: 0.80, blue: 0.50, alpha: 1),
            ]))
            text.append(NSAttributedString(string: "  ·  \(activity.appName)", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: secondary,
            ]))
        } else {
            text.append(NSAttributedString(string: activity.appName + "  ", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: secondary,
            ]))
            text.append(NSAttributedString(string: activity.verb, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor(white: 1, alpha: 0.95),
            ]))
            if let detail = activity.detailText {
                text.append(NSAttributedString(string: "  " + detail, attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: NSColor(white: 1, alpha: 0.72),
                ]))
            }
        }
        label.attributedStringValue = text
        label.sizeToFit()

        let orbSize: CGFloat = 9
        let leading: CGFloat = 10
        let gap: CGFloat = 7
        let trailing: CGFloat = 12
        let width = min(maxWidth, ceil(leading + orbSize + gap + label.frame.width + trailing))
        let h = Self.height

        frame.size = NSSize(width: width, height: h)
        blur.frame = bounds
        orbHost.frame = NSRect(x: leading, y: (h - orbSize) / 2, width: orbSize, height: orbSize)
        orb.frame = orbHost.bounds
        let labelX = leading + orbSize + gap
        label.frame = NSRect(
            x: labelX,
            y: (h - label.frame.height) / 2,
            width: max(10, width - labelX - trailing),
            height: label.frame.height
        )

        orb.colors = paused
            ? Self.emberColors
            : [theme.colorA, theme.colorB, theme.colorA].map(\.cgColor)
        let spinning = !paused && !activity.finished
        if spinning, orb.animation(forKey: "spin") == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -Double.pi * 2
            spin.duration = 1.4
            spin.repeatCount = .infinity
            orb.add(spin, forKey: "spin")
        } else if !spinning {
            orb.removeAnimation(forKey: "spin")
        }
        return width
    }
}

// MARK: - Overlay panel

/// Click-through, non-activating overlay that draws the activity glow around the window the agent
/// is operating. It stacks itself directly above that window (so other apps' windows still cover it),
/// follows the window if it moves, and costs nothing once faded out (the Metal view is paused).
/// `sharingType = .none` plus desktop-independent window capture keep it out of screenshots and OCR.
@MainActor
final class WindowOverlayHUD {
    private final class PassthroughPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// Room around the window for the halo.
    private let glowPad: CGFloat = 34
    /// Gap between the window and the status capsule.
    private let pillGap: CGFloat = 12

    private var panel: PassthroughPanel?
    private var mtkView: MTKView?
    private var renderer: GlowRenderer?
    private var pill: ActivityPill?
    private var lingerWork: DispatchWorkItem?
    private var trackTimer: Timer?

    private var targetWindowID: UInt32?
    private var windowFrameCG: CGRect = .zero
    private var cornerRadius: CGFloat = 16
    private var activity = HUDActivity(appName: "", action: "", detail: "", finished: true)
    private var isPaused = false
    private var lastOrderAt: CFTimeInterval = 0
    /// Held while the glow is on screen so App Nap can't throttle the display link mid-animation.
    private var activityToken: NSObjectProtocol?

    var enabled: Bool = true
    var theme: GlowTheme = .current {
        didSet { renderer?.theme = theme }
    }
    /// Lets `hud-demo --capturable` show the overlay in screenshots.
    var capturable: Bool = false

    func show(
        windowFrame: RectDTO,
        windowID: UInt32?,
        cornerRadius: Double?,
        activity: HUDActivity,
        clickLocalPoint: PointDTO?,
        isPaused: Bool,
        triggerScan: Bool,
        lingerSeconds: TimeInterval
    ) {
        guard enabled else {
            hideImmediately()
            return
        }
        // Keep the accessory app unhidden (without activating it) so the floating panel can render.
        NSApp.unhideWithoutActivation()

        self.targetWindowID = windowID
        self.windowFrameCG = CGRect(x: windowFrame.x, y: windowFrame.y, width: windowFrame.width, height: windowFrame.height)
        self.cornerRadius = CGFloat(cornerRadius ?? 16)
        self.activity = activity
        self.isPaused = isPaused

        ensurePanel()
        guard let panel, mtkView != nil, let renderer else { return }

        let wasVisible = panel.isVisible && renderer.level > 0.01
        layout()

        renderer.targetLevel = 1
        renderer.targetBusy = activity.finished ? 0 : 1
        renderer.targetPaused = isPaused ? 1 : 0
        if !wasVisible, isPaused { renderer.snapToTargets() }
        if let pt = clickLocalPoint, let wr = currentWindowRectInPanel() {
            renderer.ripple(at: CGPoint(x: wr.minX + CGFloat(pt.x), y: wr.minY + CGFloat(pt.y)))
        }
        if triggerScan { renderer.scan() }

        panel.alphaValue = 1
        if !panel.isVisible || !isStackedDirectlyAboveTarget() { orderPanel() }
        if activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Rendering the window activity glow"
            )
        }
        startTracking()

        lingerWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        lingerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lingerSeconds, execute: work)
    }

    /// Eases the glow out; the panel is removed once the shader reports it fully faded.
    func fadeOut() {
        lingerWork?.cancel()
        renderer?.targetLevel = 0
        renderer?.targetBusy = 0
        pill?.animator().alphaValue = 0
    }

    func hideImmediately() {
        lingerWork?.cancel()
        endActivity()
        stopTracking()
        panel?.orderOut(nil)
    }

    // MARK: Layout

    private func screenFor(appKitRect rect: NSRect) -> NSScreen? {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
    }

    private var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 1080 }

    private func appKitWindowRect() -> NSRect {
        NSRect(
            x: windowFrameCG.minX,
            y: primaryHeight - windowFrameCG.maxY,
            width: windowFrameCG.width,
            height: windowFrameCG.height
        )
    }

    private func currentWindowRectInPanel() -> CGRect? {
        guard let panel else { return nil }
        let w = appKitWindowRect()
        let pf = panel.frame
        // Convert to the renderer's top-left origin.
        return CGRect(x: w.minX - pf.minX, y: pf.maxY - w.maxY, width: w.width, height: w.height)
    }

    private func layout() {
        guard let panel, let mtkView, let renderer, let pill else { return }
        let win = appKitWindowRect()
        var frame = win.insetBy(dx: -glowPad, dy: -glowPad)

        let maxPillW = max(160, win.width + glowPad * 2 - 16)
        let pillW = pill.update(activity, paused: isPaused, theme: renderer.theme, maxWidth: maxPillW)
        let pillH = ActivityPill.height
        let visible = screenFor(appKitRect: win)?.visibleFrame ?? .infinite
        var pillY = win.maxY + pillGap
        if pillY + pillH > visible.maxY - 4 {
            pillY = win.minY - pillGap - pillH // no room above: hang it below the window
        }
        let pillRect = NSRect(x: win.midX - pillW / 2, y: pillY, width: pillW, height: pillH)
        frame = frame.union(pillRect.insetBy(dx: -4, dy: -4)).integral

        panel.setFrame(frame, display: false)
        mtkView.frame = NSRect(origin: .zero, size: frame.size)
        pill.frame.origin = NSPoint(x: pillRect.minX - frame.minX, y: pillRect.minY - frame.minY)
        pill.alphaValue = 1

        renderer.windowRect = currentWindowRectInPanel() ?? .zero
        renderer.cornerRadius = cornerRadius
    }

    /// Stacks the panel right above the target window; falls back to a floating level without one.
    private func orderPanel() {
        guard let panel else { return }
        lastOrderAt = CACurrentMediaTime()
        if let wid = targetWindowID, wid != 0 {
            panel.level = .normal
            panel.order(.above, relativeTo: Int(wid))
        } else {
            panel.level = .floating
            panel.orderFrontRegardless()
        }
    }

    /// True when nothing but our panel sits between the target window and the viewer, in z-order.
    private func isStackedDirectlyAboveTarget() -> Bool {
        guard let panel, let wid = targetWindowID, wid != 0 else { return true }
        let ours = CGWindowID(panel.windowNumber)
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], CGWindowID(wid)) as? [[String: Any]] else {
            return false
        }
        // Front-to-back list of windows above the target; ours must be the nearest normal-layer one
        // that overlaps the glow area.
        let glowArea = windowFrameCG.insetBy(dx: -glowPad, dy: -glowPad)
        let nearest = above.last { entry in
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0,
                  let dict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return false }
            return rect.intersects(glowArea)
        }
        return (nearest?[kCGWindowNumber as String] as? UInt32).map { $0 == ours } ?? false
    }

    // MARK: Frame loop + window tracking

    /// Our own 60 Hz loop. MTKView's built-in display link stops whenever macOS marks a transparent,
    /// click-through panel as occluded (which it does spuriously), freezing the glow mid-frame.
    private func startTracking() {
        guard trackTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.frameTick() }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        trackTimer = timer
    }

    private func stopTracking() {
        trackTimer?.invalidate()
        trackTimer = nil
    }

    private var tickCount = 0

    private func frameTick() {
        tickCount &+= 1
        if tickCount % 2 == 0 { trackTarget() }
        mtkView?.draw()
    }

    private func trackTarget() {
        guard let wid = targetWindowID, wid != 0 else { return }
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(wid)) as? [[String: Any]])?.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            fadeOut() // window closed
            return
        }
        let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? true
        if !onScreen {
            fadeOut() // minimized or on another Space
            return
        }
        if bounds != windowFrameCG {
            windowFrameCG = bounds
            layout()
        }
        // Apps reorder their own windows when one becomes main (background clicks and menu commands do
        // that), which can push the target above the glow; check often so the glow is back within ~0.1 s.
        let interval = (renderer?.targetBusy ?? 0) > 0 ? 0.03 : 0.1
        if CACurrentMediaTime() - lastOrderAt > interval {
            lastOrderAt = CACurrentMediaTime()
            if !isStackedDirectlyAboveTarget() { orderPanel() }
        }
    }

    private func endActivity() {
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    private func didFadeOut() {
        endActivity()
        stopTracking() // no frames are drawn while idle: 0% GPU
        panel?.orderOut(nil)
    }

    // MARK: Panel construction

    private func ensurePanel() {
        if panel != nil {
            panel?.sharingType = capturable ? .readOnly : .none
            return
        }
        let p = PassthroughPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.sharingType = capturable ? .readOnly : .none

        let root = NSView(frame: NSRect(origin: .zero, size: p.frame.size))
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]

        let mv = MTKView(frame: root.bounds)
        mv.autoresizingMask = [.width, .height]
        let rend = GlowRenderer(view: mv)
        rend?.onFadedOut = { [weak self] in self?.didFadeOut() }
        rend?.theme = theme
        mv.isPaused = true
        root.addSubview(mv)

        let pill = ActivityPill(frame: .zero)
        root.addSubview(pill)
        p.contentView = root

        panel = p
        mtkView = mv
        renderer = rend
        self.pill = pill
    }
}
