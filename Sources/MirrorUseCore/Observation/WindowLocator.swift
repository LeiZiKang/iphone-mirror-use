import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public enum WindowLocator {
    public static func permissions() -> PermissionStatus {
        PermissionStatus(
            accessibility: AXIsProcessTrusted(),
            postEvent: CGPreflightPostEventAccess(),
            screenRecording: CGPreflightScreenCaptureAccess()
        )
    }

    public static func frontmostAppName() -> String? {
        NSWorkspace.shared.frontmostApplication?.localizedName
    }

    public static func frontmostBundleID() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    public static func currentCursorLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    public static func runningApplication(for target: AppTargetConfig = .iphoneMirroringDefault) -> NSRunningApplication? {
        if let bid = target.bundleId, !bid.isEmpty {
            if let exact = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                return exact
            }
        }
        let all = NSWorkspace.shared.runningApplications
        for name in target.processNames {
            if let match = all.first(where: {
                ($0.localizedName?.caseInsensitiveCompare(name) == .orderedSame)
                    || ($0.executableURL?.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame)
            }) {
                return match
            }
        }
        return nil
    }

    /// Locates the main window for the specified registered app without activating or raising it.
    /// Searches all layer-0 windows (including occluded/background windows).
    /// `app` may carry a window selector: `"xcode@MyApp"` targets the Xcode window whose title
    /// contains "MyApp" (or `"xcode@33394"`, a window id). Returns the app part and the selector.
    public static func splitWindowSelector(_ app: String?) -> (app: String?, window: String?) {
        guard let app, let at = app.firstIndex(of: "@") else { return (app, nil) }
        let name = String(app[..<at]).trimmingCharacters(in: .whitespaces)
        let sel = String(app[app.index(after: at)...]).trimmingCharacters(in: .whitespaces)
        return (name.isEmpty ? nil : name, sel.isEmpty ? nil : sel)
    }

    public struct WindowSummary: Codable, Sendable {
        public let windowID: UInt32
        public let title: String
        public let frame: RectDTO
        public let isOnScreen: Bool
        public let isMain: Bool
        /// A modal dialog (alert, app-modal panel); while one is up the app ignores its other windows.
        public var isModal: Bool? = nil
    }

    /// The app's windows an agent can target (normal layer, at least 150x200), main window first.
    public static func listWindows(for target: AppTargetConfig) throws -> [WindowSummary] {
        guard let app = runningApplication(for: target) else {
            throw MirrorUseError.invalidArgument("App '\(target.name)' (\(target.id)) is not running. Launch it first.")
        }
        let main = AccessibilitySnapshot.mainWindowID(pid: app.processIdentifier)
        let modal = AccessibilitySnapshot.modalWindowFrames(pid: app.processIdentifier)
        return candidates(pid: app.processIdentifier, fallbackTitle: target.name)
            .map { c -> WindowSummary in
                var w = WindowSummary(windowID: c.windowID, title: c.title, frame: RectDTO(x: c.frame.minX, y: c.frame.minY, width: c.frame.width, height: c.frame.height), isOnScreen: c.isOnScreen, isMain: c.windowID == main)
                if modal.contains(where: { abs($0.minX - c.frame.minX) < 3 && abs($0.minY - c.frame.minY) < 3
                    && abs($0.width - c.frame.width) < 3 && abs($0.height - c.frame.height) < 3 }) { w.isModal = true }
                return w
            }
            .sorted { $0.isMain && !$1.isMain }
    }

    struct Candidate {
        let windowID: UInt32
        let title: String
        let frame: CGRect
        let isOnScreen: Bool
        let area: CGFloat
    }

    static func candidates(pid: pid_t, fallbackTitle: String) -> [Candidate] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var out: [Candidate] = []
        for entry in rawList {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid,
                  (entry[kCGWindowLayer as String] as? Int) == 0,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width >= 150, rect.height >= 200 else { continue }
            let winID = (entry[kCGWindowNumber as String] as? UInt32)
                ?? UInt32((entry[kCGWindowNumber as String] as? Int) ?? 0)
            let title = (entry[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
            let onScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            out.append(Candidate(windowID: winID, title: title, frame: rect, isOnScreen: onScreen, area: rect.width * rect.height))
        }
        return out
    }

    public static func locateWindow(for target: AppTargetConfig = .iphoneMirroringDefault, window selector: String? = nil) throws -> MirrorWindowInfo {
        guard let app = runningApplication(for: target) else {
            if target.kind == .iphoneMirroring {
                throw MirrorUseError.notRunning
            }
            throw MirrorUseError.invalidArgument(
                "App '\(target.name)' (\(target.id)) is not running. Launch it first."
            )
        }
        let pid = app.processIdentifier
        let isFrontmost = (NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)

        let all = candidates(pid: pid, fallbackTitle: target.name)
        let best: Candidate
        if let selector {
            let matches: [Candidate]
            if let id = UInt32(selector) {
                matches = all.filter { $0.windowID == id }
            } else {
                matches = all.filter { $0.title.range(of: selector, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            }
            guard let first = matches.sorted(by: { $0.isOnScreen && !$1.isOnScreen }).first else {
                let titles = all.map { "\"\($0.title)\" (\($0.windowID))" }.joined(separator: ", ")
                throw MirrorUseError.invalidArgument("No \(target.name) window matches \"\(selector)\". Windows: \(titles.isEmpty ? "none" : titles)")
            }
            if matches.count > 1, UInt32(selector) == nil {
                let titles = matches.map { "\"\($0.title)\" (\($0.windowID))" }.joined(separator: ", ")
                throw MirrorUseError.invalidArgument("\"\(selector)\" matches several \(target.name) windows: \(titles). Use a longer title or the window id.")
            }
            best = first
        } else {
            // Several windows (Xcode projects): the app's own main window is the one it acts on; it
            // also breaks ties between windows of the same size.
            let main = all.count > 1 ? AccessibilitySnapshot.mainWindowID(pid: pid) : nil
            guard let pick = all.first(where: { $0.windowID == main && $0.isOnScreen }) ?? all.sorted(by: { lhs, rhs in
                if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
                return lhs.area > rhs.area
            }).first else {
                throw MirrorUseError.windowNotFound
            }
            best = pick
        }

        let scale = backingScaleFactor(for: best.frame)
        return MirrorWindowInfo(
            appId: target.id,
            appName: target.name,
            bundleId: app.bundleIdentifier ?? target.bundleId,
            pid: pid,
            windowID: best.windowID,
            title: best.title,
            frame: RectDTO(
                x: Double(best.frame.origin.x),
                y: Double(best.frame.origin.y),
                width: Double(best.frame.size.width),
                height: Double(best.frame.size.height)
            ),
            backingScale: scale,
            isOnScreen: best.isOnScreen,
            isFrontmost: isFrontmost
        )
    }

    public static func backingScaleFactor(for cgRect: CGRect) -> Double {
        let center = CGPoint(x: cgRect.midX, y: cgRect.midY)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let appKitPoint = CGPoint(x: center.x, y: primaryHeight - center.y)
        for screen in NSScreen.screens {
            if screen.frame.contains(appKitPoint) {
                return Double(screen.backingScaleFactor)
            }
        }
        return Double(NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    /// Maps window-local logical coordinates (or normalized [0..1] coordinates) into global screen coordinates.
    public static func resolvePoint(
        x: Double,
        y: Double,
        normalized: Bool,
        window: MirrorWindowInfo
    ) throws -> (local: CGPoint, screen: CGPoint) {
        let localX: Double
        let localY: Double
        if normalized {
            guard x >= 0, x <= 1, y >= 0, y <= 1 else {
                throw MirrorUseError.invalidArgument("Normalized coordinates must be in [0, 1], got (\(x), \(y)).")
            }
            localX = x * window.frame.width
            localY = y * window.frame.height
        } else {
            guard x >= 0, x <= window.frame.width, y >= 0, y <= window.frame.height else {
                throw MirrorUseError.invalidArgument(
                    "Coordinate (\(x), \(y)) is outside \(window.appName) window (\(Int(window.frame.width))x\(Int(window.frame.height)))."
                )
            }
            localX = x
            localY = y
        }
        let local = CGPoint(x: localX, y: localY)
        let screen = CGPoint(x: window.frame.x + localX, y: window.frame.y + localY)
        return (local, screen)
    }
}
