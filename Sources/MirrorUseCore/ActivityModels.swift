import Foundation

public struct ActivityEvent: Codable, Sendable {
    public let timestamp: String
    public let appId: String
    public let appName: String
    public let action: String
    public let detail: String
    public let windowFrame: RectDTO?
    public let clickPoint: PointDTO?
    public let phase: String // "start" | "finish"
    public let elapsedMs: Int?
    /// CoreGraphics window number of the target, so the HUD can stack itself just above it and follow it.
    public let windowID: UInt32?
    /// Approximate corner radius of the target window in points, so the glow hugs its real outline.
    public let cornerRadius: Double?
    /// Who asked for the action ("claude-code · claude-opus-5-5 · high"), read by the daemon from the socket.
    public let caller: String?

    public init(
        caller: String? = nil,
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        appId: String,
        appName: String,
        action: String,
        detail: String,
        windowFrame: RectDTO? = nil,
        clickPoint: PointDTO? = nil,
        phase: String,
        elapsedMs: Int? = nil,
        windowID: UInt32? = nil,
        cornerRadius: Double? = nil
    ) {
        self.timestamp = timestamp
        self.appId = appId
        self.appName = appName
        self.action = action
        self.detail = detail
        self.windowFrame = windowFrame
        self.clickPoint = clickPoint
        self.phase = phase
        self.elapsedMs = elapsedMs
        self.windowID = windowID
        self.cornerRadius = cornerRadius
        self.caller = caller
    }
}

public struct PauseStateRequest: Codable, Sendable {
    public let paused: Bool
    public init(paused: Bool) { self.paused = paused }
}

public struct HUDStateResponse: Codable, Sendable {
    public let paused: Bool
    public let hudEnabled: Bool
    public let activeApp: String?
    public let activeAction: String?
    public let recent: [ActivityEvent]

    public init(
        paused: Bool,
        hudEnabled: Bool,
        activeApp: String?,
        activeAction: String?,
        recent: [ActivityEvent]
    ) {
        self.paused = paused
        self.hudEnabled = hudEnabled
        self.activeApp = activeApp
        self.activeAction = activeAction
        self.recent = recent
    }
}

/// Protocol bridging `MirrorEngine` events to the AppKit UI layer (`MirrorUseCLI` daemon HUD + Menu Bar)
/// without coupling `MirrorUseCore` directly to UI controllers.
public protocol ActivitySink: AnyObject, Sendable {
    func isPaused() -> Bool
    func setPaused(_ paused: Bool)
    func handleActivity(_ event: ActivityEvent)
    func currentHUDState() -> HUDStateResponse
}
