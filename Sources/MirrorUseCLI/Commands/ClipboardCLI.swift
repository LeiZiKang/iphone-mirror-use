import Foundation
import MirrorUseCore

extension MirrorUseCLIApp {
    static func parseInputModeFlag(_ args: [String]) throws -> TextInputMode? {
        if hasFlag(args, "--paste") { return .paste }
        if hasFlag(args, "--keys") { return .keys }
        guard let raw = flagValue(args, "--input-mode") else { return nil }
        guard let mode = TextInputMode(rawValue: raw.lowercased()) else {
            throw MirrorUseError.invalidArgument("Invalid --input-mode '\(raw)'. Expected auto|keys|paste.")
        }
        return mode
    }

    static func runClipboardCLI(args: [String], appTarget: String?, executor: CommandExecutor) async throws {
        let sub = args.first?.lowercased() ?? ""
        let rest = Array(args.dropFirst())
        let slot = flagValue(rest, "--slot")
        let pos = positionalArgs(rest)

        switch sub {
        case "set":
            guard let text = flagValue(rest, "--text") ?? pos.first else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use clipboard set <text> [--slot <name>]")
            }
            let data = try await executor.call(method: "clipboard", params: ClipboardRequest(action: "set", slot: slot, text: text))
            printPrettyData(data)

        case "get", "clear", "list":
            let data = try await executor.call(method: "clipboard", params: ClipboardRequest(action: sub, slot: slot))
            printPrettyData(data)

        case "paste":
            let req = ClipboardRequest(
                action: "paste",
                slot: slot,
                text: flagValue(rest, "--text") ?? pos.first,
                app: appTarget,
                target: flagValue(rest, "--target"),
                occurrence: intFlag(rest, "--occurrence") ?? 0,
                x: doubleFlag(rest, "--x"),
                y: doubleFlag(rest, "--y"),
                normalized: hasFlag(rest, "--normalized"),
                clearFirst: hasFlag(rest, "--clear"),
                pressEnter: hasFlag(rest, "--enter"),
                focusDelayMs: intFlag(rest, "--focus-delay-ms") ?? 220,
                waitAfterMs: intFlag(rest, "--wait-ms") ?? 0,
                settle: hasFlag(rest, "--settle"),
                observe: parseObserveFlag(rest)
            )
            let data = try await executor.call(method: "clipboard", params: req)
            if !wantsFullJSON,
               let res = try? JSONDecoder().decode(ClipboardResponse.self, from: data),
               let receipt = res.receipt,
               let receiptData = try? JSONEncoder().encode(receipt) {
                printPrettyData(receiptData)
            } else {
                printPrettyData(data)
            }

        default:
            throw MirrorUseError.invalidArgument(
                "Usage: mirror-use clipboard <set <text> | get | clear | list | paste [text]> [--slot <name>] [--target @ref] [--clear] [--enter]"
            )
        }
    }
}
