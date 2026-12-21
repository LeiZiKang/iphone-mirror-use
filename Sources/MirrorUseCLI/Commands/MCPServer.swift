import Foundation
import MirrorUseCore

/// Spec-compliant stdio MCP (Model Context Protocol) JSON-RPC 2.0 server for Antigravity,
/// Claude Code, Claude Desktop, and Cursor.
/// Writes strictly newline-delimited JSON-RPC responses to stdout; diagnostics go to stderr only.
final class MCPServer {
    let executor: CommandExecutor

    init(executor: CommandExecutor) {
        self.executor = executor
    }

    func run() async {
        // Disable stdout buffering so JSON-RPC responses flush immediately.
        setbuf(stdout, nil)
        let executor = self.executor
        DispatchQueue.global(qos: .userInitiated).async { executor.warmUp() } // never delay `initialize`
        let decoder = JSONDecoder()
        let binary = BinaryWatcher()
        // While waiting for the next request (nothing read yet), swap to a newer build at once, so even
        // the first request after an update is served by the new code. Unread bytes stay in the pipe.
        let input = StdinLines(onIdle: {
            if binary.changed() {
                fputs("[mirror-use mcp] new build detected while idle, reloading\n", stderr)
                setenv("MIRROR_USE_MCP_RELOADED", "1", 1)
                binary.reexec()
                unsetenv("MIRROR_USE_MCP_RELOADED")
            }
        })
        if ProcessInfo.processInfo.environment["MIRROR_USE_MCP_RELOADED"] != nil {
            unsetenv("MIRROR_USE_MCP_RELOADED")
            // Tell the client the (possibly new) tool list should be fetched again.
            writeJSON(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        }

        while true {
            // Between requests, swap to a freshly built binary in place (same pid, same pipes), so agents
            // always test the newest build without reconnecting the MCP server.
            if input.isEmpty, binary.changed() {
                fputs("[mirror-use mcp] new build detected, reloading\n", stderr)
                setenv("MIRROR_USE_MCP_RELOADED", "1", 1)
                binary.reexec()
                unsetenv("MIRROR_USE_MCP_RELOADED")
            }
            guard let line = input.next() else { break }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": NSNull(),
                    "error": ["code": -32700, "message": "Parse error"],
                ])
                continue
            }

            let method = obj["method"] as? String ?? ""
            let idValue = obj["id"]
            let params = obj["params"] as? [String: Any] ?? [:]

            // Notifications have no `id` and expect no reply.
            if idValue == nil {
                continue
            }
            let responseID = idValue!

