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
    public static func locateWindow(for target: AppTargetConfig = .iphoneMirroringDefault) throws -> MirrorWindowInfo {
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

        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            throw MirrorUseError.windowNotFound
        }

        struct Candidate {
            let windowID: UInt32
            let title: String
            let frame: CGRect
            let isOnScreen: Bool
            let area: CGFloat
        }

        var candidates: [Candidate] = []
        for entry in rawList {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }

            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            guard rect.width >= 150, rect.height >= 200 else { continue }

            let winID = (entry[kCGWindowNumber as String] as? UInt32)
                ?? UInt32((entry[kCGWindowNumber as String] as? Int) ?? 0)
            let title = (entry[kCGWindowName as String] as? String) ?? target.name
            let onScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false

            candidates.append(Candidate(
                windowID: winID,
                title: title,
                frame: rect,
                isOnScreen: onScreen,
                area: rect.width * rect.height
            ))
        }

        guard let best = candidates.sorted(by: { lhs, rhs in
            if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
            return lhs.area > rhs.area
        }).first else {
            throw MirrorUseError.windowNotFound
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
