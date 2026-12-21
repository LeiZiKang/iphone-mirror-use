import AppKit
import CoreGraphics
import Foundation

public enum AppTargetKind: String, Codable, Sendable {
    case iphoneMirroring = "iphone_mirroring"
    case iosOnMac = "ios_on_mac"
    case macosApp = "macos_app"
}

public enum AppScrollMode: String, Codable, Sendable {
    /// Tries pure background postToPid scroll for Mac / iOS-on-Mac apps, or micro-burst for iPhone Mirroring.
    case auto
    /// Strictly background postToPid scroll (never activates or moves cursor).
    case background
    /// Activity-aware ~180ms HID wheel burst with atomic cursor & focus restoration.
    case microBurst = "micro_burst"
}

public struct AppTargetConfig: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var aliases: [String]
    public var bundleId: String?
    public var processNames: [String]
    public var windowOwnerNames: [String]
    public var kind: AppTargetKind
    public var homeIndicatorInset: Double
    public var scrollMode: AppScrollMode
    public var defaultPackId: String?

    public init(
        id: String,
        name: String,
        aliases: [String] = [],
        bundleId: String? = nil,
        processNames: [String] = [],
        windowOwnerNames: [String] = [],
        kind: AppTargetKind = .iosOnMac,
        homeIndicatorInset: Double = 0,
        scrollMode: AppScrollMode = .auto,
        defaultPackId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.bundleId = bundleId
        self.processNames = processNames
        self.windowOwnerNames = windowOwnerNames
        self.kind = kind
        self.homeIndicatorInset = homeIndicatorInset
        self.scrollMode = scrollMode
        self.defaultPackId = defaultPackId
    }

    public static let iphoneMirroringDefault = AppTargetConfig(
        id: "iphone-mirroring",
        name: "iPhone Mirroring",
        aliases: ["mirror", "iphone", "screen-continuity", "com.apple.ScreenContinuity"],
        bundleId: MirrorUseVersion.bundleIdentifier,
        processNames: ["iPhone Mirroring"],
        windowOwnerNames: ["iPhone Mirroring"],
        kind: .iphoneMirroring,
        homeIndicatorInset: 34.0,
        scrollMode: .microBurst,
        defaultPackId: "ios-system"
    )
}

public struct AppRegistryFile: Codable, Sendable {
    public var defaultApp: String
    public var apps: [AppTargetConfig]

    public init(defaultApp: String = "iphone-mirroring", apps: [AppTargetConfig] = [.iphoneMirroringDefault]) {
        self.defaultApp = defaultApp
        self.apps = apps
    }
}

public struct AppStatusEntry: Codable, Sendable {
    public let id: String
    public let name: String
    public let bundleId: String?
    public let kind: AppTargetKind
    public let scrollMode: AppScrollMode
    public let running: Bool
    public let windowFound: Bool
    public let window: MirrorWindowInfo?
    public let defaultPackId: String?
}

public struct DiscoveredAppEntry: Codable, Sendable {
    public let name: String
    public let bundleId: String
    public let pid: Int32
    public let windowTitle: String
    public let windowID: UInt32
    public let frame: RectDTO
    public let isIOSWrapper: Bool
    public let registeredAs: String?
}

public struct AppAddRequest: Codable, Sendable {
    public var id: String
    public var name: String
    public var aliases: [String]?
    public var bundleId: String?
    public var processNames: [String]?
    public var windowOwnerNames: [String]?
    public var kind: AppTargetKind?
    public var homeIndicatorInset: Double?
    public var scrollMode: AppScrollMode?
    public var defaultPackId: String?

    public init(
        id: String,
        name: String,
        aliases: [String]? = nil,
        bundleId: String? = nil,
        processNames: [String]? = nil,
        windowOwnerNames: [String]? = nil,
        kind: AppTargetKind? = nil,
        homeIndicatorInset: Double? = nil,
        scrollMode: AppScrollMode? = nil,
        defaultPackId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.bundleId = bundleId
        self.processNames = processNames
        self.windowOwnerNames = windowOwnerNames
        self.kind = kind
        self.homeIndicatorInset = homeIndicatorInset
        self.scrollMode = scrollMode
        self.defaultPackId = defaultPackId
    }
}

public struct AppRemoveRequest: Codable, Sendable {
    public var id: String
    public init(id: String) { self.id = id }
}