            switch method {
            case "initialize":
                let clientProto = (params["protocolVersion"] as? String) ?? "2024-11-05"
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": responseID,
                    "result": [
                        "protocolVersion": clientProto,
                        "capabilities": [
                            "tools": ["listChanged": true]
                        ],
                        "serverInfo": [
                            "name": "iphone-mirror-use",
                            "version": MirrorUseVersion.current,
                        ],
                        "instructions": "Background macOS iPhone Mirroring control (zero cursor/focus stealing). Prefer mirror_snapshot (@ref text map) for speed; use mirror_screenshot with crop/grid/annotate when visual layout matters; batch multi-step flows with mirror_batch or mirror_fill + observe='snapshot'.",
                    ],
                ])

            case "ping":
                writeJSON(["jsonrpc": "2.0", "id": responseID, "result": [:]])

            case "tools/list":
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": responseID,
                    "result": ["tools": Self.toolDefinitions],
                ])

            case "tools/call":
                let toolName = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                let toolResult = await handleToolCall(name: toolName, args: args, decoder: decoder)
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": responseID,
                    "result": toolResult,
                ])

            default:
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": responseID,
                    "error": ["code": -32601, "message": "Method not found: \(method)"],
                ])
            }
        }
    }

    private func handleToolCall(name: String, args rawArgs: [String: Any], decoder: JSONDecoder) async -> [String: Any] {
        // `window` travels inside `app` ("xcode@MyApp") so every request type carries it unchanged.
        var args = rawArgs
        if let window = (rawArgs["window"] as? String)?.trimmingCharacters(in: .whitespaces), !window.isEmpty {
            args["app"] = "\((rawArgs["app"] as? String) ?? "")@\(window)"
            args["window"] = nil
        }
        do {
            switch name {
            case "mirror_apps":
                let action = (stringArg(args, "action") ?? "list").lowercased()
                switch action {
                case "list":
                    let data = try await executor.call(method: "apps_list", params: nil as [String: String]?)
                    let list = try decoder.decode([AppStatusEntry].self, from: data)
                    return textResult(prettyJSON(list))
                case "discover":
                    let data = try await executor.call(method: "apps_discover", params: nil as [String: String]?)
                    let list = try decoder.decode([DiscoveredAppEntry].self, from: data)
                    return textResult(prettyJSON(list))
                case "add":
                    let rawData = try JSONSerialization.data(withJSONObject: args)
                    let req = try decoder.decode(AppAddRequest.self, from: rawData)
                    let data = try await executor.call(method: "apps_add", params: req)
                    let saved = try decoder.decode(AppTargetConfig.self, from: data)
                    return textResult(prettyJSON(saved))
                case "remove":
                    guard let id = stringArg(args, "id") else {
                        throw MirrorUseError.invalidArgument("mirror_apps(action='remove') requires 'id'.")
                    }
                    let data = try await executor.call(method: "apps_remove", params: AppRemoveRequest(id: id))
                    return textResult(String(data: data, encoding: .utf8) ?? "{}")
                default:
                    throw MirrorUseError.invalidArgument("Unknown mirror_apps action '\(action)'. Use list|discover|add|remove.")
                }

            case "mirror_status":
                let data = try await executor.call(method: "status", params: StatusRequest(app: stringArg(args, "app")))
                let status = try decoder.decode(StatusResponse.self, from: data)
                return textResult(prettyJSON(status))

            case "mirror_snapshot":
                let opts = SnapshotOptions(
                    app: stringArg(args, "app"),
                    fast: boolArg(args, "fast", default: false),
                    withScreenshot: boolArg(args, "withScreenshot", default: false),
                    annotate: boolArg(args, "annotate", default: true),
                    grid: boolArg(args, "grid", default: false),
                    scale: doubleArg(args, "scale", default: 1.0),
                    format: stringArg(args, "format") ?? "jpeg",
                    quality: doubleArg(args, "quality", default: 0.78),
                    outPath: stringArg(args, "outPath"),
                    includeBase64: true
                )
                var snapOpts = opts
                snapOpts.ocr = args["ocr"] as? Bool
                let data = try await executor.call(method: "snapshot", params: snapOpts)
                let snap = try decoder.decode(SnapshotResult.self, from: data)
                return snapshotContent(snap)

            case "mirror_screenshot":
                let opts = ScreenshotOptions(
                    app: stringArg(args, "app"),
                    scale: doubleArg(args, "scale", default: 1.0),
                    format: stringArg(args, "format") ?? "jpeg",
                    quality: doubleArg(args, "quality", default: 0.78),
                    crop: doubleArrayArg(args, "crop"),
                    grid: boolArg(args, "grid", default: false),
                    gridStep: intArg(args, "gridStep", default: 50),
                    annotate: boolArg(args, "annotate", default: false),
                    outPath: stringArg(args, "outPath"),
                    includeBase64: true,
                    detectState: boolArg(args, "detectState", default: false)
                )
                let data = try await executor.call(method: "screenshot", params: opts)
                let shot = try decoder.decode(ScreenshotResult.self, from: data)
                return screenshotContent(shot)

            case "mirror_click":
                let req = ClickRequest(
                    app: stringArg(args, "app"),
                    target: stringArg(args, "target"),
                    occurrence: intArg(args, "occurrence", default: 0),
                    x: optDoubleArg(args, "x"),
                    y: optDoubleArg(args, "y"),
                    normalized: boolArg(args, "normalized", default: false),
                    clicks: intArg(args, "clicks", default: 1),
                    button: stringArg(args, "button") ?? "left",
                    holdMs: intArg(args, "holdMs", default: 40),
                    waitAfterMs: intArg(args, "waitAfterMs", default: 0),
                    settle: boolArg(args, "settle", default: false),
                    observe: parseObserve(stringArg(args, "observe"), default: .none),
                    screenshotOptions: parseShotOptions(args)
                )
                var fgReq = req
                fgReq.foreground = args["foreground"] as? Bool
                let data = try await executor.call(method: "click", params: fgReq)
                let receipt = try decoder.decode(ActionReceipt.self, from: data)
                return receiptContent(receipt)

            case "mirror_fill":
                guard let text = stringArg(args, "text") else {
                    throw MirrorUseError.invalidArgument("mirror_fill requires 'text'.")
                }
                let req = FillRequest(
                    app: stringArg(args, "app"), target: stringArg(args, "target"),
                    occurrence: intArg(args, "occurrence", default: 0),
                    x: optDoubleArg(args, "x"), y: optDoubleArg(args, "y"),
                    normalized: boolArg(args, "normalized", default: false),
                    text: text, clearFirst: boolArg(args, "clearFirst", default: false),
                    pressEnter: boolArg(args, "pressEnter", default: false),
                    focusDelayMs: intArg(args, "focusDelayMs", default: 220),
                    charDelayMs: intArg(args, "charDelayMs", default: 16),
                    waitAfterMs: intArg(args, "waitAfterMs", default: 0),
                    settle: boolArg(args, "settle", default: true),
                    observe: parseObserve(stringArg(args, "observe"), default: .snapshot),
                    screenshotOptions: parseShotOptions(args),
                    inputMode: try parseInputMode(stringArg(args, "inputMode"))
                )
                let data = try await executor.call(method: "fill", params: req)
                return receiptContent(try decoder.decode(ActionReceipt.self, from: data))

            case "mirror_type":
                guard let text = stringArg(args, "text") else {
                    throw MirrorUseError.invalidArgument("mirror_type requires 'text'.")
                }
                let req = TypeRequest(
                    app: stringArg(args, "app"), text: text,
                    pressEnter: boolArg(args, "pressEnter", default: false),
                    clearFirst: boolArg(args, "clearFirst", default: false),
                    charDelayMs: intArg(args, "charDelayMs", default: 16),
                    waitAfterMs: intArg(args, "waitAfterMs", default: 0),
                    settle: boolArg(args, "settle", default: false),
                    observe: parseObserve(stringArg(args, "observe"), default: .none),
                    screenshotOptions: parseShotOptions(args),
                    inputMode: try parseInputMode(stringArg(args, "inputMode"))
                )
                let data = try await executor.call(method: "type", params: req)
                return receiptContent(try decoder.decode(ActionReceipt.self, from: data))

            case "mirror_clipboard":
                return try await handleClipboardTool(args: args, decoder: decoder)

            case "mirror_key":
                guard let key = stringArg(args, "key") else {
                    throw MirrorUseError.invalidArgument("mirror_key requires 'key'.")
                }
                let req = KeyRequest(
                    app: stringArg(args, "app"),
                    key: key,
                    repeatCount: intArg(args, "repeatCount", default: 1),
                    waitAfterMs: intArg(args, "waitAfterMs", default: 0),
                    settle: boolArg(args, "settle", default: false),
                    observe: parseObserve(stringArg(args, "observe"), default: .none),
                    screenshotOptions: parseShotOptions(args)
                )
                var fgReq = req
                fgReq.foreground = args["foreground"] as? Bool
                let data = try await executor.call(method: "key", params: fgReq)
                let receipt = try decoder.decode(ActionReceipt.self, from: data)
                return receiptContent(receipt)

            case "mirror_menu":
                guard let path = stringArg(args, "path") else {
                    throw MirrorUseError.invalidArgument("mirror_menu requires 'path', e.g. \"Product > Build\".")
                }
                let req = MenuRequest(
                    app: stringArg(args, "app"),
                    path: path,
                    waitAfterMs: intArg(args, "waitAfterMs", default: 0),
                    settle: boolArg(args, "settle", default: false),
                    observe: parseObserve(stringArg(args, "observe"), default: .none)
                )
                var fgReq = req
                fgReq.foreground = args["foreground"] as? Bool
                let data = try await executor.call(method: "menu", params: fgReq)
                let receipt = try decoder.decode(ActionReceipt.self, from: data)
                return receiptContent(receipt)

            case "mirror_scroll":
                let req = ScrollRequest(
                    app: stringArg(args, "app"),
                    x: optDoubleArg(args, "x"),
                    y: optDoubleArg(args, "y"),
                    normalized: boolArg(args, "normalized", default: false),
                    direction: stringArg(args, "direction"),
                    deltaX: intArg(args, "deltaX", default: 0),
                    deltaY: intArg(args, "deltaY", default: -45),
                    steps: intArg(args, "steps", default: 8),
                    stepDelayMs: intArg(args, "stepDelayMs", default: 14),
                    usePhase: boolArg(args, "usePhase", default: false),
                    allowFocusFallback: args["allowFocusFallback"] as? Bool,
                    waitAfterMs: intArg(args, "waitAfterMs", default: 0),
                    settle: boolArg(args, "settle", default: false),
                    observe: parseObserve(stringArg(args, "observe"), default: .snapshot),
                    screenshotOptions: parseShotOptions(args)
                )
                let data = try await executor.call(method: "scroll", params: req)
                let receipt = try decoder.decode(ActionReceipt.self, from: data)
                return receiptContent(receipt)

            case "mirror_swipe":
                guard let x1 = optDoubleArg(args, "x1"),
                      let y1 = optDoubleArg(args, "y1"),
                      let x2 = optDoubleArg(args, "x2"),
                      let y2 = optDoubleArg(args, "y2") else {
                    throw MirrorUseError.invalidArgument("mirror_swipe requires x1, y1, x2, y2.")
                }
                let req = SwipeRequest(
                    app: stringArg(args, "app"),
                    x1: x1, y1: y1, x2: x2, y2: y2,
                    normalized: boolArg(args, "normalized", default: false),
                    durationMs: intArg(args, "durationMs", default: 320),
                    steps: intArg(args, "steps", default: 20),
                    waitAfterMs: intArg(args, "waitAfterMs", default: 0),
                    settle: boolArg(args, "settle", default: false),
                    observe: parseObserve(stringArg(args, "observe"), default: .snapshot),
                    screenshotOptions: parseShotOptions(args)
                )
                let data = try await executor.call(method: "swipe", params: req)
                let receipt = try decoder.decode(ActionReceipt.self, from: data)
                return receiptContent(receipt)

            case "mirror_ocr":
                let req = OCRRequest(
                    app: stringArg(args, "app"),
                    query: stringArg(args, "query"),
                    caseSensitive: boolArg(args, "caseSensitive", default: false),
                    fast: boolArg(args, "fast", default: false),
                    crop: doubleArrayArg(args, "crop")
                )
                let data = try await executor.call(method: "ocr", params: req)
                let ocr = try decoder.decode(OCRResult.self, from: data)
                return textResult(prettyJSON(ocr))

            case "mirror_wait":
                if let query = stringArg(args, "query"), !query.isEmpty {
                    let req = WaitTextRequest(
                        app: stringArg(args, "app"),
                        query: query,
                        disappear: boolArg(args, "disappear", default: false),
                        timeoutMs: intArg(args, "timeoutMs", default: 10_000),
                        pollIntervalMs: intArg(args, "pollIntervalMs", default: 350),
                        observe: parseObserve(stringArg(args, "observe"), default: .snapshot),
                        screenshotOptions: parseShotOptions(args)
                    )
                    let data = try await executor.call(method: "wait_text", params: req)
                    let receipt = try decoder.decode(ActionReceipt.self, from: data)
                    return receiptContent(receipt)
                } else {
                    let req = WaitChangeRequest(
                        app: stringArg(args, "app"),
                        timeoutMs: intArg(args, "timeoutMs", default: 4_000),
                        stableMs: intArg(args, "stableMs", default: 250),
                        changeThreshold: doubleArg(args, "changeThreshold", default: 0.012),
                        observe: parseObserve(stringArg(args, "observe"), default: .snapshot),
                        screenshotOptions: parseShotOptions(args)
                    )
                    let data = try await executor.call(method: "wait_change", params: req)
                    let receipt = try decoder.decode(ActionReceipt.self, from: data)
                    return receiptContent(receipt)
                }

            case "mirror_batch":
                let rawData = try JSONSerialization.data(withJSONObject: args)
                let req = try decoder.decode(BatchRequest.self, from: rawData)
                let data = try await executor.call(method: "batch", params: req)
                let res = try decoder.decode(BatchResult.self, from: data)
                return batchContent(res)

            case "mirror_pack_list":
                let req = PackListRequest(
                    app: stringArg(args, "app"),
                    matchCurrentScreen: boolArg(args, "matchCurrentScreen", default: true)
                )
                let data = try await executor.call(method: "pack_list", params: req)
                let packs = try decoder.decode([PackSummary].self, from: data)
                return textResult(prettyJSON(packs))

            case "mirror_pack_get":
                guard let id = stringArg(args, "id") else {
                    throw MirrorUseError.invalidArgument("mirror_pack_get requires 'id'.")
                }
                let data = try await executor.call(method: "pack_get", params: PackGetRequest(id: id))
                let pack = try decoder.decode(ExperiencePack.self, from: data)
                return textResult(prettyJSON(pack))

            case "mirror_pack_save":
                let rawData = try JSONSerialization.data(withJSONObject: args)
                let req = try decoder.decode(PackSaveRequest.self, from: rawData)
                let data = try await executor.call(method: "pack_save", params: req)
                let pack = try decoder.decode(ExperiencePack.self, from: data)
                return textResult(prettyJSON(pack))

            case "mirror_pack_run":
                guard let packId = stringArg(args, "packId"),
                      let recipeId = stringArg(args, "recipeId") else {
                    throw MirrorUseError.invalidArgument("mirror_pack_run requires 'packId' and 'recipeId'.")
                }
                let paramsDict = (args["params"] as? [String: String]) ?? [:]
                let req = PackRunRequest(
                    app: stringArg(args, "app"),
                    packId: packId,
                    recipeId: recipeId,
                    params: paramsDict,
                    settleAfter: boolArg(args, "settleAfter", default: true),
                    observe: stringArg(args, "observe").flatMap { ObserveMode(rawValue: $0.lowercased()) }
                )
                let data = try await executor.call(method: "pack_run", params: req)
                let res = try decoder.decode(BatchResult.self, from: data)
                return batchContent(res)

            default:
                return errorResult("Unknown tool: \(name)")
            }
        } catch {
            return errorResult(readableError(error))
        }
    }

    // MARK: - MCP Content Builders

    private func textResult(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": false]
    }

    private func errorResult(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": "Error: \(message)"]], "isError": true]
    }

    private func snapshotContent(_ snap: SnapshotResult) -> [String: Any] {
        var content: [[String: Any]] = [
            ["type": "text", "text": "\(snap.text)\n(elapsed: \(snap.elapsedMs)ms)"]
        ]
        if let shot = snap.screenshot, let b64 = shot.base64 {
            content.append([
                "type": "image",
                "data": b64,
                "mimeType": shot.mimeType,
            ])
        }
        return ["content": content, "isError": false]
    }

    private func screenshotContent(_ shot: ScreenshotResult) -> [String: Any] {
        var meta = "[screenshot \(shot.imageWidth)x\(shot.imageHeight) | window=\(Int(round(shot.windowWidth)))x\(Int(round(shot.windowHeight))) | \(shot.format) \(shot.byteCount / 1024)KB | \(shot.elapsedMs)ms | focusStolen=\(shot.focusStolen) cursorMoved=\(shot.cursorMoved)]"
        if let crop = shot.crop {
            meta += " crop=\(crop.map { Int(round($0)) })"
        }
        if let path = shot.outPath {
            meta += " saved=\(path)"
        }
        if let state = shot.screenState {
            meta += " state=\(state.rawValue)"
        }
        var content: [[String: Any]] = [["type": "text", "text": meta]]
        if let b64 = shot.base64 {
            content.append([
                "type": "image",
                "data": b64,
                "mimeType": shot.mimeType,
            ])
        }
        return ["content": content, "isError": false]
    }

    func receiptContent(_ r: ActionReceipt) -> [String: Any] {
        var lines: [String] = [
            "ok=\(r.ok) action=\(r.action) \(r.detail) (\(r.elapsedMs)ms | focusStolen=\(r.focusStolen) cursorMoved=\(r.cursorMoved) via=\(r.deliveryMethod))" + (r.warning.map { "\nWARNING: \($0)" } ?? "")
        ]
        if let snap = r.snapshot {
            lines.append("")
            lines.append(snap.text)
        }
        var content: [[String: Any]] = [["type": "text", "text": lines.joined(separator: "\n")]]
        let shot = r.screenshot ?? r.snapshot?.screenshot
        if let s = shot, let b64 = s.base64 {
            content.append([
                "type": "image",
                "data": b64,
                "mimeType": s.mimeType,
            ])
        }
        return ["content": content, "isError": !r.ok]
    }

    private func batchContent(_ b: BatchResult) -> [String: Any] {
        var lines: [String] = [
            "ok=\(b.ok) completed=\(b.completed)/\(b.total) (\(b.elapsedMs)ms | focusStolen=\(b.focusStolen) cursorMoved=\(b.cursorMoved))"
        ]
        for (i, r) in b.receipts.enumerated() {
            lines.append("  \(i + 1). \(r.action): \(r.detail)")
        }
        if let snap = b.snapshot {
            lines.append("")
            lines.append(snap.text)
        }
        var content: [[String: Any]] = [["type": "text", "text": lines.joined(separator: "\n")]]
        let shot = b.screenshot ?? b.snapshot?.screenshot
        if let s = shot, let b64 = s.base64 {
            content.append([
                "type": "image",
                "data": b64,
                "mimeType": s.mimeType,
            ])
        }
        return ["content": content, "isError": !b.ok]
    }

    private func writeJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else {
            return
        }
        print(str)
        fflush(stdout)
    }

    func prettyJSON<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    // MARK: - Argument Parsers

    func stringArg(_ dict: [String: Any], _ key: String) -> String? { dict[key] as? String }
    func boolArg(_ dict: [String: Any], _ key: String, default def: Bool) -> Bool { (dict[key] as? Bool) ?? def }
    func intArg(_ dict: [String: Any], _ key: String, default def: Int) -> Int {
        if let n = dict[key] as? Int { return n }
        if let d = dict[key] as? Double { return Int(d) }
        return def
    }
    func doubleArg(_ dict: [String: Any], _ key: String, default def: Double) -> Double {
        if let d = dict[key] as? Double { return d }
        if let n = dict[key] as? Int { return Double(n) }
        return def
    }
    func optDoubleArg(_ dict: [String: Any], _ key: String) -> Double? {
        if let d = dict[key] as? Double { return d }
        if let n = dict[key] as? Int { return Double(n) }
        return nil
    }

    private func doubleArrayArg(_ dict: [String: Any], _ key: String) -> [Double]? {
        guard let arr = dict[key] as? [Any] else { return nil }
        let out = arr.compactMap { v -> Double? in
            if let d = v as? Double { return d }
            if let n = v as? Int { return Double(n) }
            return nil
        }
        return out.count == arr.count ? out : nil
    }

    func parseObserve(_ raw: String?, default def: ObserveMode) -> ObserveMode {
        guard let raw = raw?.lowercased(), let mode = ObserveMode(rawValue: raw) else { return def }
        return mode
    }

    func parseShotOptions(_ args: [String: Any]) -> ScreenshotOptions? {
        guard args["annotate"] != nil || args["grid"] != nil || args["scale"] != nil else { return nil }
        return ScreenshotOptions(
            scale: doubleArg(args, "scale", default: 1.0),
            format: stringArg(args, "format") ?? "jpeg",
            quality: doubleArg(args, "quality", default: 0.78),
            grid: boolArg(args, "grid", default: false),
            annotate: boolArg(args, "annotate", default: true),
            includeBase64: true
        )
    }

    // MARK: - Tool Schemas

    static let toolDefinitions: [[String: Any]] = {
        let appProp: [String: Any] = [
            "type": "string",
            "description": "Target app: an id or alias registered in ~/.config/iphone-mirror-use/apps.json (default 'iphone-mirroring'). Call mirror_apps to list them; any running Mac or iOS-on-Mac app can be added with mirror_apps(action: 'discover'), then mirror_apps(action: 'add').",
        ]
        var base: [[String: Any]] = [
        [
            "name": "mirror_apps",
            "description": "Manage the extensible user-configured app registry (~/.config/iphone-mirror-use/apps.json). List configured apps + live window status, discover running Mac/iOS-on-Mac apps, or register/remove allowed target apps.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["list", "discover", "add", "remove"], "description": "Default 'list'."],
                    "id": ["type": "string", "description": "Short app ID for add/remove (e.g. 'notes', 'wechat')."],
                    "name": ["type": "string", "description": "Display name for add."],
                    "bundleId": ["type": "string", "description": "macOS Bundle ID for add."],
                    "aliases": ["type": "array", "items": ["type": "string"]],
                    "kind": ["type": "string", "enum": ["iphone_mirroring", "ios_on_mac", "macos_app"]],
                    "scrollMode": ["type": "string", "enum": ["auto", "background", "micro_burst"]],
                    "defaultPackId": ["type": "string"],
                ],
            ],
        ],
        [
            "name": "mirror_status",
            "description": "Inspect window bounds, permissions (Accessibility & Screen Recording), safe tap Y limit, and screen state for iPhone Mirroring or any registered app in apps.json without stealing focus. For Mac apps it also lists every window (`windows`), to pass as `window` when the app has several (Xcode projects).",
            "inputSchema": ["type": "object", "properties": ["app": appProp]],
        ],
        [
            "name": "mirror_snapshot",
            "description": "FAST text-first screen snapshot of the target app. Runs native Apple Vision OCR (~300ms; iOS-on-Mac apps also list Accessibility controls as <button>/<tab>/<input>); Mac apps are read straight from Accessibility (exact text, ~50ms, code editor lines as <line N>) and returns structured top_bar/content/bottom_bar text with clickable @1..@N refs and logical coordinates. Set withScreenshot=true to also receive a Set-of-Mark annotated image.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "fast": ["type": "boolean", "description": "Use faster lower-accuracy OCR (default false)."],
                    "ocr": ["type": "boolean", "description": "Mac apps are read from Accessibility (exact text, fast). Set true to also run text recognition on the image, for canvases, previews and other content Accessibility can't see."],
                    "withScreenshot": ["type": "boolean", "description": "Also attach an image of the iPhone screen (default false for maximum speed)."],
                    "annotate": ["type": "boolean", "description": "Draw @1..@N Set-of-Mark badges on the attached screenshot (default true)."],
                    "grid": ["type": "boolean", "description": "Overlay logical coordinate gridlines on attached screenshot (default false)."],
                    "scale": ["type": "number", "description": "Image scale factor relative to logical window size (default 1.0)."],
                    "outPath": ["type": "string", "description": "Optional file path to save the screenshot."],
                ],
            ],
        ],
        [
            "name": "mirror_screenshot",
            "description": "Capture a silent background screenshot of the target app's window (even when covered by other windows). Supports Retina zoom via crop=[x1,y1,x2,y2], coordinate grid overlay, and Set-of-Mark @ref badges.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "scale": ["type": "number", "description": "Scale relative to logical window points (default 1.0; 1px = 1pt)."],
                    "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Image format (default jpeg for speed)."],
                    "quality": ["type": "number", "description": "JPEG quality 0.1-1.0 (default 0.78)."],
                    "crop": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4, "description": "Zoom crop [x1, y1, x2, y2] in logical window points (captured at native Retina resolution)."],
                    "grid": ["type": "boolean", "description": "Draw labeled logical coordinate grid (default false)."],
                    "gridStep": ["type": "integer", "description": "Grid spacing in logical points (default 50)."],
                    "annotate": ["type": "boolean", "description": "Run OCR and draw @1..@N Set-of-Mark badges (default false)."],
                    "outPath": ["type": "string", "description": "Optional path to save image file."],
                ],
            ],
        ],
        [
            "name": "mirror_click",
            "description": "Tap or long-press in the target app's window in the background without moving the real mouse cursor or stealing focus. On Mac / iOS-on-Mac apps a plain tap presses the control through Accessibility. Target either a snapshot ref ('@5'), visible text ('text=Send'), or logical coordinates (x, y).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "foreground": ["type": "boolean", "description": "Mac apps: bring the app forward for a moment (after a pause in the person's typing) and give focus back. Only for commands that do nothing in the background, such as Xcode's Build, Run and Test. Default false."],
                    "target": ["type": "string", "description": "Snapshot ref (e.g. '@5') or text selector (e.g. 'text=Messages')."],
                    "occurrence": ["type": "integer", "description": "0-based match index when using text=... (default 0)."],
                    "x": ["type": "number", "description": "Logical X coordinate inside the target window."],
                    "y": ["type": "number", "description": "Logical Y coordinate inside the target window (on iPhone Mirroring keep it below safeMaxY to avoid the iOS Home gesture)."],
                    "normalized": ["type": "boolean", "description": "Interpret x/y as [0..1] ratios instead of logical points (default false)."],
                    "clicks": ["type": "integer", "description": "1 for single tap, 2 for double tap (default 1)."],
                    "holdMs": ["type": "integer", "description": "Hold duration in ms (40 for tap, >=600 for long press)."],
                    "waitAfterMs": ["type": "integer", "description": "Optional fixed delay after click (ms)."],
                    "settle": ["type": "boolean", "description": "Wait adaptively for UI animation/loading to settle (default false)."],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"], "description": "Observation to return after action (default none; set 'snapshot' to save a round-trip)."],
                ],
            ],
        ],
        [
            "name": "mirror_fill",
            "description": "Atomic fast input: click target (@ref, text=..., or x/y) to focus a text field, optionally clear it, type UTF-8 text (English, Chinese, emoji) silently in the background without touching clipboard or focus, optionally press Enter, settle, and return the new snapshot.",
            "inputSchema": [
                "type": "object",
                "required": ["text"],
                "properties": [
                    "target": ["type": "string", "description": "Snapshot ref ('@2') or text selector ('text=Search')."],
                    "occurrence": ["type": "integer", "description": "0-based match index (default 0)."],
                    "x": ["type": "number"],
                    "y": ["type": "number"],
                    "normalized": ["type": "boolean"],
                    "text": ["type": "string", "description": "Text to type (ASCII, Chinese, Japanese, emoji)."],
                    "clearFirst": ["type": "boolean", "description": "Select all + delete before typing (default false)."],
                    "pressEnter": ["type": "boolean", "description": "Press Return after typing (default false)."],
                    "inputMode": ["type": "string", "enum": ["auto", "keys", "paste"], "description": "Delivery mode: 'auto' (default; uses managed paste for long/mixed/multiline text on iPhone Mirroring), 'keys' (zero clipboard), or 'paste' (MirrorUse guarded paste with restore)."],
                    "settle": ["type": "boolean", "description": "Wait adaptively for UI settle after typing (default true)."],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"], "description": "Observation to return afterward (default snapshot)."],
                ],
            ],
        ],
        [
            "name": "mirror_type",
            "description": "Type Unicode text (ASCII, Chinese, emoji) into the focused text field of the target app silently in the background. On iPhone Mirroring, 'auto' uses key events for short single-run text and MirrorUse's guarded paste (conflict-checked + restored) for long, mixed, or multiline text. Do not use shell pbcopy.",
            "inputSchema": [
                "type": "object",
                "required": ["text"],
                "properties": [
                    "text": ["type": "string"],
                    "clearFirst": ["type": "boolean"],
                    "pressEnter": ["type": "boolean"],
                    "charDelayMs": ["type": "integer"],
                    "inputMode": ["type": "string", "enum": ["auto", "keys", "paste"]],
                    "settle": ["type": "boolean"],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"]],
                ],
            ],
        ],
        clipboardToolDefinition,
        [
            "name": "mirror_key",
            "description": "Send a key, or an iPhone Mirroring shortcut, silently in the background. Supports 'home' (Cmd+1), 'app_switcher' (Cmd+2), 'spotlight' (Cmd+3), 'return', 'delete', 'escape', 'tab', arrows, and modifier combos like 'cmd+a'. In Mac apps a shortcut that belongs to a menu item (cmd+b) presses that item for the target window.",
            "inputSchema": [
                "type": "object",
                "required": ["key"],
                "properties": [
                    "foreground": ["type": "boolean", "description": "Mac apps: bring the app forward for a moment (after a pause in the person's typing) and give focus back. Only for commands that do nothing in the background, such as Xcode's Build, Run and Test. Default false."],
                    "key": ["type": "string", "description": "Key name or combo (e.g. 'home', 'app_switcher', 'spotlight', 'return', 'delete', 'cmd+a')."],
                    "repeatCount": ["type": "integer", "description": "Number of times to press (default 1)."],
                    "settle": ["type": "boolean"],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"]],
                ],
            ],
        ],
        [
            "name": "mirror_menu",
            "description": "Mac apps: press a menu item by path for the target window, e.g. 'Product > Build', 'View > Navigators > Find'. With several windows (Xcode projects) the command acts on the window you target, not whichever is active; the app stays in the background. An unknown path lists the available items.",
            "inputSchema": [
                "type": "object",
                "required": ["path"],
                "properties": [
                    "foreground": ["type": "boolean", "description": "Mac apps: bring the app forward for a moment (after a pause in the person's typing) and give focus back. Only for commands that do nothing in the background, such as Xcode's Build, Run and Test. Default false."],
                    "path": ["type": "string", "description": "Menu path with '>' between levels, e.g. 'Product > Build'. Trailing '…' is optional."],
                    "settle": ["type": "boolean"],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"]],
                ],
            ],
        ],
        [
            "name": "mirror_scroll",
            "description": "Scroll inside the target app. Mac / iOS-on-Mac apps scroll fully in the background; iPhone Mirroring briefly comes forward (Apple ignores background scrolling) and everything is restored.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "direction": ["type": "string", "enum": ["up", "down", "left", "right"], "description": "Scroll direction ('down' scrolls content down to reveal lower items)."],
                    "x": ["type": "number", "description": "Optional logical X anchor (default window center)."],
                    "y": ["type": "number", "description": "Optional logical Y anchor (default 55% height)."],
                    "deltaX": ["type": "integer", "description": "Custom horizontal pixel delta per step."],
                    "deltaY": ["type": "integer", "description": "Custom vertical pixel delta per step (default -40)."],
                    "steps": ["type": "integer", "description": "Number of wheel increments (default 8). With a direction on iPhone Mirroring, 8 steps ≈ half a screen; on iOS-on-Mac apps each call scrolls about a page."],
                    "usePhase": ["type": "boolean", "description": "Include trackpad gesture phases (default false)."],
                    "allowFocusFallback": ["type": "boolean", "description": "Apple's iPhone Mirroring ignores wheel events while inactive; when true (default), waits for a human typing/mouse lull, scrolls in ~180ms, and atomically restores cursor & previous frontmost app."],
                    "settle": ["type": "boolean"],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"], "description": "Default 'snapshot'."],
                ],
            ],
        ],
        [
            "name": "mirror_swipe",
            "description": "Perform a smooth interpolated background touch drag/swipe from (x1, y1) to (x2, y2) without moving the physical cursor or stealing focus.",
            "inputSchema": [
                "type": "object",
                "required": ["x1", "y1", "x2", "y2"],
                "properties": [
                    "x1": ["type": "number"],
                    "y1": ["type": "number"],
                    "x2": ["type": "number"],
                    "y2": ["type": "number"],
                    "normalized": ["type": "boolean"],
                    "durationMs": ["type": "integer", "description": "Swipe duration in ms (default 320)."],
                    "steps": ["type": "integer", "description": "Interpolation steps (default 20)."],
                    "settle": ["type": "boolean"],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"], "description": "Default 'snapshot'."],
                ],
            ],
        ],
        [
            "name": "mirror_ocr",
            "description": "Run Apple Vision OCR on the target window (or a cropped sub-region) to find text and exact logical bounding boxes/centers.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Optional substring filter."],
                    "caseSensitive": ["type": "boolean"],
                    "fast": ["type": "boolean"],
                    "crop": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4],
                ],
            ],
        ],
        [
            "name": "mirror_wait",
            "description": "Wait adaptively for either specific text to appear/disappear (pass 'query') OR for the screen to change and finish animating (omit 'query'). Much faster than fixed sleeps.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Optional text to wait for (appear or disappear)."],
                    "disappear": ["type": "boolean", "description": "Wait until 'query' disappears instead of appearing."],
                    "timeoutMs": ["type": "integer", "description": "Maximum wait time in ms (default 10000 for text, 4000 for visual change)."],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"], "description": "Default 'snapshot'."],
                ],
            ],
        ],
        [
            "name": "mirror_batch",
            "description": "Execute a multi-step action sequence (click, fill, type, key, scroll, swipe, click_text, wait_text, wait_change, wait) in ONE fast round-trip and return the final snapshot/screenshot.",
            "inputSchema": [
                "type": "object",
                "required": ["actions"],
                "properties": [
                    "actions": [
                        "type": "array",
                        "description": "Ordered list of action steps.",
                        "items": [
                            "type": "object",
                            "required": ["op"],
                            "properties": [
                                "op": ["type": "string", "enum": ["click", "long_press", "fill", "type", "paste", "key", "scroll", "swipe", "click_text", "wait_text", "wait_change", "wait"]],
                                "target": ["type": "string"],
                                "x": ["type": "number"],
                                "y": ["type": "number"],
                                "x1": ["type": "number"],
                                "y1": ["type": "number"],
                                "x2": ["type": "number"],
                                "y2": ["type": "number"],
                                "text": ["type": "string"],
                                "key": ["type": "string"],
                                "direction": ["type": "string"],
                                "deltaY": ["type": "integer"],
                                "steps": ["type": "integer"],
                                "pressEnter": ["type": "boolean"],
                                "clearFirst": ["type": "boolean"],
                                "query": ["type": "string"],
                                "ms": ["type": "integer"],
                            ],
                        ],
                    ],
                    "settleAfter": ["type": "boolean", "description": "Wait for screen settle after final step (default true)."],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"], "description": "Default 'snapshot'."],
                ],
            ],
        ],
        [
            "name": "mirror_pack_list",
            "description": "List installed Experience Packs (app-specific playbooks, tips, danger zones, and reusable parameterized recipes). Set matchCurrentScreen=true to auto-rank packs matching the current iPhone app.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "matchCurrentScreen": ["type": "boolean", "description": "Match appHints against current iPhone screen OCR (default true)."],
                ],
            ],
        ],
        [
            "name": "mirror_pack_get",
            "description": "Load the full tips, danger zones, and reusable recipes from an Experience Pack by ID.",
            "inputSchema": [
                "type": "object",
                "required": ["id"],
                "properties": [
                    "id": ["type": "string", "description": "Pack ID (e.g. 'ios-system')."],
                ],
            ],
        ],
        [
            "name": "mirror_pack_run",
            "description": "Execute a proven reusable recipe from an Experience Pack in one shot with {{param}} substitution and return the fresh snapshot.",
            "inputSchema": [
                "type": "object",
                "required": ["packId", "recipeId"],
                "properties": [
                    "packId": ["type": "string", "description": "Experience Pack ID."],
                    "recipeId": ["type": "string", "description": "Recipe ID inside the pack."],
                    "params": ["type": "object", "additionalProperties": ["type": "string"], "description": "Key-value template parameters for {{param}} substitution."],
                    "settleAfter": ["type": "boolean"],
                    "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"]],
                ],
            ],
        ],
        [
            "name": "mirror_pack_save",
            "description": "Create or incrementally update a user Experience Pack (~/.config/iphone-mirror-use/packs/<id>.json) to record newly learned app tips, danger zones, or verified reusable recipes.",
            "inputSchema": [
                "type": "object",
                "required": ["id"],
                "properties": [
                    "id": ["type": "string", "description": "Pack ID ([a-z0-9-_])."],
                    "name": ["type": "string"],
                    "description": ["type": "string"],
                    "addAppHints": ["type": "array", "items": ["type": "string"]],
                    "addTips": ["type": "array", "items": ["type": "string"]],
                    "addDangerZones": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "required": ["label", "reason"],
                            "properties": [
                                "label": ["type": "string"],
                                "reason": ["type": "string"],
                            ],
                        ],
                    ],
                    "upsertRecipes": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "required": ["id", "description", "steps"],
                            "properties": [
                                "id": ["type": "string"],
                                "description": ["type": "string"],
                                "params": ["type": "array", "items": ["type": "string"]],
                                "steps": ["type": "array", "items": ["type": "object"]],
                                "observe": ["type": "string", "enum": ["none", "snapshot", "screenshot", "both"]],
                            ],
                        ],
                    ],
                ],
            ],
        ],
    ]
        // Automatically attach the optional `app` parameter to every action/observation tool schema.
        let appTools: Set<String> = [
            "mirror_snapshot", "mirror_screenshot", "mirror_click", "mirror_fill",
            "mirror_type", "mirror_clipboard", "mirror_key", "mirror_scroll", "mirror_swipe",
            "mirror_ocr", "mirror_wait", "mirror_batch", "mirror_pack_list", "mirror_pack_run",
            "mirror_status", "mirror_menu",
        ]
        let windowProp: [String: Any] = [
            "type": "string",
            "description": "Mac apps with several windows (e.g. Xcode projects): part of the window title (\"MyApp\") or its window id. mirror_status lists the app's windows. Default: the app's main window. Several agents can work at once, each in its own window or app.",
        ]
        for idx in base.indices {
            if let name = base[idx]["name"] as? String, appTools.contains(name),
               var schema = base[idx]["inputSchema"] as? [String: Any],
               var props = schema["properties"] as? [String: Any] {
                props["app"] = appProp
                props["window"] = windowProp
                schema["properties"] = props
                base[idx]["inputSchema"] = schema
            }
        }
        return base
    }()
}


