import SwiftUI

struct PillAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private var pending: Task<Void, Never>?
        var screenRect: CGRect? { window?.convertToScreen(convert(bounds, to: nil)) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            pending?.cancel()
            (window as? BoardPanel)?.pillAnchor = self
            if window != nil && trackingAreas.isEmpty {
                addTrackingArea(NSTrackingArea(rect: .zero,
                    options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                    owner: self, userInfo: nil))
            }
        }

        override func mouseEntered(with event: NSEvent) { enter() }
        override func mouseMoved(with event: NSEvent) { enter() }
        override func mouseExited(with event: NSEvent) { resolveExit() }

        func enter() {
            guard let panel = window as? BoardPanel, !panel.dragging else { return }
            pending?.cancel()
            panel.onHover(true)
        }

        // Keep sampling while in the margin: moving beyond it produces no second exit event.
        func resolveExit(location: @escaping () -> CGPoint = { NSEvent.mouseLocation }) {
            guard let panel = window as? BoardPanel, !panel.dragging else { return }
            pending?.cancel()
            pending = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(110))
                    guard !Task.isCancelled, let self, let panel = self.window as? BoardPanel,
                          !panel.dragging, let rect = self.screenRect else { return }
                    let point = location()
                    if rect.contains(point) { return }
                    let margin = rect.insetBy(dx: -6, dy: -6)
                    if point.x < margin.minX || point.x > margin.maxX ||
                        point.y < margin.minY || point.y > margin.maxY {
                        panel.onHover(false)
                        return
                    }
                }
            }
        }
    }
}
