import CoreGraphics
import Foundation

public enum SnapshotZone: String, Codable, Sendable {
    case topBar = "top_bar"
    case content = "content"
    case bottomBar = "bottom_bar"
}

public struct SnapshotNode: Codable, Equatable, Sendable {
    public let ref: String
    public let index: Int
    public let text: String
    public let zone: SnapshotZone
    public let confidence: Double
    public let box: RectDTO
    public let center: PointDTO

    public init(
        ref: String,
        index: Int,
        text: String,
        zone: SnapshotZone,
        confidence: Double,
        box: RectDTO,
        center: PointDTO
    ) {
        self.ref = ref
        self.index = index
        self.text = text
        self.zone = zone
        self.confidence = confidence
        self.box = box
        self.center = center
    }
}

public struct SnapshotOptions: Codable, Sendable {
    public var fast: Bool
    public var withScreenshot: Bool
    public var annotate: Bool
    public var grid: Bool
    public var scale: Double
    public var format: String
    public var quality: Double
    public var outPath: String?
    public var includeBase64: Bool

    public init(
        fast: Bool = false,
        withScreenshot: Bool = false,
        annotate: Bool = true,
        grid: Bool = false,
        scale: Double = 1.0,
        format: String = "jpeg",
        quality: Double = 0.78,
        outPath: String? = nil,
        includeBase64: Bool = true
    ) {
        self.fast = fast
        self.withScreenshot = withScreenshot
        self.annotate = annotate
        self.grid = grid
        self.scale = scale
        self.format = format
        self.quality = quality
        self.outPath = outPath
        self.includeBase64 = includeBase64
    }
}

public struct SnapshotResult: Codable, Sendable {
    public let snapshotId: Int
    public let capturedAt: String
    public let windowWidth: Double
    public let windowHeight: Double
    public let safeMaxY: Double
    public let screenState: MirrorScreenState
    public let stateHint: String?
    public let nodeCount: Int
    public let text: String
    public let nodes: [SnapshotNode]
    public let screenshot: ScreenshotResult?
    public let elapsedMs: Int

    public init(
        snapshotId: Int,
        capturedAt: String,
        windowWidth: Double,
        windowHeight: Double,
        safeMaxY: Double,
        screenState: MirrorScreenState,
        stateHint: String?,
        text: String,
        nodes: [SnapshotNode],
        screenshot: ScreenshotResult?,
        elapsedMs: Int
    ) {
        self.snapshotId = snapshotId
        self.capturedAt = capturedAt
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.safeMaxY = safeMaxY
        self.screenState = screenState
        self.stateHint = stateHint
        self.nodeCount = nodes.count
        self.text = text
        self.nodes = nodes
        self.screenshot = screenshot
        self.elapsedMs = elapsedMs
    }
}

/// Holds the active snapshot's `@1..@N` ref table and builds compact ego-lite-style semantic snapshots.
/// Persists the latest ref table to a user-only cache file (`0600`) so even stateless `--direct` CLI calls
/// can resolve `@ref` handles seamlessly across invocations.
public struct SnapshotStore: Sendable {
    private struct PersistedSnapshot: Codable {
        let snapshotId: Int
        let windowWidth: Double
        let windowHeight: Double
        let nodes: [SnapshotNode]
    }

    public static var cacheFilePath: String {
        "/tmp/iphone-mirror-use-\(getuid())-snapshot.json"
    }

    private(set) public var currentSnapshotId: Int = 0
    private(set) public var nodes: [SnapshotNode] = []
    private(set) public var windowWidth: Double = 0
    private(set) public var windowHeight: Double = 0

    public init(loadPersisted: Bool = false) {
        if loadPersisted,
           let data = try? Data(contentsOf: URL(fileURLWithPath: Self.cacheFilePath)),
           let saved = try? JSONDecoder().decode(PersistedSnapshot.self, from: data) {
            self.currentSnapshotId = saved.snapshotId
            self.windowWidth = saved.windowWidth
            self.windowHeight = saved.windowHeight
            self.nodes = saved.nodes
        }
    }

