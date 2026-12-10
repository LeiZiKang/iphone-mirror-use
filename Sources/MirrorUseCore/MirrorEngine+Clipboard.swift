import Foundation

/// Dedicated MirrorUse clipboard commands and managed-paste routing helpers for `MirrorEngine`.
extension MirrorEngine {
    static func shouldUseManagedPaste(
        target: AppTargetConfig,
        text: String,
        mode: TextInputMode?
    ) -> Bool {
        switch mode ?? .auto {
        case .paste:
            return true
        case .keys:
            return false
        case .auto:
            guard target.kind == .iphoneMirroring else { return false }
            return ManagedPasteboard.shouldUsePasteForIPhoneMirroring(text)
        }
    }

    /// Checks whether typed or pasted text is visible on screen (prefix or suffix, ignoring whitespace).
    /// Checking both ends avoids false warnings when long text scrolls a single-line input horizontally.
    static func isTypedTextVisible(_ text: String, in nodes: [SnapshotNode]) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        guard compact.count >= 2 else { return true }
        let prefixNeedle = String(compact.prefix(8))
        let suffixNeedle = String(compact.suffix(8))
        return nodes.contains { node in
            let haystack = node.text.filter { !$0.isWhitespace }
            if haystack.localizedCaseInsensitiveContains(prefixNeedle) { return true }
            if suffixNeedle != prefixNeedle, haystack.localizedCaseInsensitiveContains(suffixNeedle) {
                return true
            }
            return false
        }
    }

    static func iPhoneTypingWarning(_ needle: String, usedPaste: Bool) -> String {
        if usedPaste {
            return "Pasted text \"\(needle)\" is not visible on screen afterwards. The field may not have had focus (tap it, then try again) "
                + "or it is a password field. Look at the screen before going on."
        }
        return "Typed text \"\(needle)\" is not visible on screen afterwards. The field may not have had focus (tap it, then type again), "
            + "the phone keyboard may be in pinyin mode (retry with inputMode='paste' instead of pbcopy), or it is a password field."
    }

    /// Whether a request may borrow the system pasteboard, so `LaneGate` serializes it globally.
    static func requestNeedsPasteboardLane(
        method: String,
        target: AppTargetConfig,
        params: [String: Any]?
    ) -> Bool {
        if method == "clipboard" {
            return (params?["action"] as? String)?.lowercased() == "paste"
        }
        if method == "fill" || method == "type" {
            let text = params?["text"] as? String ?? ""
            let mode = (params?["inputMode"] as? String).flatMap(TextInputMode.init(rawValue:))
            return shouldUseManagedPaste(target: target, text: text, mode: mode)
        }
        if method == "batch", let steps = params?["actions"] as? [[String: Any]] {
            return steps.contains { step in
                let op = (step["op"] as? String ?? "").lowercased()
                if op == "paste" { return true }
                guard op == "fill" || op == "type" else { return false }
                let text = step["text"] as? String ?? ""
                let mode = (step["inputMode"] as? String).flatMap(TextInputMode.init(rawValue:))
                return shouldUseManagedPaste(target: target, text: text, mode: mode)
            }
        }
        return false
    }

    public func clipboard(_ request: ClipboardRequest) async throws -> ClipboardResponse {
        try ensureNotPaused()
        let action = request.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let slot = ManagedPasteboard.normalizeSlot(request.slot)

        switch action {
        case "set":
            guard let text = request.text else {
                throw MirrorUseError.invalidArgument("clipboard action 'set' requires 'text'.")
            }
            return pasteboard.set(text, slot: slot)

        case "get":
            return pasteboard.get(slot: slot)

        case "clear":
            return pasteboard.clear(slot: slot)

        case "list":
            return pasteboard.list()

        case "paste":
            let textToPaste: String
            if let inlineText = request.text {
                _ = pasteboard.set(inlineText, slot: slot)
                textToPaste = inlineText
            } else if let staged = pasteboard.get(slot: slot).text {
                textToPaste = staged
            } else {
                throw MirrorUseError.invalidArgument(
                    "MirrorUse clipboard slot '\(slot)' is empty. Call clipboard(action: 'set', text: '...') first or pass 'text' directly."
                )
            }

            let hasTarget = request.target != nil || (request.x != nil && request.y != nil)
            let receipt: ActionReceipt
            if hasTarget {
                receipt = try await fill(FillRequest(
                    app: request.app,
                    target: request.target,
                    occurrence: request.occurrence,
                    x: request.x,
                    y: request.y,
                    normalized: request.normalized,
                    text: textToPaste,
                    clearFirst: request.clearFirst,
                    pressEnter: request.pressEnter,
                    focusDelayMs: request.focusDelayMs,
                    waitAfterMs: request.waitAfterMs,
                    settle: request.settle,
                    observe: request.observe,
                    screenshotOptions: request.screenshotOptions,
                    inputMode: .paste
                ))
            } else {
                receipt = try await typeText(TypeRequest(
                    app: request.app,
                    text: textToPaste,
                    pressEnter: request.pressEnter,
                    clearFirst: request.clearFirst,
                    waitAfterMs: request.waitAfterMs,
                    settle: request.settle,
                    observe: request.observe,
                    screenshotOptions: request.screenshotOptions,
                    inputMode: .paste
                ))
            }
            return ClipboardResponse(
                ok: receipt.ok,
                action: "paste",
                slot: slot,
                text: nil,
                length: textToPaste.count,
                hasValue: true,
                receipt: receipt
            )

        default:
            throw MirrorUseError.invalidArgument("Unknown clipboard action '\(request.action)'. Expected set|get|clear|list|paste.")
        }
    }
}