/// Line reader over fd 0 with its own buffer, so the process can `exec` itself between requests
/// without losing bytes a C `FILE*` buffer would have read ahead.
final class StdinLines {
    private var buffer = Data()
    private var eof = false
    private let onIdle: () -> Void

    /// `onIdle` runs about once a second while no request is pending and nothing is buffered.
    init(onIdle: @escaping () -> Void = {}) {
        self.onIdle = onIdle
    }

    /// True when no unread bytes (not even a partial line) are buffered.
    var isEmpty: Bool { buffer.isEmpty }

    func next() -> String? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return String(decoding: lineData, as: UTF8.self)
            }
            if eof {
                guard !buffer.isEmpty else { return nil }
                defer { buffer.removeAll() }
                return String(decoding: buffer, as: UTF8.self)
            }
            if buffer.isEmpty {
                var pfd = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 1_000)
                if ready == 0 { onIdle(); continue }
                if ready < 0 && errno == EINTR { continue }
            }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let n = read(0, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
            } else if n == 0 || (n < 0 && errno != EINTR) {
                eof = true
            }
        }
    }
}

/// Notices when `scripts/build-app.sh` replaced the installed binary this process was started from.
///
/// The MCP server (a client that only relays requests to the daemon) swaps itself to the new build at once:
/// it holds no permissions of its own (macOS attributes it to the agent app that started it) and performs
/// no actions, so running the new file gives an agent nothing it couldn't get by running that file itself.
/// The daemon, which holds the permissions, only notices: it pauses and waits for the person.
final class BinaryWatcher {
    private let resolvedPath: String
    private var fingerprint: String?

