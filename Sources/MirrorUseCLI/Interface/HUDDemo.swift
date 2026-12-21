import AppKit
import Foundation
import MirrorUseCore

/// `mirror-use hud-demo`: shows the activity glow around a stand-in phone window and plays a short
/// read -> tap -> type -> paused sequence, so the effect can be previewed without touching any app.
enum HUDDemo {
    @MainActor private static var hud: WindowOverlayHUD?
    @MainActor private static var window: NSWindow?

    static func run(capturable: Bool, loops: Int, theme: GlowTheme, screenName: String?) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        MainActor.assumeIsolated { setUp(capturable: capturable, loops: loops, theme: theme, screenName: screenName) }
        app.run()
    }

    @MainActor
    private static func setUp(capturable: Bool, loops: Int, theme: GlowTheme, screenName: String?) {
        do {
            let size = NSSize(width: 330, height: 716)
            let chosen = screenName.flatMap { name in NSScreen.screens.first { $0.localizedName == name } } ?? NSScreen.main
            let screen = chosen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let origin = NSPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2 - 10)
            let window = NSWindow(
                contentRect: NSRect(origin: origin, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            let radius = (size.width * 0.135).rounded()
            window.contentView = FakePhoneView(frame: NSRect(origin: .zero, size: size), radius: radius)
            window.orderFrontRegardless()

            let hud = WindowOverlayHUD()
            Self.hud = hud // must outlive the scripted steps, or the frame loop dies with it
            Self.window = window
            hud.capturable = capturable
            hud.theme = theme
            let primaryH = NSScreen.screens.first?.frame.height ?? screen.height
            let frameDTO = RectDTO(
                x: Double(origin.x),
                y: Double(primaryH - origin.y - size.height),
                width: Double(size.width),
                height: Double(size.height)
            )
            let wid = UInt32(window.windowNumber)

            @MainActor func step(_ action: String, _ detail: String, finished: Bool, click: PointDTO? = nil,
                      paused: Bool = false, ms: Int? = nil) {
                hud.show(
                    windowFrame: frameDTO,
                    windowID: wid,
                    cornerRadius: Double(radius),
                    activity: HUDActivity(appName: "51job", action: action, detail: detail, finished: finished, elapsedMs: ms),
                    clickLocalPoint: click,
                    isPaused: paused,
                    triggerScan: action == "snapshot" && !finished,
                    lingerSeconds: finished ? 1.8 : 8
                )
            }

            let script: [(Double, @MainActor () -> Void)] = [
                (0.4, { step("snapshot", "reading screen", finished: false) }),
                (1.5, { step("snapshot", "42 nodes", finished: true, ms: 388) }),
                (2.3, { step("click", "搜索职位", finished: false, click: PointDTO(x: 165, y: 132)) }),
                (2.9, { step("click", "搜索职位", finished: true, ms: 214) }),
                (3.6, { step("type", "iOS 开发 上海", finished: false, click: nil) }),
                (4.8, { step("type", "iOS 开发 上海", finished: true, ms: 860) }),
                (5.6, { step("scroll", "down", finished: false) }),
                (6.4, { step("scroll", "down", finished: true, ms: 402) }),
                (7.4, { step("click", "Apply", finished: false, click: PointDTO(x: 240, y: 610), paused: true) }),
            ]
            let period = 10.0
            for loop in 0..<max(1, loops) {
                for (at, action) in script {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(loop) * period + at) {
                        MainActor.assumeIsolated { action() }
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(max(1, loops)) * period + 0.5) {
                exit(0)
            }
        }
    }
}

/// Dark stand-in for a phone screen with a few placeholder rows.
private final class FakePhoneView: NSView {
    private let radius: CGFloat

    init(frame: NSRect, radius: CGFloat) {
        self.radius = radius
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSGradient(
            starting: NSColor(srgbRed: 0.13, green: 0.14, blue: 0.18, alpha: 1),
            ending: NSColor(srgbRed: 0.05, green: 0.05, blue: 0.07, alpha: 1)
        )?.draw(in: path, angle: -90)
        NSColor(white: 1, alpha: 0.10).setFill()
        let w = bounds.width
        NSBezierPath(roundedRect: NSRect(x: 20, y: bounds.height - 150, width: w - 40, height: 36), xRadius: 18, yRadius: 18).fill()
        for i in 0..<6 {
            let y = bounds.height - 230 - CGFloat(i) * 82
            NSColor(white: 1, alpha: 0.07).setFill()
            NSBezierPath(roundedRect: NSRect(x: 20, y: y, width: w - 40, height: 66), xRadius: 14, yRadius: 14).fill()
            NSColor(white: 1, alpha: 0.16).setFill()
            NSBezierPath(roundedRect: NSRect(x: 34, y: y + 38, width: w * 0.45, height: 10), xRadius: 5, yRadius: 5).fill()
            NSColor(white: 1, alpha: 0.09).setFill()
            NSBezierPath(roundedRect: NSRect(x: 34, y: y + 18, width: w * 0.6, height: 8), xRadius: 4, yRadius: 4).fill()
        }
    }
}
