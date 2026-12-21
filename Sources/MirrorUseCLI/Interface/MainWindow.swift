import AppKit
import ApplicationServices
import MirrorUseCore
import SwiftUI

// MARK: - Where the app shows itself

extension Presence {
    private static let key = "presence"
    private static let defaults = UserDefaults(suiteName: "group.io.github.leizikang.iphonemirroruse")

    static var current: Presence {
        get { stored(defaults?.string(forKey: key) ?? "") }
        set { defaults?.set(newValue.rawValue, forKey: key) }
    }
}

// MARK: - Permissions

enum PermissionKind: String, CaseIterable, Identifiable {
    case accessibility
    case screenRecording

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen & System Audio Recording"
        }
    }

    var purpose: String {
        switch self {
        case .accessibility: return "Tap, type and press keys in the apps an agent operates."
        case .screenRecording: return "Read the screen of those apps (screenshots and text recognition)."
        }
    }

    var settingsURL: URL {
        let anchor = self == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)")!
    }

    var isGranted: Bool {
        switch self {
        case .accessibility: return AXIsProcessTrusted()
        case .screenRecording: return CGPreflightScreenCaptureAccess()
        }
    }

    /// Makes macOS list MirrorUse on that page (switched off), then opens the page.
    @MainActor
    func openSettings() {
        switch self {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": false] as CFDictionary)
        case .screenRecording:
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        }
        NSWorkspace.shared.open(settingsURL)
    }
}

// MARK: - Shared UI state

@MainActor
final class MirrorUseModel: ObservableObject {
    @Published var paused = false
    @Published var activeApp: String?
    @Published var activeAction: String?
    @Published var recent: [ActivityEvent] = []
    @Published var granted: [PermissionKind: Bool] = [:]
    @Published var presence: Presence = Presence.current
    @Published var themeID: String = GlowTheme.current.id
    @Published var glowEnabled = true

    var allGranted: Bool { PermissionKind.allCases.allSatisfy { granted[$0] == true } }

    func refreshPermissions() {
        var next: [PermissionKind: Bool] = [:]
        for kind in PermissionKind.allCases { next[kind] = kind.isGranted }
        if next != granted { granted = next }
    }
}

/// What the window's buttons do; implemented by `DaemonUIController`.
@MainActor
struct MirrorUseActions {
    var resetPosition: () -> Void = {}
    var togglePause: () -> Void
    var setPresence: (Presence) -> Void
    var setTheme: (String) -> Void
    var restart: () -> Void
    var openPacks: () -> Void
    var quit: () -> Void
}

// MARK: - Main window

struct MainView: View {
    @ObservedObject var model: MirrorUseModel
    let actions: MirrorUseActions

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            statusCard
            permissionsSection
            settingsSection
            recentSection
            Spacer(minLength: 0)
            footer
        }
        .padding(20)
        .frame(width: 480)
        .frame(minHeight: 600)
    }

    private var statusColor: Color {
        if model.paused { return .orange }
        return model.activeApp == nil ? .secondary : Color(red: 0.55, green: 0.42, blue: 1.0)
    }

    private var statusTitle: String {
        if model.paused { return "Paused" }
        if let app = model.activeApp { return "Working in \(app)" }
        return model.allGranted ? "Ready" : "Needs permissions"
    }

    private var statusDetail: String {
        if model.paused { return "Agents can't operate any app until you resume." }
        if let action = model.activeAction, model.activeApp != nil { return "Current action: \(action)" }
        return model.allGranted
            ? "Waiting for an agent. Nothing runs in the background while idle."
            : "Grant the permissions below so agents can see and operate apps."
    }

    private var statusCard: some View {
        HStack(spacing: 14) {
            Circle()
                .fill(statusColor)
                .frame(width: 12, height: 12)
                .shadow(color: statusColor.opacity(0.7), radius: model.activeApp == nil ? 0 : 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(statusTitle).font(.headline)
                Text(statusDetail).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button(model.paused ? "Resume" : "Pause") { actions.togglePause() }
                .controlSize(.large)
                .tint(model.paused ? .orange : nil)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.5)))
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Permissions").font(.title3.weight(.semibold))
            ForEach(PermissionKind.allCases) { kind in
                let ok = model.granted[kind] == true
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(ok ? .green : .orange)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(kind.title).font(.body.weight(.medium))
                        Text(kind.purpose).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if ok {
                        Text("Granted").font(.caption.weight(.medium)).foregroundStyle(.green)
                    } else {
                        Button("Open Settings") { kind.openSettings() }
                    }
                }
                .padding(.vertical, 4)
            }
            if !model.allGranted {
                Text("Turn on MirrorUse in the page that opens. If it isn't listed, click + and choose MirrorUse, or drag it in from Finder. Screen Recording may need a restart of MirrorUse to take effect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Show MirrorUse in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    Button("Restart MirrorUse") { actions.restart() }
                }
                .controlSize(.small)
            }
        }
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Appearance").font(.title3.weight(.semibold))
            HStack {
                Text("Show in")
                Spacer()
                Picker("", selection: Binding(get: { model.presence }, set: { actions.setPresence($0) })) {
                    ForEach(Presence.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 350)
            }
            Button("Reset Floating Pill Position", action: actions.resetPosition)
            if model.presence != .dockOnly {
                Text("macOS hides menu bar icons that don't fit (common with many icons or a notch). If you can't see MirrorUse there, switch back to Dock.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("Activity glow (always on, so every action is visible)")
                Spacer()
                Picker("", selection: Binding(get: { model.themeID }, set: { actions.setTheme($0) })) {
                    ForEach(GlowTheme.all, id: \.id) { Text($0.name).tag($0.id) }
                }
                .frame(width: 120)
            }
        }
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent activity").font(.title3.weight(.semibold))
            if model.recent.isEmpty {
                Text("No actions yet.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(Array(model.recent.prefix(8).enumerated()), id: \.offset) { _, ev in
                    HStack {
                        Text(ev.timestamp.count >= 19 ? String(ev.timestamp.dropFirst(11).prefix(8)) : ev.timestamp)
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(ev.appName).font(.caption.weight(.medium))
                        Text(ev.action).font(.caption)
                        Spacer()
                        if let ms = ev.elapsedMs { Text("\(ms) ms").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("MirrorUse \(MirrorUseVersion.current)").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Experience Packs") { actions.openPacks() }
            Button("Quit") { actions.quit() }
        }
        .controlSize(.small)
    }
}

@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: MirrorUseModel
    private let actions: MirrorUseActions

    init(model: MirrorUseModel, actions: MirrorUseActions) {
        self.model = model
        self.actions = actions
    }

    func show(activate: Bool = true) {
        model.refreshPermissions()
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 620),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            w.delegate = self
            w.title = "MirrorUse"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: MainView(model: model, actions: actions))
            w.center()
            window = w
        }
        guard let window else { return }
        if Presence.current == .menuBarOnly { NSApp.setActivationPolicy(.regular) }
        if activate {
            NSApp.unhide(nil)
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            window.makeKeyAndOrderFront(nil)
        }
        window.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        guard Presence.current == .menuBarOnly else { return }
        NSApp.setActivationPolicy(.accessory)
        NSApp.applicationIconImage = nil
    }

    var isVisible: Bool { window?.isVisible == true }
}

