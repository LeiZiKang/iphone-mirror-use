import Foundation

public enum MirrorUseVersion {
    public static let current = "0.3.0"
    public static let bundleIdentifier = "com.apple.ScreenContinuity"
    public static let hostBundleIdentifier = "io.github.leizikang.iphonemirroruse"

    /// `buildStamp`, read once.
    public static let build: String = buildStamp

    /// "<commit> <date>" written by scripts/build-app.sh into the installed app, or "dev build".
    public static var buildStamp: String {
        // The real executable path (the shell may have found us through ~/.local/bin by bare name).
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return "dev build" }
        let plist = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        guard let dict = NSDictionary(contentsOf: plist), let stamp = dict["CFBundleVersion"] as? String,
              !stamp.isEmpty, stamp != "__BUILD_STAMP__" else { return "dev build" }
        return stamp
    }
}

public struct RectDTO: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct PointDTO: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct PermissionStatus: Codable, Equatable, Sendable {
    public let accessibility: Bool
    public let postEvent: Bool
    public let screenRecording: Bool

    public init(accessibility: Bool, postEvent: Bool, screenRecording: Bool) {
        self.accessibility = accessibility
        self.postEvent = postEvent
        self.screenRecording = screenRecording
    }
}

public enum MirrorScreenState: String, Codable, Sendable {
    case ready
    case locked
    case inUse = "in_use"
    case paused
    case connecting
    case notRunning = "not_running"
    case windowNotFound = "window_not_found"
    case unknown
}

public enum ObserveMode: String, Codable, Sendable {
    case none
    case snapshot
    case screenshot
    case both
}

public struct MirrorWindowInfo: Codable, Equatable, Sendable {
    public let appId: String
    public let appName: String
    public let bundleId: String?
    public let pid: Int32
    public let windowID: UInt32
    public let title: String
    public let frame: RectDTO
    public let backingScale: Double
    public let isOnScreen: Bool
    public let isFrontmost: Bool

    public init(
        appId: String = "iphone-mirroring",
        appName: String = "iPhone Mirroring",
        bundleId: String? = MirrorUseVersion.bundleIdentifier,
        pid: Int32,
        windowID: UInt32,
        title: String,
        frame: RectDTO,
        backingScale: Double,
        isOnScreen: Bool,
        isFrontmost: Bool
    ) {
        self.appId = appId
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowID = windowID
        self.title = title
        self.frame = frame
        self.backingScale = backingScale
        self.isOnScreen = isOnScreen
        self.isFrontmost = isFrontmost
    }
}

public struct StatusRequest: Codable, Sendable {
    public var app: String?
    public init(app: String? = nil) { self.app = app }
}

public struct StatusResponse: Codable, Sendable {
    public let version: String
    /// Which build answered ("<commit> <date>" from scripts/build-app.sh), so agents can confirm it is current.
    public var build: String? = MirrorUseVersion.buildStamp
    public let mode: String
    public let appId: String
    public let appName: String
    public let running: Bool
    public let screenState: MirrorScreenState
    public let stateHint: String?
    public let window: MirrorWindowInfo?
    public let permissions: PermissionStatus
    public let homeIndicatorSafeMaxY: Double?
    public let activeSnapshotId: Int
    /// Mac apps: every window an agent can target (pass `"app@<title or id>"`), main window first.
    public var windows: [WindowLocator.WindowSummary]?

    public init(
        version: String = MirrorUseVersion.current,
        mode: String,
        appId: String = "iphone-mirroring",
        appName: String = "iPhone Mirroring",
        running: Bool,
        screenState: MirrorScreenState,
        stateHint: String? = nil,
        window: MirrorWindowInfo?,
        permissions: PermissionStatus,
        homeIndicatorSafeMaxY: Double?,
        activeSnapshotId: Int = 0,
        windows: [WindowLocator.WindowSummary]? = nil
    ) {
        self.version = version
        self.mode = mode
        self.appId = appId
        self.appName = appName
        self.running = running
        self.screenState = screenState
        self.stateHint = stateHint
        self.window = window
        self.permissions = permissions
        self.homeIndicatorSafeMaxY = homeIndicatorSafeMaxY
        self.activeSnapshotId = activeSnapshotId
        self.windows = windows
    }
}