    private func persist() {
        let payload = PersistedSnapshot(
            snapshotId: currentSnapshotId,
            windowWidth: windowWidth,
            windowHeight: windowHeight,
            nodes: nodes
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let url = URL(fileURLWithPath: Self.cacheFilePath)
        try? data.write(to: url, options: .atomic)
        chmod(Self.cacheFilePath, 0o600)
    }

    public mutating func build(
        from ocr: OCRResult,
        window: MirrorWindowInfo,
        screenshot: ScreenshotResult? = nil,
        elapsedMs: Int,
        persistToDisk: Bool = true
    ) -> SnapshotResult {
        currentSnapshotId += 1
        windowWidth = window.frame.width
        windowHeight = window.frame.height
        let safeMaxY = max(0, window.frame.height - 34.0)
        let topCutoff = window.frame.height * 0.155
        let bottomCutoff = window.frame.height * 0.875

        var built: [SnapshotNode] = []
        built.reserveCapacity(ocr.items.count)
        for (idx, item) in ocr.items.enumerated() {
            let num = idx + 1
            let zone: SnapshotZone
            if item.center.y < topCutoff {
                zone = .topBar
            } else if item.center.y > bottomCutoff {
                zone = .bottomBar
            } else {
                zone = .content
            }
            built.append(SnapshotNode(
                ref: "@\(num)",
                index: num,
                text: item.text,
                zone: zone,
                confidence: item.confidence,
                box: item.box,
                center: item.center
            ))
        }
        self.nodes = built
        if persistToDisk {
            persist()
        }

        let formatted = Self.formatSnapshot(
            snapshotId: currentSnapshotId,
            windowWidth: window.frame.width,
            windowHeight: window.frame.height,
            safeMaxY: safeMaxY,
            screenState: ocr.screenState,
            stateHint: ocr.stateHint,
            nodes: built
        )

        let iso = ISO8601DateFormatter().string(from: Date())
        return SnapshotResult(
            snapshotId: currentSnapshotId,
            capturedAt: iso,
            windowWidth: window.frame.width,
            windowHeight: window.frame.height,
            safeMaxY: safeMaxY,
            screenState: ocr.screenState,
            stateHint: ocr.stateHint,
            text: formatted,
            nodes: built,
            screenshot: screenshot,
            elapsedMs: elapsedMs
        )
    }

    /// Resolves `@12`, `ref=12`, `text="Exact"`, or `text=substring` against the latest snapshot.
    public func resolve(target: String, occurrence: Int = 0) throws -> SnapshotNode {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MirrorUseError.invalidArgument("Target selector cannot be empty.")
        }

        if trimmed.hasPrefix("@") || trimmed.lowercased().hasPrefix("ref=") {
            let numStr = trimmed.hasPrefix("@")
                ? String(trimmed.dropFirst())
                : String(trimmed.dropFirst(4))
            guard let idx = Int(numStr), idx >= 1 else {
                throw MirrorUseError.invalidArgument("Invalid snapshot ref '\(trimmed)'. Expected format like '@3'.")
            }
            guard !nodes.isEmpty else {
                throw MirrorUseError.invalidArgument("No active snapshot in memory. Run 'snapshot' first before referencing \(trimmed).")
            }
            guard let node = nodes.first(where: { $0.index == idx }) else {
                throw MirrorUseError.textNotFound("Snapshot ref \(trimmed) not found (latest snapshot #\(currentSnapshotId) has \(nodes.count) nodes). Run 'snapshot' again.")
            }
            return node
        }

        // Semantic text selector: text="exact" or text=substring (or bare text)
        var query = trimmed
        var exact = false
        if query.lowercased().hasPrefix("text=") {
            query = String(query.dropFirst(5))
        }
        if query.count >= 2 && ((query.hasPrefix("\"") && query.hasSuffix("\"")) || (query.hasPrefix("'") && query.hasSuffix("'"))) {
            exact = true
            query = String(query.dropFirst().dropLast())
        }

        let matches = nodes.filter { node in
            if exact {
                return node.text.caseInsensitiveCompare(query) == .orderedSame
            }
            return node.text.localizedCaseInsensitiveContains(query)
        }
        guard !matches.isEmpty else {
            throw MirrorUseError.textNotFound(query)
        }
        let clamped = max(0, min(occurrence, matches.count - 1))
        return matches[clamped]
    }

    public static func formatSnapshot(
        snapshotId: Int,
        windowWidth: Double,
        windowHeight: Double,
        safeMaxY: Double,
        screenState: MirrorScreenState,
        stateHint: String?,
        nodes: [SnapshotNode]
    ) -> String {
        var lines: [String] = []
        lines.append("[snapshot #\(snapshotId) | \(Int(round(windowWidth)))x\(Int(round(windowHeight))) | state=\(screenState.rawValue) | safe_y<=\(Int(round(safeMaxY))) | nodes=\(nodes.count)]")
        if let hint = stateHint, !hint.isEmpty {
            lines.append("! \(hint)")
        }

        let zones: [(SnapshotZone, String)] = [
            (.topBar, "top_bar"),
            (.content, "content"),
            (.bottomBar, "bottom_bar"),
        ]
        for (zone, label) in zones {
            let group = nodes.filter { $0.zone == zone }
            guard !group.isEmpty else { continue }
            lines.append("--- \(label) ---")
            for n in group {
                let cx = Int(round(n.center.x))
                let cy = Int(round(n.center.y))
                let bw = Int(round(n.box.width))
                let bh = Int(round(n.box.height))
                let safeText = n.text.replacingOccurrences(of: "\n", with: " ")
                let padRef = n.ref.padding(toLength: 4, withPad: " ", startingAt: 0)
                lines.append("\(padRef) \"\(safeText)\" @(\(cx),\(cy)) [\(bw)x\(bh)]")
            }
        }
        if nodes.isEmpty {
            lines.append("(no text detected — use screenshot with grid=true for icon-only screens)")
        }
        return lines.joined(separator: "\n")
    }
}
