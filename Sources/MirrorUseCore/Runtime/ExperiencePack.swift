import Foundation

public struct PackDangerZone: Codable, Equatable, Sendable {
    public var label: String
    public var reason: String
    public var box: RectDTO?

    public init(label: String, reason: String, box: RectDTO? = nil) {
        self.label = label
        self.reason = reason
        self.box = box
    }
}

public struct PackRecipe: Codable, Sendable {
    public var id: String
    public var description: String
    public var params: [String]
    public var steps: [BatchStep]
    public var observe: ObserveMode

    public init(
        id: String,
        description: String,
        params: [String] = [],
        steps: [BatchStep],
        observe: ObserveMode = .snapshot
    ) {
        self.id = id
        self.description = description
        self.params = params
        self.steps = steps
        self.observe = observe
    }
}

/// Extensible plugin-like Experience Pack capturing app-specific navigation recipes,
/// learned UI pitfalls, and danger zones. Can be authored by humans, shared via community packs,
/// or appended automatically by AI agents while operating iPhone Mirroring.
public struct ExperiencePack: Codable, Sendable {
    public var id: String
    public var name: String
    public var version: String
    public var description: String
    public var appHints: [String]
    public var tips: [String]
    public var dangerZones: [PackDangerZone]
    public var recipes: [PackRecipe]
    public var updatedAt: String

    public init(
        id: String,
        name: String,
        version: String = "1.0.0",
        description: String = "",
        appHints: [String] = [],
        tips: [String] = [],
        dangerZones: [PackDangerZone] = [],
        recipes: [PackRecipe] = [],
        updatedAt: String = ISO8601DateFormatter().string(from: Date())
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.appHints = appHints
        self.tips = tips
        self.dangerZones = dangerZones
        self.recipes = recipes
        self.updatedAt = updatedAt
    }
}

public struct PackSummary: Codable, Sendable {
    public let id: String
    public let name: String
    public let version: String
    public let description: String
    public let source: String
    public let path: String
    public let appHints: [String]
    public let tipCount: Int
    public let recipeIds: [String]
    public let matchedHints: [String]
}

public struct PackListRequest: Codable, Sendable {
    public var app: String?
    public var matchCurrentScreen: Bool
    public init(app: String? = nil, matchCurrentScreen: Bool = false) {
        self.app = app
        self.matchCurrentScreen = matchCurrentScreen
    }
}

public struct PackGetRequest: Codable, Sendable {
    public var id: String
    public init(id: String) { self.id = id }
}

public struct PackSaveRequest: Codable, Sendable {
    public var id: String
    public var name: String?
    public var description: String?
    public var version: String?
    public var addAppHints: [String]?
    public var addTips: [String]?
    public var addDangerZones: [PackDangerZone]?
    public var upsertRecipes: [PackRecipe]?
    public var replacePack: ExperiencePack?

    public init(
        id: String,
        name: String? = nil,
        description: String? = nil,
        version: String? = nil,
        addAppHints: [String]? = nil,
        addTips: [String]? = nil,
        addDangerZones: [PackDangerZone]? = nil,
        upsertRecipes: [PackRecipe]? = nil,
        replacePack: ExperiencePack? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.version = version
        self.addAppHints = addAppHints
        self.addTips = addTips
        self.addDangerZones = addDangerZones
        self.upsertRecipes = upsertRecipes
        self.replacePack = replacePack
    }
}

public struct PackRunRequest: Codable, Sendable {
    public var app: String?
    public var packId: String
    public var recipeId: String
    public var params: [String: String]
    public var settleAfter: Bool
    public var observe: ObserveMode?

    public init(
        app: String? = nil,
        packId: String,
        recipeId: String,
        params: [String: String] = [:],
        settleAfter: Bool = true,
        observe: ObserveMode? = nil
    ) {
        self.app = app
        self.packId = packId
        self.recipeId = recipeId
        self.params = params
        self.settleAfter = settleAfter
        self.observe = observe
    }
}

public enum ExperiencePackStore {
    public static var userPacksDir: URL {
        if let env = ProcessInfo.processInfo.environment["MIRROR_USE_PACKS_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return URL(fileURLWithPath: ("~/.config/iphone-mirror-use/packs" as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Optional extra read-only search paths (e.g. bundled/community packs directory via `MIRROR_USE_EXTRA_PACKS_DIRS`
    /// or `./packs` relative to the executable/working directory).
    public static func searchDirectories() -> [(source: String, url: URL)] {
        var dirs: [(String, URL)] = [("user", userPacksDir)]
        if let extra = ProcessInfo.processInfo.environment["MIRROR_USE_EXTRA_PACKS_DIRS"], !extra.isEmpty {
            for part in extra.split(separator: ":") {
                let expanded = (String(part) as NSString).expandingTildeInPath
                dirs.append(("extra", URL(fileURLWithPath: expanded, isDirectory: true)))
            }
        }
        let cwdPacks = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("packs", isDirectory: true)
        if FileManager.default.fileExists(atPath: cwdPacks.path) {
            dirs.append(("workspace", cwdPacks))
        }
        return dirs
    }

    public static func sanitizeID(_ raw: String) throws -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
        guard !cleaned.isEmpty,
              cleaned.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw MirrorUseError.invalidArgument("Pack ID must use only [a-z0-9-_], got '\(raw)'.")
        }
        return cleaned
    }