public struct ScreenshotOptions: Codable, Sendable {
    public var app: String?
    public var scale: Double
    public var format: String
    public var quality: Double
    public var crop: [Double]?
    public var grid: Bool
    public var gridStep: Int
    public var annotate: Bool
    public var outPath: String?
    public var includeBase64: Bool
    public var detectState: Bool

    public init(
        app: String? = nil,
        scale: Double = 1.0,
        format: String = "jpeg",
        quality: Double = 0.78,
        crop: [Double]? = nil,
        grid: Bool = false,
        gridStep: Int = 50,
        annotate: Bool = false,
        outPath: String? = nil,
        includeBase64: Bool = true,
        detectState: Bool = false
    ) {
        self.app = app
        self.scale = scale
        self.format = format
        self.quality = quality
        self.crop = crop
        self.grid = grid
        self.gridStep = gridStep
        self.annotate = annotate
        self.outPath = outPath
        self.includeBase64 = includeBase64
        self.detectState = detectState
    }
}

public struct ScreenshotResult: Codable, Sendable {
    public let windowWidth: Double
    public let windowHeight: Double
    public let imageWidth: Int
    public let imageHeight: Int
    public let scale: Double
    public let format: String
    public let mimeType: String
    public let crop: [Double]?
    public let outPath: String?
    public let base64: String?
    public let byteCount: Int
    public let screenState: MirrorScreenState?
    public let stateHint: String?
    public let focusStolen: Bool
    public let cursorMoved: Bool
    public let elapsedMs: Int

    public init(
        windowWidth: Double,
        windowHeight: Double,
        imageWidth: Int,
        imageHeight: Int,
        scale: Double,
        format: String,
        mimeType: String,
        crop: [Double]?,
        outPath: String?,
        base64: String?,
        byteCount: Int,
        screenState: MirrorScreenState? = nil,
        stateHint: String? = nil,
        focusStolen: Bool = false,
        cursorMoved: Bool = false,
        elapsedMs: Int = 0
    ) {
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.scale = scale
        self.format = format
        self.mimeType = mimeType
        self.crop = crop
        self.outPath = outPath
        self.base64 = base64
        self.byteCount = byteCount
        self.screenState = screenState
        self.stateHint = stateHint
        self.focusStolen = focusStolen
        self.cursorMoved = cursorMoved
        self.elapsedMs = elapsedMs
    }
}

public struct OCRItem: Codable, Equatable, Sendable {
    public let text: String
    public let confidence: Double
    public let box: RectDTO
    public let center: PointDTO
    /// Control kind from Accessibility ("button", "tab", "input", ...) when known.
    public let role: String?

    public init(text: String, confidence: Double, box: RectDTO, center: PointDTO, role: String? = nil) {
        self.text = text
        self.confidence = confidence
        self.box = box
        self.center = center
        self.role = role
    }

    public func with(role: String) -> OCRItem {
        OCRItem(text: text, confidence: confidence, box: box, center: center, role: role)
    }
}

public struct OCRResult: Codable, Sendable {
    public let windowWidth: Double
    public let windowHeight: Double
    public let screenState: MirrorScreenState
    public let stateHint: String?
    public let count: Int
    public let items: [OCRItem]

    public init(
        windowWidth: Double,
        windowHeight: Double,
        screenState: MirrorScreenState,
        stateHint: String?,
        items: [OCRItem]
    ) {
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.screenState = screenState
        self.stateHint = stateHint
        self.count = items.count
        self.items = items
    }
}

public struct ActionReceipt: Codable, Sendable {
    public let ok: Bool
    public let action: String
    public let detail: String
    public let focusStolen: Bool
    public let cursorMoved: Bool
    public let frontmostAppBefore: String?
    public let frontmostAppAfter: String?
    public let deliveryMethod: String
    public let elapsedMs: Int
    public let snapshot: SnapshotResult?
    public let screenshot: ScreenshotResult?
    public let matchedItem: OCRItem?
    /// Set when the action ran but its effect looks doubtful (e.g. typed text isn't visible afterwards).
    public let warning: String?

