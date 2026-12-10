import Foundation
import MirrorUseCore

extension MCPServer {
    func parseInputMode(_ raw: String?) throws -> TextInputMode? {
        guard let raw else { return nil }
        guard let mode = TextInputMode(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            throw MirrorUseError.invalidArgument("Invalid inputMode '\(raw)'. Expected 'auto', 'keys', or 'paste'.")
        }
        return mode
    }

    func handleClipboardTool(args: [String: Any], decoder: JSONDecoder) async throws -> [String: Any] {
        guard let action = stringArg(args, "action") else {
            throw MirrorUseError.invalidArgument("mirror_clipboard requires 'action' (set|get|clear|list|paste).")
        }
        let req = ClipboardRequest(
            action: action,
            slot: stringArg(args, "slot"),
            text: stringArg(args, "text"),
            app: stringArg(args, "app"),
            target: stringArg(args, "target"),
            occurrence: intArg(args, "occurrence", default: 0),
            x: optDoubleArg(args, "x"),
            y: optDoubleArg(args, "y"),
            normalized: boolArg(args, "normalized", default: false),
            clearFirst: boolArg(args, "clearFirst", default: false),
            pressEnter: boolArg(args, "pressEnter", default: false),
            focusDelayMs: intArg(args, "focusDelayMs", default: 220),
            waitAfterMs: intArg(args, "waitAfterMs", default: 0),
            settle: boolArg(args, "settle", default: true),
            observe: parseObserve(stringArg(args, "observe"), default: action.lowercased() == "paste" ? .snapshot : .none),
            screenshotOptions: parseShotOptions(args)
        )
        let data = try await executor.call(method: "clipboard", params: req)
        let res = try decoder.decode(ClipboardResponse.self, from: data)
        if let receipt = res.receipt {
            return receiptContent(receipt)
        }
        return ["content": [["type": "text", "text": prettyJSON(res)]], "isError": false]
    }

    static let clipboardToolDefinition: [String: Any] = [
        "name": "mirror_clipboard",
        "description": "MirrorUse's private staging clipboard and guarded atomic paste. Use this instead of shell pbcopy + cmd+v: 'set'/'get'/'clear'/'list' stay strictly in MirrorUse memory (never touching macOS clipboard), and 'paste' borrows the system clipboard under a global lock for one brief atomic Edit -> Paste with external-write conflict detection, Undo+retry, and full restoration of the person's clipboard.",
        "inputSchema": [
            "type": "object",
            "required": ["action"],
            "properties": [
                "action": ["type": "string", "enum": ["set", "get", "clear", "list", "paste"], "description": "Clipboard operation: stage into a private slot ('set'), inspect ('get'/'list'), remove ('clear'), or atomically paste into the target app ('paste')."],
                "slot": ["type": "string", "description": "Optional private slot name (default 'default') so multiple agents can stage independent text."],
                "text": ["type": "string", "description": "Text to stage ('set') or stage-and-paste ('paste'). For 'paste', omit to paste what is already in the slot."],
                "target": ["type": "string", "description": "Optional target field ('@ref' or 'text=...') to tap before pasting."],
                "occurrence": ["type": "integer", "description": "0-based match index for target (default 0)."],
                "x": ["type": "number"],
                "y": ["type": "number"],
                "normalized": ["type": "boolean"],
                "clearFirst": ["type": "boolean", "description": "Clear the field before pasting (default false)."],
                "pressEnter": ["type": "boolean", "description": "Press Return after pasting (default false)."],
                "settle": ["type": "boolean", "description": "Wait adaptively for UI settle after paste (default true)."],
                "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"], "description": "Observation after paste (default 'snapshot')."],
            ],
        ],
    ]
}