    init() {
        let launch = CommandLine.arguments.first ?? ""
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: launch) {
            resolvedPath = target.hasPrefix("/")
                ? target
                : ((launch as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
        } else {
            resolvedPath = Bundle.main.executablePath ?? launch
        }
        fingerprint = Self.fingerprint(of: resolvedPath)
    }

    private static func fingerprint(of path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let date = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? NSNumber else { return nil }
        return "\(date.timeIntervalSince1970)-\(size)"
    }

    /// Takes the file on disk as the current one (it changed only in ways that don't matter).
    func acceptCurrent() { fingerprint = Self.fingerprint(of: resolvedPath) }

    func changed() -> Bool {
        guard let old = fingerprint, let now = Self.fingerprint(of: resolvedPath) else { return false }
        return now != old && FileManager.default.isExecutableFile(atPath: resolvedPath)
    }

    /// Replaces this process with the new build. If that fails, keeps serving with the running code.
    func reexec() {
        // Let a build that is still copying/signing finish writing.
        usleep(400_000)
        var cArgs: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) }
        cArgs.append(nil)
        execv(resolvedPath, &cArgs)
        fputs("[mirror-use mcp] reload failed (errno \(errno)); continuing with the running build\n", stderr)
        fingerprint = Self.fingerprint(of: resolvedPath)
    }
}
