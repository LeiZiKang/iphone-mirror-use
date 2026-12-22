import SwiftUI
import MirrorUseCore

@MainActor
final class BoardModel: ObservableObject {
    @Published var pill: PillContent
    @Published var dockedLeft = false

    init(_ pill: PillContent) { self.pill = pill }
}

struct BoardView: View {
    @ObservedObject var model: BoardModel

    var body: some View {
        model.pill
            .background { PillAnchor() }
            .frame(width: BoardPanel.canvas.width, height: BoardPanel.canvas.height,
                   alignment: model.dockedLeft ? .leading : .trailing)
    }
}

struct PillContent: View {
    let state: Island.State
    var rows: [ActivityBoard.Row] = []
    var alert: String?
    var notice: String?
    var hover = false
    var live = false
    var onStop: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduced
    private let amber = Color(red: 1, green: 0.62, blue: 0.20)
    private var warning: Bool { state == .paused || state == .pausedCompact || state == .alert }
    private var active: Bool { state == .expanded || state == .compact }

    private func color(_ rgb: SIMD3<Float>) -> Color {
        Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }

    var body: some View {
        let theme = GlowTheme.current
        let tint = warning ? amber : color(theme.a)
        let drawer = hover && state == .expanded && (rows.count > 1 || notice != nil)
        let surface = Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.92)
        let border = tint.opacity(state == .alert ? 0.65 : warning ? 0.55 : 0.42)
        VStack(alignment: .leading, spacing: 0) {
            if let alert {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(amber)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(alert).font(.system(size: 11.5))
                        Text("Click to open MirrorUse Settings (Touch ID to resume)").font(.caption2).foregroundStyle(amber)
                    }.fixedSize(horizontal: false, vertical: true)
                }.padding(14).frame(width: 300, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    TimelineView(.animation(minimumInterval: 1/30, paused: !live || !active || reduced)) { time in
                        let angle = live && active && !reduced ? time.date.timeIntervalSinceReferenceDate / 2.2 : 0
                        Circle().strokeBorder(AngularGradient(colors: [tint, warning ? amber : color(theme.b), tint],
                                                               center: .center), lineWidth: 3)
                            .rotationEffect(.degrees(angle.truncatingRemainder(dividingBy: 1) * 360))
                            .overlay(Circle().fill(tint).frame(width: 7, height: 7).shadow(color: tint, radius: 4))
                    }.frame(width: 24, height: 24)
                    if state == .paused {
                        Text("Paused · Click to open Settings").foregroundStyle(amber).fontWeight(.medium)
                    } else if state == .done {
                        Text("Done")
                    } else if let row = rows.last, state == .expanded {
                        let verb = HUDActivity(appName: row.app, action: row.action,
                                               detail: row.detail, finished: false).verb
                        let detail = row.detail.isEmpty ? "" : " “\(row.detail)”"
                        (Text(row.app).fontWeight(.semibold).foregroundColor(.white.opacity(0.96))
                         + Text(" · \(verb)\(detail)").foregroundColor(.white.opacity(0.68)))
                            .lineLimit(1).frame(maxWidth: 185, alignment: .leading)
                    }
                    if active && rows.count > 1 {
                        Text("+\(rows.count - 1)").font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5).padding(.vertical, 2).background(tint.opacity(0.22), in: Capsule())
                    }
                    if active {
                        Button(action: onStop) {
                            RoundedRectangle(cornerRadius: 1.5).fill(Color(red: 1, green: 0.36, blue: 0.36))
                                .frame(width: 8.5, height: 8.5).padding(.horizontal, 9).frame(height: 24)
                                .background {
                                    Capsule(style: .circular)
                                        .pillSurface(.red.opacity(0.22), border: .red.opacity(0.55))
                                }
                                .contentShape(Capsule(style: .circular))
                        }.buttonStyle(.plain)
                            .background { if live { StopAnchor() } }
                            .accessibilityLabel("Stop all actions")
                    }
                }.font(.system(size: 12)).padding(.horizontal, state == .pausedCompact ? 7 : 8).frame(height: 38)
                if drawer {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rows) { row in
                            Text("\(row.app) · \(row.action) · \(row.caller) · \(max(0, Int(-row.started.timeIntervalSinceNow)))s")
                                .lineLimit(1)
                        }
                        if let notice { Text(notice).foregroundStyle(amber).fixedSize(horizontal: false, vertical: true) }
                    }.font(.system(size: 11)).padding(.horizontal, 14).padding(.bottom, 10).frame(width: 286, alignment: .leading)
                }
            }
        }
        .fixedSize()
        .background {
            if state == .alert || drawer {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .pillSurface(surface, border: border)
            } else {
                Capsule(style: .circular).pillSurface(surface, border: border)
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

// Track the actual button even when the drawer is wider than its header.
private struct StopAnchor: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? BoardPanel)?.stopAnchor = self
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}

private extension InsettableShape {
    func pillSurface(_ surface: Color, border: Color) -> some View {
        fill(surface)
            .overlay(inset(by: 0.5).stroke(border, lineWidth: 1))
            .clipShape(self)
    }
}