    public init(
        ok: Bool = true,
        action: String,
        detail: String,
        focusStolen: Bool,
        cursorMoved: Bool,
        frontmostAppBefore: String?,
        frontmostAppAfter: String?,
        deliveryMethod: String,
        elapsedMs: Int = 0,
        snapshot: SnapshotResult? = nil,
        screenshot: ScreenshotResult? = nil,
        matchedItem: OCRItem? = nil,
        warning: String? = nil
    ) {
        self.ok = ok
        self.action = action
        self.detail = detail
        self.focusStolen = focusStolen
        self.cursorMoved = cursorMoved
        self.frontmostAppBefore = frontmostAppBefore
        self.frontmostAppAfter = frontmostAppAfter
        self.deliveryMethod = deliveryMethod
        self.elapsedMs = elapsedMs
        self.snapshot = snapshot
        self.screenshot = screenshot
        self.matchedItem = matchedItem
        self.warning = warning
    }

    public func with(warning: String) -> ActionReceipt {
        ActionReceipt(
            ok: ok, action: action, detail: detail, focusStolen: focusStolen, cursorMoved: cursorMoved,
            frontmostAppBefore: frontmostAppBefore, frontmostAppAfter: frontmostAppAfter,
            deliveryMethod: deliveryMethod, elapsedMs: elapsedMs, snapshot: snapshot,
            screenshot: screenshot, matchedItem: matchedItem, warning: warning
        )
    }
}

public struct ClickRequest: Codable, Sendable {
    public var app: String?
    /// Optional semantic target: `@3`, `ref=3`, `text=Sign in`, `text="Exact"`. Takes precedence over x/y.
    public var target: String?
    public var occurrence: Int
    public var x: Double?
    public var y: Double?
    public var normalized: Bool
    public var clicks: Int
    public var button: String
    public var holdMs: Int
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?
    /// Mac apps: briefly bring the app forward for this action (commands such as Xcode's Build and Run
    /// only run while it is in front), then restore the person's app. Waits for a pause in their typing.
    public var foreground: Bool?