// MARK: - Dock icon with state

enum DockIconState: Equatable {
    case idle
    case active
    case paused
}

enum DockIconRenderer {
    private static var base: NSImage? = {
        if let path = Bundle.main.path(forResource: "AppIcon", ofType: "icns") { return NSImage(contentsOfFile: path) }
        return NSApp.applicationIconImage
    }()

    /// Idle: the plain icon. Working: a violet glow ring and a live dot. Paused: an amber pause badge.
    static func image(for state: DockIconState) -> NSImage? {
        guard state != .idle, let base else { return nil }
        let size = NSSize(width: 512, height: 512)
        let img = NSImage(size: size)
        img.lockFocus()
        defer { img.unlockFocus() }
        let rect = NSRect(origin: .zero, size: size)
        base.draw(in: rect) // same size as the idle icon; the ring sits in the icon's outer margin

        let color = state == .paused
            ? NSColor(srgbRed: 1.0, green: 0.62, blue: 0.18, alpha: 1)
            : NSColor(srgbRed: 0.58, green: 0.42, blue: 1.0, alpha: 1)

        if state == .active {
            // macOS icon tiles span 100...924 of 1024 (50...462 here); hug the tile edge.
            let ring = NSBezierPath(roundedRect: rect.insetBy(dx: 44, dy: 44), xRadius: 100, yRadius: 100)
            ring.lineWidth = 12
            let glow = NSShadow()
            glow.shadowColor = color
            glow.shadowBlurRadius = 28
            glow.set()
            color.withAlphaComponent(0.95).setStroke()
            ring.stroke()
        }

        // Badge in the bottom-right corner.
        NSShadow().set()
        let badge = NSRect(x: size.width - 190, y: 18, width: 160, height: 160)
        NSColor(white: 0.08, alpha: 0.9).setFill()
        NSBezierPath(ovalIn: badge.insetBy(dx: -8, dy: -8)).fill()
        color.setFill()
        NSBezierPath(ovalIn: badge).fill()
        if state == .paused {
            NSColor.white.setFill()
            let barW: CGFloat = 26, barH: CGFloat = 76
            let y = badge.midY - barH / 2
            NSBezierPath(roundedRect: NSRect(x: badge.midX - 30, y: y, width: barW, height: barH), xRadius: 6, yRadius: 6).fill()
            NSBezierPath(roundedRect: NSRect(x: badge.midX + 4, y: y, width: barW, height: barH), xRadius: 6, yRadius: 6).fill()
        } else {
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: badge.midX - 26, y: badge.midY - 26, width: 52, height: 52)).fill()
        }
        return img
    }
}
