import Foundation

/// How `fill` / `type` delivers text to the target app.
/// - `auto`: macOS / iOS-on-Mac apps use Accessibility (`AXValue` / `AXSelectedText`) with hardware-key
///   fallback; iPhone Mirroring uses key events for short single-run text and MirrorUse's managed
///   clipboard paste for multiline, mixed, or long (>16 UTF-16 non-ASCII) text.
/// - `keys`: never touches the system pasteboard (key events on iPhone Mirroring, Accessibility on Mac).
/// - `paste`: delivers via MirrorUse's managed clipboard transaction with conflict detection and restore.
public enum TextInputMode: String, Codable, Equatable, Sendable {
    case auto
    case keys
    case paste
}

public struct ClipboardSlotSummary: Codable, Equatable, Sendable {
    public let slot: String
    public let length: Int

    public init(slot: String, length: Int) {
        self.slot = slot
        self.length = length
    }
}

public struct ClipboardResponse: Codable, Sendable {
    public let ok: Bool
    public let action: String
    public let slot: String
    public let text: String?
    public let length: Int
    public let hasValue: Bool
    public let slots: [ClipboardSlotSummary]?
    public let receipt: ActionReceipt?

    public init(
        ok: Bool = true,
        action: String,
        slot: String,
        text: String? = nil,
        length: Int,
        hasValue: Bool,
        slots: [ClipboardSlotSummary]? = nil,
        receipt: ActionReceipt? = nil
    ) {
        self.ok = ok
        self.action = action
        self.slot = slot
        self.text = text
        self.length = length
        self.hasValue = hasValue
        self.slots = slots
        self.receipt = receipt
    }
}

public struct ClipboardRequest: Codable, Sendable {
    public var action: String
    public var slot: String?
    public var text: String?
    public var app: String?
    public var target: String?
    public var occurrence: Int
    public var x: Double?
    public var y: Double?
    public var normalized: Bool
    public var clearFirst: Bool
    public var pressEnter: Bool
    public var focusDelayMs: Int
    public var waitAfterMs: Int
    public var settle: Bool
    public var observe: ObserveMode
    public var screenshotOptions: ScreenshotOptions?

    private enum CodingKeys: String, CodingKey {
        case action, slot, text, app, target, occurrence, x, y, normalized
        case clearFirst, pressEnter, focusDelayMs, waitAfterMs, settle, observe, screenshotOptions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        action = try c.decode(String.self, forKey: .action)
        slot = try c.decodeIfPresent(String.self, forKey: .slot)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        occurrence = try c.decodeIfPresent(Int.self, forKey: .occurrence) ?? 0
        x = try c.decodeIfPresent(Double.self, forKey: .x)
        y = try c.decodeIfPresent(Double.self, forKey: .y)
        normalized = try c.decodeIfPresent(Bool.self, forKey: .normalized) ?? false
        clearFirst = try c.decodeIfPresent(Bool.self, forKey: .clearFirst) ?? false
        pressEnter = try c.decodeIfPresent(Bool.self, forKey: .pressEnter) ?? false
        focusDelayMs = try c.decodeIfPresent(Int.self, forKey: .focusDelayMs) ?? 220
        waitAfterMs = try c.decodeIfPresent(Int.self, forKey: .waitAfterMs) ?? 0
        settle = try c.decodeIfPresent(Bool.self, forKey: .settle) ?? false
        observe = try c.decodeIfPresent(ObserveMode.self, forKey: .observe) ?? .none
        screenshotOptions = try c.decodeIfPresent(ScreenshotOptions.self, forKey: .screenshotOptions)
    }

    public init(
        action: String, slot: String? = nil, text: String? = nil, app: String? = nil,
        target: String? = nil, occurrence: Int = 0, x: Double? = nil, y: Double? = nil,
        normalized: Bool = false, clearFirst: Bool = false, pressEnter: Bool = false,
        focusDelayMs: Int = 220, waitAfterMs: Int = 0, settle: Bool = false,
        observe: ObserveMode = .none, screenshotOptions: ScreenshotOptions? = nil
    ) {
        self.action = action; self.slot = slot; self.text = text; self.app = app
        self.target = target; self.occurrence = occurrence; self.x = x; self.y = y
        self.normalized = normalized; self.clearFirst = clearFirst; self.pressEnter = pressEnter
        self.focusDelayMs = focusDelayMs; self.waitAfterMs = waitAfterMs
        self.settle = settle; self.observe = observe; self.screenshotOptions = screenshotOptions
    }
}

public struct PasteTransactionResult: Equatable, Sendable {
    public let attempts: Int
    public let conflictsDetected: Int
    public let restoredPreviousClipboard: Bool
    public let warning: String?
}