    public init(
        app: String? = nil,
        target: String? = nil,
        occurrence: Int = 0,
        x: Double? = nil,
        y: Double? = nil,
        normalized: Bool = false,
        clicks: Int = 1,
        button: String = "left",
        holdMs: Int = 40,
        waitAfterMs: Int = 0,
        settle: Bool = false,
        observe: ObserveMode = .none,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.target = target
        self.occurrence = occurrence
        self.x = x
        self.y = y
        self.normalized = normalized
        self.clicks = clicks
        self.button = button
        self.holdMs = holdMs
        self.waitAfterMs = waitAfterMs
        self.settle = settle
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

public struct FillRequest: Codable, Sendable {
    public var app: String?
    public var target: String?
    public var occurrence: Int
    public var x: Double?
    public var y: Double?
    public var normalized: Bool
    public var text: String
    public var clearFirst: Bool
    public var pressEnter: Bool
    public var focusDelayMs: Int
    public var charDelayMs: Int
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?
    public var inputMode: TextInputMode?

    public init(
        app: String? = nil, target: String? = nil, occurrence: Int = 0,
        x: Double? = nil, y: Double? = nil, normalized: Bool = false,
        text: String, clearFirst: Bool = false, pressEnter: Bool = false,
        focusDelayMs: Int = 220, charDelayMs: Int = 16, waitAfterMs: Int = 0,
        settle: Bool = false, observe: ObserveMode = .none,
        screenshotOptions: ScreenshotOptions? = nil, inputMode: TextInputMode? = nil
    ) {
        self.app = app; self.target = target; self.occurrence = occurrence
        self.x = x; self.y = y; self.normalized = normalized
        self.text = text; self.clearFirst = clearFirst; self.pressEnter = pressEnter
        self.focusDelayMs = focusDelayMs; self.charDelayMs = charDelayMs; self.waitAfterMs = waitAfterMs
        self.settle = settle; self.observe = observe; self.screenshotOptions = screenshotOptions
        self.inputMode = inputMode
    }
}

public struct SwipeRequest: Codable, Sendable {
    public var app: String?
    public var x1: Double
    public var y1: Double
    public var x2: Double
    public var y2: Double
    public var normalized: Bool
    public var durationMs: Int
    public var steps: Int
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?

    public init(
        app: String? = nil,
        x1: Double,
        y1: Double,
        x2: Double,
        y2: Double,
        normalized: Bool = false,
        durationMs: Int = 320,
        steps: Int = 20,
        waitAfterMs: Int = 0,
        settle: Bool = false,
        observe: ObserveMode = .none,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.normalized = normalized
        self.durationMs = durationMs
        self.steps = steps
        self.waitAfterMs = waitAfterMs
        self.settle = settle
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

public struct ScrollRequest: Codable, Sendable {
    public var app: String?
    public var x: Double?
    public var y: Double?
    public var normalized: Bool
    public var direction: String?
    public var deltaX: Int
    public var deltaY: Int
    public var steps: Int
    public var stepDelayMs: Int
    public var usePhase: Bool
    public var allowFocusFallback: Bool?
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?

    public init(
        app: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        normalized: Bool = false,
        direction: String? = nil,
        deltaX: Int = 0,
        deltaY: Int = -45,
        steps: Int = 8,
        stepDelayMs: Int = 14,
        usePhase: Bool = false,
        allowFocusFallback: Bool? = nil,
        waitAfterMs: Int = 0,
        settle: Bool = false,
        observe: ObserveMode = .none,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.x = x
        self.y = y
        self.normalized = normalized
        self.direction = direction
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.steps = steps
        self.stepDelayMs = stepDelayMs
        self.usePhase = usePhase
        self.allowFocusFallback = allowFocusFallback
        self.waitAfterMs = waitAfterMs
        self.settle = settle
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

public struct TypeRequest: Codable, Sendable {
    public var app: String?
    public var text: String
    public var pressEnter: Bool
    public var clearFirst: Bool
    public var charDelayMs: Int
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?
    /// iPhone only: length of the text already in the field (when the agent targeted it), so
    /// `clearFirst` knows how many characters to delete.
    public var clearLength: Int?
    public var inputMode: TextInputMode?

    public init(
        app: String? = nil, text: String, pressEnter: Bool = false, clearFirst: Bool = false,
        charDelayMs: Int = 16, waitAfterMs: Int = 0, settle: Bool = false,
        observe: ObserveMode = .none, screenshotOptions: ScreenshotOptions? = nil,
        clearLength: Int? = nil, inputMode: TextInputMode? = nil
    ) {
        self.clearLength = clearLength; self.inputMode = inputMode
        self.app = app; self.text = text; self.pressEnter = pressEnter
        self.clearFirst = clearFirst; self.charDelayMs = charDelayMs; self.waitAfterMs = waitAfterMs
        self.settle = settle; self.observe = observe; self.screenshotOptions = screenshotOptions
    }
}

public struct KeyRequest: Codable, Sendable {
    public var app: String?
    public var key: String
    public var repeatCount: Int
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?
    /// Mac apps: briefly bring the app forward for this action (commands such as Xcode's Build and Run
    /// only run while it is in front), then restore the person's app. Waits for a pause in their typing.
    public var foreground: Bool?

    public init(
        app: String? = nil,
        key: String,
        repeatCount: Int = 1,
        waitAfterMs: Int = 0,
        settle: Bool = false,
        observe: ObserveMode = .none,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.key = key
        self.repeatCount = repeatCount
        self.waitAfterMs = waitAfterMs
        self.settle = settle
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

/// Presses a menu item of a Mac app by path, e.g. "Product > Build", on behalf of the target window.
public struct MenuRequest: Codable, Sendable {
    public var app: String?
    public var path: String
    public var waitAfterMs: Int?
    public var settle: Bool?
    public var observe: ObserveMode?
    /// Briefly bring the app forward for the command (see `ClickRequest.foreground`).
    public var foreground: Bool?

    public init(app: String? = nil, path: String, waitAfterMs: Int? = nil, settle: Bool? = nil, observe: ObserveMode? = nil, foreground: Bool? = nil) {
        self.foreground = foreground
        self.app = app
        self.path = path
        self.waitAfterMs = waitAfterMs
        self.settle = settle
        self.observe = observe
    }
}

public struct OCRRequest: Codable, Sendable {
    public var app: String?
    public var query: String?
    public var caseSensitive: Bool
    public var fast: Bool
    public var crop: [Double]?

    public init(app: String? = nil, query: String? = nil, caseSensitive: Bool = false, fast: Bool = false, crop: [Double]? = nil) {
        self.app = app
        self.query = query
        self.caseSensitive = caseSensitive
        self.fast = fast
        self.crop = crop
    }
}

public struct ClickTextRequest: Codable, Sendable {
    public var app: String?
    public var query: String
    public var exact: Bool
    public var occurrence: Int
    public var clicks: Int
    public var holdMs: Int
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?

    public init(
        app: String? = nil,
        query: String,
        exact: Bool = false,
        occurrence: Int = 0,
        clicks: Int = 1,
        holdMs: Int = 40,
        waitAfterMs: Int = 0,
        settle: Bool = false,
        observe: ObserveMode = .none,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.query = query
        self.exact = exact
        self.occurrence = occurrence
        self.clicks = clicks
        self.holdMs = holdMs
        self.waitAfterMs = waitAfterMs
        self.settle = settle
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

public struct WaitTextRequest: Codable, Sendable {
    public var app: String?
    public var query: String
    public var disappear: Bool
    public var timeoutMs: Int
    public var pollIntervalMs: Int
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?

    public init(
        app: String? = nil,
        query: String,
        disappear: Bool = false,
        timeoutMs: Int = 10_000,
        pollIntervalMs: Int = 350,
        observe: ObserveMode = .snapshot,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.query = query
        self.disappear = disappear
        self.timeoutMs = timeoutMs
        self.pollIntervalMs = pollIntervalMs
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

public struct WaitChangeRequest: Codable, Sendable {
    public var app: String?
    public var timeoutMs: Int
    public var stableMs: Int
    public var changeThreshold: Double
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?

    public init(
        app: String? = nil,
        timeoutMs: Int = 4_000,
        stableMs: Int = 250,
        changeThreshold: Double = 0.012,
        observe: ObserveMode = .snapshot,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.timeoutMs = timeoutMs
        self.stableMs = stableMs
        self.changeThreshold = changeThreshold
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

public struct BatchStep: Codable, Sendable {
    public var op: String
    public var target: String?
    public var occurrence: Int?
    public var x: Double?
    public var y: Double?
    public var x1: Double?
    public var y1: Double?
    public var x2: Double?
    public var y2: Double?
    public var normalized: Bool?
    public var clicks: Int?
    public var holdMs: Int?
    public var durationMs: Int?
    public var steps: Int?
    public var direction: String?
    public var deltaX: Int?
    public var deltaY: Int?
    public var text: String?
    public var key: String?
    public var pressEnter: Bool?
    public var clearFirst: Bool?
    public var repeatCount: Int?
    public var query: String?
    public var disappear: Bool?
    public var timeoutMs: Int?
    public var ms: Int?
    /// `menu` steps: the menu path, e.g. "Product > Build".
    public var path: String?
    /// `click`, `key` and `menu` steps in Mac apps: briefly bring the app forward.
    public var foreground: Bool?
    public var inputMode: TextInputMode?
    public var slot: String?
}

public struct BatchRequest: Codable, Sendable {
    public var app: String?
    public var actions: [BatchStep]
    public var settleAfter: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?

    private enum CodingKeys: String, CodingKey { case app, actions, settleAfter, observe, screenshotOptions }

    /// Only `actions` is required; the rest have the same defaults as the initializer.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        actions = try c.decode([BatchStep].self, forKey: .actions)
        settleAfter = try c.decodeIfPresent(Bool.self, forKey: .settleAfter) ?? true
        observe = try c.decodeIfPresent(ObserveMode.self, forKey: .observe) ?? .snapshot
        screenshotOptions = try c.decodeIfPresent(ScreenshotOptions.self, forKey: .screenshotOptions)
    }

    public init(
        app: String? = nil,
        actions: [BatchStep],
        settleAfter: Bool = true,
        observe: ObserveMode = .snapshot,
        screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.app = app
        self.actions = actions
        self.settleAfter = settleAfter
        self.observe = observe
        self.screenshotOptions = screenshotOptions
    }
}

public struct BatchResult: Codable, Sendable {
    public let ok: Bool
    public let completed: Int
    public let total: Int
    public let focusStolen: Bool
    public let cursorMoved: Bool
    public let elapsedMs: Int
    public let receipts: [ActionReceipt]
    public let snapshot: SnapshotResult?
    public let screenshot: ScreenshotResult?

    public init(
        ok: Bool,
        completed: Int,
        total: Int,
        focusStolen: Bool,
        cursorMoved: Bool,
        elapsedMs: Int,
        receipts: [ActionReceipt],
        snapshot: SnapshotResult?,
        screenshot: ScreenshotResult?
    ) {
        self.ok = ok
        self.completed = completed
        self.total = total
        self.focusStolen = focusStolen
        self.cursorMoved = cursorMoved
        self.elapsedMs = elapsedMs
        self.receipts = receipts
        self.snapshot = snapshot
        self.screenshot = screenshot
    }
}

public enum MirrorUseError: Error, LocalizedError, Sendable {
    case notRunning
    case windowNotFound
    case permissionDenied(String)
    case captureFailed(String)
    case inputFailed(String)
    case textNotFound(String)
    case timeout(String)
    case invalidArgument(String)
    case transportError(String)
    /// The daemon could not be reached at all, so the request was never delivered. This is the only
    /// failure after which retrying or running the action elsewhere cannot do it twice.
    case daemonUnreachable(String)
    /// An error message produced by the engine (locally or in the daemon), passed through verbatim.
    case engine(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning:
            return "iPhone Mirroring (com.apple.ScreenContinuity) is not running. Open iPhone Mirroring.app first."
        case .windowNotFound:
            return "iPhone Mirroring window was not found (it may be minimized or closed)."
        case .permissionDenied(let detail):
            return "Permission denied: \(detail)"
        case .captureFailed(let detail):
            return "Screenshot capture failed: \(detail)"
        case .inputFailed(let detail):
            return "Background input failed: \(detail)"
        case .textNotFound(let q):
            return "Text not found on screen: \"\(q)\""
        case .timeout(let detail):
            return "Timed out: \(detail)"
        case .invalidArgument(let detail):
            return "Invalid argument: \(detail)"
        case .transportError(let detail):
            return "Daemon transport error: \(detail)"
        case .daemonUnreachable(let detail):
            return "Daemon unreachable: \(detail)"
        case .engine(let message):
            return message
        }
    }
}

public struct DaemonRequest: Codable, Sendable {
    public let id: String
    public let method: String
    public let paramsJSON: Data?

    public init(id: String = UUID().uuidString, method: String, paramsJSON: Data? = nil) {
        self.id = id
        self.method = method
        self.paramsJSON = paramsJSON
    }
}

public struct DaemonResponse: Codable, Sendable {
    public let id: String
    public let ok: Bool
    public let resultJSON: Data?
    public let error: String?

    public init(id: String, ok: Bool, resultJSON: Data? = nil, error: String? = nil) {
        self.id = id
        self.ok = ok
        self.resultJSON = resultJSON
        self.error = error
    }
}

/// Error text an agent can act on. A `DecodingError` names the missing or wrong field instead of
/// Foundation's "The data couldn't be read because it is missing."
public func readableError(_ error: Error) -> String {
    guard let e = error as? DecodingError else { return error.localizedDescription }
    func path(_ keys: [CodingKey]) -> String {
        let p = keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        return p.hasPrefix(".") ? String(p.dropFirst()) : (p.isEmpty ? "(top level)" : p)
    }
    let example = #" Example batch: {"actions":[{"op":"click","target":"@3"},{"op":"type","text":"hi","pressEnter":true}],"observe":"snapshot"}"#
    switch e {
    case .keyNotFound(let key, let ctx):
        return "Invalid request: missing field \"\(key.stringValue)\" at \(path(ctx.codingPath + [key]))." + example
    case .typeMismatch(let type, let ctx):
        return "Invalid request: \(path(ctx.codingPath)) should be \(type)." + example
    case .valueNotFound(let type, let ctx):
        return "Invalid request: \(path(ctx.codingPath)) is null, expected \(type)." + example
    case .dataCorrupted(let ctx):
        return "Invalid request at \(path(ctx.codingPath)): \(ctx.debugDescription)" + example
    @unknown default:
        return error.localizedDescription
    }
}