/// Manages user-configurable target applications in `~/.config/iphone-mirror-use/apps.json`.
/// Acts as both an extensibility registry and a safety allowlist so agents only touch explicitly configured apps.
public enum AppRegistry {
    public static var configURL: URL {
        if let env = ProcessInfo.processInfo.environment["MIRROR_USE_APPS_FILE"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return URL(fileURLWithPath: ("~/.config/iphone-mirror-use/apps.json" as NSString).expandingTildeInPath)
    }

    public static func load() -> AppRegistryFile {
        guard let data = try? Data(contentsOf: configURL),
              var file = try? JSONDecoder().decode(AppRegistryFile.self, from: data) else {
            return AppRegistryFile(defaultApp: "iphone-mirroring", apps: [.iphoneMirroringDefault])
        }
        // Always ensure built-in iphone-mirroring entry exists.
        if !file.apps.contains(where: { $0.id == "iphone-mirroring" || $0.bundleId == MirrorUseVersion.bundleIdentifier }) {
            file.apps.insert(.iphoneMirroringDefault, at: 0)
        }
        return file
    }

    public static func save(_ file: AppRegistryFile) throws {
        try FileManager.default.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(file)
        try data.write(to: configURL, options: .atomic)
    }

    /// Resolves an app identifier (`id`, alias, display name, or bundle ID) against `apps.json`.
    /// Passing `nil` or empty string resolves to `defaultApp` (`iphone-mirroring`).
    public static func resolve(_ query: String?) throws -> AppTargetConfig {
        let reg = load()
        let raw = (query?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? reg.defaultApp
        let lower = raw.lowercased()

        if let exact = reg.apps.first(where: { $0.id.lowercased() == lower }) {
            return exact
        }
        if let byBundle = reg.apps.first(where: { ($0.bundleId ?? "").lowercased() == lower }) {
            return byBundle
        }
        if let byAlias = reg.apps.first(where: { app in
            app.name.lowercased() == lower
                || app.aliases.contains(where: { $0.lowercased() == lower })
                || app.processNames.contains(where: { $0.lowercased() == lower })
                || app.windowOwnerNames.contains(where: { $0.lowercased() == lower })
        }) {
            return byAlias
        }

        let known = reg.apps.map(\.id).joined(separator: ", ")
        throw MirrorUseError.invalidArgument(
            "App '\(raw)' is not registered in \(configURL.path). Registered apps: [\(known)]. Add it via 'mirror-use app add' or edit apps.json."
        )
    }

    public static func upsert(_ req: AppAddRequest) throws -> AppTargetConfig {
        let safeID = try ExperiencePackStore.sanitizeID(req.id)
        var reg = load()
        let kind = req.kind ?? (req.bundleId == MirrorUseVersion.bundleIdentifier ? .iphoneMirroring : .iosOnMac)
        let entry = AppTargetConfig(
            id: safeID,
            name: req.name,
            aliases: req.aliases ?? [],
            bundleId: req.bundleId,
            processNames: req.processNames ?? [req.name],
            windowOwnerNames: req.windowOwnerNames ?? [req.name],
            kind: kind,
            homeIndicatorInset: req.homeIndicatorInset ?? (kind == .iphoneMirroring ? 34.0 : 0.0),
            scrollMode: req.scrollMode ?? (kind == .iphoneMirroring ? .microBurst : .auto),
            defaultPackId: req.defaultPackId
        )
        if let idx = reg.apps.firstIndex(where: { $0.id == safeID }) {
            reg.apps[idx] = entry
        } else {
            reg.apps.append(entry)
        }
        try save(reg)
        return entry
    }

    public static func remove(id: String) throws -> Bool {
        let safeID = try ExperiencePackStore.sanitizeID(id)
        guard safeID != "iphone-mirroring" else {
            throw MirrorUseError.invalidArgument("Built-in 'iphone-mirroring' entry cannot be removed.")
        }
        var reg = load()
        let before = reg.apps.count
        reg.apps.removeAll { $0.id == safeID }
        guard reg.apps.count != before else { return false }
        try save(reg)
        return true
    }

    /// Discovers currently running desktop / iOS-on-Mac apps with normal layer-0 windows so users can register them easily.
    public static func discoverRunningApps() -> [DiscoveredAppEntry] {
        let reg = load()
        let running = NSWorkspace.shared.runningApplications
        let byPID = Dictionary(uniqueKeysWithValues: running.map { ($0.processIdentifier, $0) })

        let wins = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var bestByPID: [Int32: (winID: UInt32, title: String, frame: CGRect, onScreen: Bool)] = [:]

        for w in wins {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let bDict = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary),
                  rect.width >= 200, rect.height >= 200 else {
                continue
            }
            let winID = (w[kCGWindowNumber as String] as? UInt32)
                ?? UInt32((w[kCGWindowNumber as String] as? Int) ?? 0)
            let title = (w[kCGWindowName as String] as? String) ?? ""
            let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false

            if let prev = bestByPID[pid] {
                if (!prev.onScreen && onScreen) || (prev.onScreen == onScreen && rect.width * rect.height > prev.frame.width * prev.frame.height) {
                    bestByPID[pid] = (winID, title, rect, onScreen)
                }
            } else {
                bestByPID[pid] = (winID, title, rect, onScreen)
            }
        }

        var results: [DiscoveredAppEntry] = []
        for (pid, win) in bestByPID {
            guard let app = byPID[pid], let bid = app.bundleIdentifier, !bid.isEmpty else { continue }
            let name = app.localizedName ?? bid
            let exePath = app.executableURL?.path ?? ""
            let isWrapper = exePath.contains("/Wrapper/") || bid == MirrorUseVersion.bundleIdentifier
            let registered = reg.apps.first(where: { ($0.bundleId ?? "").lowercased() == bid.lowercased() })?.id

            results.append(DiscoveredAppEntry(
                name: name,
                bundleId: bid,
                pid: pid,
                windowTitle: win.title,
                windowID: win.winID,
                frame: RectDTO(x: Double(win.frame.origin.x), y: Double(win.frame.origin.y), width: Double(win.frame.width), height: Double(win.frame.height)),
                isIOSWrapper: isWrapper,
                registeredAs: registered
            ))
        }

        return results.sorted { lhs, rhs in
            if lhs.isIOSWrapper != rhs.isIOSWrapper { return lhs.isIOSWrapper }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}