    public static func listPacks(screenText: String? = nil) -> [PackSummary] {
        var seen: Set<String> = []
        var summaries: [PackSummary] = []
        let decoder = JSONDecoder()

        for (source, dir) in searchDirectories() {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard url.pathExtension.lowercased() == "json",
                      let data = try? Data(contentsOf: url),
                      let pack = try? decoder.decode(ExperiencePack.self, from: data) else {
                    continue
                }
                if seen.contains(pack.id) { continue }
                seen.insert(pack.id)

                let matched: [String]
                if let screen = screenText, !screen.isEmpty {
                    matched = pack.appHints.filter { screen.localizedCaseInsensitiveContains($0) }
                } else {
                    matched = []
                }

                summaries.append(PackSummary(
                    id: pack.id,
                    name: pack.name,
                    version: pack.version,
                    description: pack.description,
                    source: source,
                    path: url.path,
                    appHints: pack.appHints,
                    tipCount: pack.tips.count,
                    recipeIds: pack.recipes.map(\.id),
                    matchedHints: matched
                ))
            }
        }

        // Put packs matching the current screen first.
        return summaries.sorted { lhs, rhs in
            if lhs.matchedHints.count != rhs.matchedHints.count {
                return lhs.matchedHints.count > rhs.matchedHints.count
            }
            return lhs.id < rhs.id
        }
    }

    public static func loadPack(id: String) throws -> (pack: ExperiencePack, path: String) {
        let safeID = try sanitizeID(id)
        let decoder = JSONDecoder()

        for (_, dir) in searchDirectories() {
            let directURL = dir.appendingPathComponent("\(safeID).json")
            if let data = try? Data(contentsOf: directURL),
               let pack = try? decoder.decode(ExperiencePack.self, from: data) {
                return (pack, directURL.path)
            }
            // Also scan directory in case filename != pack.id
            if let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for url in entries where url.pathExtension.lowercased() == "json" {
                    if let data = try? Data(contentsOf: url),
                       let pack = try? decoder.decode(ExperiencePack.self, from: data),
                       pack.id.lowercased() == safeID {
                        return (pack, url.path)
                    }
                }
            }
        }
        throw MirrorUseError.invalidArgument("Experience pack '\(safeID)' not found.")
    }

    public static func save(_ request: PackSaveRequest) throws -> (pack: ExperiencePack, path: String) {
        let safeID = try sanitizeID(request.id)
        try FileManager.default.createDirectory(at: userPacksDir, withIntermediateDirectories: true)
        let targetURL = userPacksDir.appendingPathComponent("\(safeID).json")

        var pack: ExperiencePack
        if let replacement = request.replacePack {
            pack = replacement
            pack.id = safeID
        } else if let existing = try? loadPack(id: safeID).pack {
            pack = existing
        } else {
            pack = ExperiencePack(
                id: safeID,
                name: request.name ?? safeID,
                version: request.version ?? "1.0.0",
                description: request.description ?? ""
            )
        }

        if let name = request.name { pack.name = name }
        if let desc = request.description { pack.description = desc }
        if let ver = request.version { pack.version = ver }

        if let hints = request.addAppHints {
            for h in hints where !h.isEmpty && !pack.appHints.contains(h) {
                pack.appHints.append(h)
            }
        }
        if let tips = request.addTips {
            for t in tips where !t.isEmpty && !pack.tips.contains(t) {
                pack.tips.append(t)
            }
        }
        if let zones = request.addDangerZones {
            for z in zones where !pack.dangerZones.contains(z) {
                pack.dangerZones.append(z)
            }
        }
        if let recipes = request.upsertRecipes {
            for r in recipes {
                if let idx = pack.recipes.firstIndex(where: { $0.id == r.id }) {
                    pack.recipes[idx] = r
                } else {
                    pack.recipes.append(r)
                }
            }
        }

        pack.updatedAt = ISO8601DateFormatter().string(from: Date())

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(pack)
        try data.write(to: targetURL, options: .atomic)
        return (pack, targetURL.path)
    }

    /// Expands `{{param}}` placeholders inside a recipe's steps before execution.
    public static func expandSteps(_ steps: [BatchStep], params: [String: String]) throws -> [BatchStep] {
        func sub(_ s: String?) -> String? {
            guard var out = s else { return nil }
            for (k, v) in params {
                out = out.replacingOccurrences(of: "{{\(k)}}", with: v)
            }
            return out
        }

        return try steps.map { step in
            var copy = step
            copy.target = sub(step.target)
            copy.text = sub(step.text)
            copy.key = sub(step.key)
            copy.direction = sub(step.direction)
            copy.query = sub(step.query)

            // Verify no unresolved `{{...}}` placeholders remain
            for field in [copy.target, copy.text, copy.key, copy.direction, copy.query].compactMap({ $0 }) {
                if field.contains("{{") && field.contains("}}") {
                    throw MirrorUseError.invalidArgument("Unresolved recipe template parameter in '\(field)'. Provide missing value in params.")
                }
            }
            return copy
        }
    }
}
