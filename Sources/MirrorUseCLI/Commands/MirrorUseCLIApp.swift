import AppKit
import Foundation
import MirrorUseCore

/// Sends every request to the MirrorUse.app daemon. Nothing runs in this process: the daemon is the one
/// place that performs actions, so every action shows its glow and is recorded there, whichever agent,
/// script or terminal asked for it.
final class CommandExecutor: @unchecked Sendable {
    let socketPath: String
    private var triedDaemonLaunch = false

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    /// Called once when a long-lived MCP session starts: get the daemon warm before the first request.
    func warmUp() {
        guard FileManager.default.fileExists(atPath: SocketTransport.defaultAppBundlePath),
              !SocketTransport.isDaemonAlive(socketPath: socketPath) else { return }
        triedDaemonLaunch = true
        _ = try? SocketTransport.launchDaemonBundle(socketPath: socketPath)
    }

    func call<P: Encodable>(method: String, params: P?) async throws -> Data {
        let paramsData: Data? = try params.map { try JSONEncoder().encode($0) }
        let req = DaemonRequest(method: method, paramsJSON: paramsData)

        guard FileManager.default.fileExists(atPath: SocketTransport.defaultAppBundlePath) else {
            throw MirrorUseError.daemonUnreachable(
                "MirrorUse.app is not installed at \(SocketTransport.defaultAppBundlePath). Actions only run inside it."
            )
        }
        if !triedDaemonLaunch, !SocketTransport.isDaemonAlive(socketPath: socketPath) {
            triedDaemonLaunch = true
            _ = try? SocketTransport.launchDaemonBundle(socketPath: socketPath)
        }
        let resp = try SocketTransport.send(req, socketPath: socketPath, autoStart: true)
        if resp.ok, let result = resp.resultJSON {
            return result
        }
        throw MirrorUseError.engine(resp.error ?? "Daemon returned error.")
    }
}

@main
struct MirrorUseCLIApp {
    static func main() {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        var socketPath = SocketTransport.defaultSocketPath
        var appTarget: String? = nil
        var windowTarget: String? = nil

        // Extract global flags (--socket <path>, --app <id|alias>) anywhere in argv
        var args: [String] = []
        var i = 0
        while i < rawArgs.count {
            let a = rawArgs[i]
            if a == "--direct" {
                fputs("--direct was removed: actions only run inside MirrorUse.app, so each one is shown and recorded.\n", stderr)
                exit(2)
            } else if a == "--socket", i + 1 < rawArgs.count {
                socketPath = rawArgs[i + 1]
                i += 2
            } else if (a == "--app" || a == "-a"), i + 1 < rawArgs.count {
                appTarget = rawArgs[i + 1]
                i += 2
            } else if a == "--window", i + 1 < rawArgs.count {
                windowTarget = rawArgs[i + 1]
                i += 2
            } else {
                args.append(a)
                i += 1
            }
        }

        if let windowTarget, !windowTarget.isEmpty { appTarget = "\(appTarget ?? "")@\(windowTarget)" }

        // Run by launchd as root (registered by MirrorUse.app): the root-owned audit log.
        if args.first == "audit-helper" { AuditHelper.runServer() }

        // Double-clicking MirrorUse.app (no arguments) starts the daemon and opens its window.
        let launchedByPerson = args.isEmpty && Bundle.main.bundlePath.hasSuffix(".app")
        if launchedByPerson { args = ["daemon"] }

        guard let cmd = args.first else {
            printUsage()
            exit(0)
        }
        let rest = Array(args.dropFirst())

        if cmd == "-h" || cmd == "--help" || cmd == "help" {
            printUsage()
            exit(0)
        }
        if cmd == "-v" || cmd == "--version" || cmd == "version" {
            print("iphone-mirror-use \(MirrorUseVersion.current) (build \(MirrorUseVersion.buildStamp))")
            exit(0)
        }
        if cmd == "skill" {
            print(SkillGuide.text)
            exit(0)
        }

        // Daemon server mode: run AppKit's NSApplication.run() directly on the bare OS main thread
        // (never inside `MainActor.run`, which would deadlock Swift concurrency / DispatchQueue.main!).
        if cmd == "daemon" {
            let app = NSApplication.shared
            app.setActivationPolicy(Presence.current == .menuBarOnly ? .accessory : .regular)

            let ui = DaemonUIController(socketPath: socketPath)
            app.delegate = ui
            MirrorEngine.showWindowHandler = { ui.showWindowQuietly() }
            MainActor.assumeIsolated {
                ui.start(showWindow: launchedByPerson)
            }
            // Every request is recorded before and after it runs. A tampered log, or a pause that was in
            // effect when the daemon last stopped, makes it start paused.
            // One daemon at a time: two would interleave the audit log's chain (and fight over the glow).
            let lockPath = AuditLog.defaultDirectory.deletingLastPathComponent().appendingPathComponent("daemon.lock").path
            try? FileManager.default.createDirectory(atPath: (lockPath as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            let lockFD = Darwin.open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
                fputs("[mirror-use daemon] another MirrorUse daemon is already running; exiting.\n", stderr)
                exit(3)
            }
            // The administrator helper keeps a second, root-owned copy no user-level program can delete, and
            // is the authority on whether MirrorUse is paused. It runs as root, so it is registered only when
            // this copy is installed where nothing running as the person can change it.
            let install = InstallTrust.evaluateCurrent()
            AuditHelper.setUp(install: install)
            let authority = AuditHelperClient.shared.authority()
            let exePath = InstallTrust.currentExecutablePath
            let binaryHash = InstallTrust.sha256(ofFile: exePath)
            let audit = AuditLog(onAppend: { AuditHelperClient.shared.send($0) },
                                 priorTraceProbe: { AuditLog.unifiedLogTrace() })
            audit.onWriteFailure = { message in ui.auditWriteFailed(message) }
            let report = audit.open(build: MirrorUseVersion.build, binaryHash: binaryHash, authority: authority)
            if !report.ok {
                fputs("[mirror-use daemon] AUDIT LOG CHECK FAILED: \(report.problems.joined(separator: " "))\n", stderr)
            }
            let engine = MirrorEngine(modeName: "daemon", activitySink: ui, audit: audit)
            ui.engine = engine
            ui.applyStartup(report)
            VisionOCR.prewarm()

            // A replaced executable (new build, update, or anything else) is not run automatically: MirrorUse
            // pauses, says so, and switches to the new build only after the person resumes with Touch ID or
            // their password. (A replaced copy started some other way is caught by the binary check in
            // `AuditLog.open` and starts paused.)
            let watcher = BinaryWatcher()
            let reloadTimer = Timer(timeInterval: 3, repeats: true) { _ in
                guard watcher.changed(), !ui.binaryReplacementPending else { return }
                let newHash = InstallTrust.sha256(ofFile: exePath)
                guard newHash != binaryHash else { watcher.acceptCurrent(); return }
                let newBuild = InstallTrust.buildStamp(ofBundle: InstallTrust.currentBundle) ?? "unknown build"
                fputs("[mirror-use daemon] executable replaced (\(MirrorUseVersion.build) → \(newBuild)); pausing until the person resumes\n", stderr)
                ui.binaryReplaced(oldBuild: MirrorUseVersion.build, newBuild: newBuild, newHash: newHash)
            }
            RunLoop.main.add(reloadTimer, forMode: .common)

            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try SocketTransport.runServer(socketPath: socketPath, engine: engine)
                } catch {
                    fputs("ERROR: \(readableError(error))\n", stderr)
                    exit(1)
                }
            }
            app.run()
            exit(0)
        }

        if cmd == "daemon-start" {
            do {
                try SocketTransport.launchDaemonBundle(socketPath: socketPath)
                print("{\"ok\":true,\"socket\":\"\(socketPath)\"}")
                exit(0)
            } catch {
                fputs("ERROR: \(readableError(error))\n", stderr)
                exit(1)
            }
        }

        if cmd == "hud-demo" {
            let loops = rest.firstIndex(of: "--loops").flatMap { idx in
                idx + 1 < rest.count ? Int(rest[idx + 1]) : nil
            } ?? 1
            let theme = rest.firstIndex(of: "--theme").flatMap { idx in
                idx + 1 < rest.count ? GlowTheme.named(rest[idx + 1]) : nil
            } ?? GlowTheme.current
            let screenName = rest.firstIndex(of: "--screen").flatMap { idx in idx + 1 < rest.count ? rest[idx + 1] : nil }
            HUDDemo.run(capturable: rest.contains("--capturable"), loops: loops, theme: theme, screenName: screenName)
            exit(0)
        }

        if cmd == "daemon-stop" {
            if let resp = try? SocketTransport.send(DaemonRequest(method: "shutdown"), socketPath: socketPath, autoStart: false), resp.ok {
                print("{\"ok\":true,\"stopped\":true}")
            } else {
                print("{\"ok\":true,\"stopped\":false,\"note\":\"daemon was not running\"}")
            }
            exit(0)
        }

        let executor = CommandExecutor(socketPath: socketPath)
        let capturedAppTarget = appTarget
        let capturedSocketPath = socketPath

        Task {
            if cmd == "mcp" {
                let server = MCPServer(executor: executor)
                await server.run()
                exit(0)
            }

            do {
                try await runCLI(cmd: cmd, args: rest, appTarget: capturedAppTarget, executor: executor, socketPath: capturedSocketPath)
                exit(0)
            } catch {
                let errObj: [String: Any] = ["ok": false, "error": readableError(error)]
                if let data = try? JSONSerialization.data(withJSONObject: errObj),
                   let str = String(data: data, encoding: .utf8) {
                    fputs("\(str)\n", stderr)
                } else {
                    fputs("ERROR: \(readableError(error))\n", stderr)
                }
                exit(1)
            }
        }
        dispatchMain()
    }

    static func runCLI(cmd: String, args: [String], appTarget: String?, executor: CommandExecutor, socketPath: String) async throws {
        let decoder = JSONDecoder()

        switch cmd {
        case "hud":
            let resp = try SocketTransport.send(DaemonRequest(method: "hud_state"), socketPath: socketPath, autoStart: true)
            if resp.ok, let data = resp.resultJSON {
                printPrettyData(data)
            } else {
                throw MirrorUseError.transportError(resp.error ?? "Failed to read HUD state.")
            }

        case "audit":
            // Verified by the daemon (only it can read the log's key). `--tail N` shows the last N entries.
            var tail = 20
            if let i = args.firstIndex(of: "--tail"), i + 1 < args.count, let n = Int(args[i + 1]) { tail = n }
            if args.contains("--admin") {
                // Read straight from the root-only files (no daemon involved): needs sudo.
                try AuditHelper.requireTrustedReader(uid: geteuid(), trusted: InstallTrust.evaluateCurrent().trusted)
                let out = try AuditHelper.readAdminLog(tail: tail)
                printPrettyData(try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes]))
                return
            }
            struct AuditParams: Encodable { let tail: Int; let full: Bool }
            let data = try await executor.call(method: "audit", params: AuditParams(tail: tail, full: args.contains("--verify")))
            printPrettyData(data)

        case "pause", "resume":
            if cmd == "resume" {
                fputs("Only the person can resume MirrorUse: click Resume in its menu bar icon or window (Touch ID or password).\n", stderr)
                exit(2)
            }
            let paused = (cmd == "pause")
            let params = try JSONEncoder().encode(PauseStateRequest(paused: paused))
            let resp = try SocketTransport.send(DaemonRequest(method: "set_paused", paramsJSON: params), socketPath: socketPath, autoStart: true)
            if resp.ok, let data = resp.resultJSON {
                printPrettyData(data)
            } else {
                throw MirrorUseError.transportError(resp.error ?? "Failed to update pause state.")
            }

        case "app", "apps":
            let sub = args.first ?? "list"
            let subArgs = Array(args.dropFirst())
            switch sub {
            case "list":
                let data = try await executor.call(method: "apps_list", params: nil as [String: String]?)
                printPrettyData(data)
            case "discover":
                let data = try await executor.call(method: "apps_discover", params: nil as [String: String]?)
                printPrettyData(data)
            case "add":
                let pos = positionalArgs(subArgs)
                guard let id = pos.first else {
                    throw MirrorUseError.invalidArgument("Usage: mirror-use app add <id> --name <DisplayName> --bundle <bundleId> [--kind ios_on_mac|macos_app] [--scroll auto|background|micro_burst] [--alias a,b]")
                }
                let name = flagValue(subArgs, "--name") ?? id
                let aliases = flagValue(subArgs, "--alias").map { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }
                let kind = flagValue(subArgs, "--kind").flatMap { AppTargetKind(rawValue: $0) }
                let scroll = flagValue(subArgs, "--scroll").flatMap { AppScrollMode(rawValue: $0) }
                let req = AppAddRequest(
                    id: id,
                    name: name,
                    aliases: aliases,
                    bundleId: flagValue(subArgs, "--bundle"),
                    processNames: [name],
                    windowOwnerNames: [name],
                    kind: kind,
                    scrollMode: scroll,
                    defaultPackId: flagValue(subArgs, "--pack")
                )
                let data = try await executor.call(method: "apps_add", params: req)
                printPrettyData(data)
            case "remove", "rm":
                guard let id = positionalArgs(subArgs).first else {
                    throw MirrorUseError.invalidArgument("Usage: mirror-use app remove <id>")
                }
                let data = try await executor.call(method: "apps_remove", params: AppRemoveRequest(id: id))
                printPrettyData(data)
            default:
                throw MirrorUseError.invalidArgument("Usage: mirror-use app <list|discover|add|remove>")
            }

        case "window":
            _ = try SocketTransport.send(DaemonRequest(method: "show_window"), socketPath: socketPath, autoStart: true)
            print("{\"ok\":true}")

        case "permissions":
            // Always ask the MirrorUse.app daemon (not this process): the grant belongs to the app.
            let resp = try SocketTransport.send(DaemonRequest(method: "request_permissions"), socketPath: socketPath, autoStart: true)
            if let d = resp.resultJSON { printPrettyData(d) }
            print("Turn on MirrorUse in System Settings → Privacy & Security → Accessibility and → Screen & System Audio Recording.")
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }

        case "doctor":
            let appInstalled = FileManager.default.fileExists(atPath: SocketTransport.defaultAppBundlePath)
            let daemonAlive = SocketTransport.isDaemonAlive(socketPath: socketPath)
            // `health` works while paused; `status` (app and screen details) doesn't.
            let healthData = try await executor.call(method: "health", params: nil as [String: String]?)
            let health = (try? JSONSerialization.jsonObject(with: healthData) as? [String: Any]) ?? [:]
            let perms = health["permissions"] as? [String: Bool] ?? [:]
            let paused = health["paused"] as? Bool ?? false
            print("iphone-mirror-use doctor (v\(MirrorUseVersion.current), build \(MirrorUseVersion.buildStamp))")
            print("  Host app bundle : \(SocketTransport.defaultAppBundlePath) [\(appInstalled ? "installed" : "missing - run ./scripts/build-app.sh")]")
            print("  Daemon socket   : \(socketPath) [\(daemonAlive ? "running" : "stopped")]")
            print("  Daemon build    : \(health["build"] as? String ?? "unknown")")
            print("  Apps registry   : \(AppRegistry.configURL.path) [\(AppRegistry.load().apps.count) apps]")
            print("  Execution mode  : \(health["mode"] as? String ?? "unknown")")
            print("  Accessibility   : \(perms["accessibility"] == true ? "GRANTED" : "MISSING")")
            print("  PostEvent       : \(perms["postEvent"] == true ? "GRANTED" : "MISSING")")
            print("  Screen Recording: \(perms["screenRecording"] == true ? "GRANTED" : "MISSING")")
            // Asked through the daemon: it is the process registered with launchd.
            if daemonAlive,
               let data = try? await executor.call(method: "audit", params: ["tail": 1]),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let admin = obj["adminProtectedLog"] as? [String: Any]
                let adminState = admin?["status"] as? String ?? "unknown"
                print("  Audit log       : \(obj["ok"] as? Bool == true ? "verified" : "CHECK FAILED") (\(obj["entries"] ?? 0) entries)")
                if let install = admin?["install"] as? String { print("  Install location: \(install)") }
                if let signing = admin?["signing"] as? String { print("  Code signing    : \(signing)") }
                if admin?["installTrusted"] as? Bool == false {
                    print("  Admin audit log : OFF (install location is user-writable, so the root helper isn't registered)")
                } else {
                    print("  Admin audit log : \(adminState == "enabled" ? "protected (root-owned, can't be deleted)" : "OFF (\(adminState))")")
                }
                if obj["paused"] as? Bool == true { print("  Paused          : yes (only the person can resume, from the menu bar or window)") }
                if let advice = admin?["advice"] as? String { print("  Hint            : \(advice)") }
            }
            if paused {
                print("  Target app      : not shown while MirrorUse is paused (only the person can resume it)")
            } else {
                let data = try await executor.call(method: "status", params: StatusRequest(app: appTarget))
                let status = try decoder.decode(StatusResponse.self, from: data)
                print("  Target app      : \(status.appName) (\(status.appId)) -> \(status.running ? "running" : "NOT RUNNING") (state=\(status.screenState.rawValue))")
                if let win = status.window {
                    print("  Window          : id=\(win.windowID) pid=\(win.pid) frame=(\(Int(win.frame.x)),\(Int(win.frame.y)) \(Int(win.frame.width))x\(Int(win.frame.height))) scale=\(win.backingScale) frontmost=\(win.isFrontmost)")
                }
                if let hint = status.stateHint {
                    print("  Hint            : \(hint)")
                }
            }

        case "status":
            let data = try await executor.call(method: "status", params: StatusRequest(app: appTarget))
            printPrettyData(data)

        case "snapshot":
            let opts = SnapshotOptions(
                app: appTarget,
                fast: hasFlag(args, "--fast"),
                withScreenshot: flagValue(args, "--with-screenshot") != nil || hasFlag(args, "--with-screenshot"),
                annotate: !hasFlag(args, "--no-annotate"),
                grid: hasFlag(args, "--grid"),
                scale: doubleFlag(args, "--scale") ?? 1.0,
                format: flagValue(args, "--format") ?? "jpeg",
                quality: doubleFlag(args, "--quality") ?? 0.78,
                outPath: flagValue(args, "--with-screenshot") ?? flagValue(args, "--out"),
                includeBase64: hasFlag(args, "--base64")
            )
            let data = try await executor.call(method: "snapshot", params: { var o = opts; o.ocr = hasFlag(args, "--ocr") ? true : nil; return o }())
            if hasFlag(args, "--json") {
                printPrettyData(data)
            } else {
                let snap = try decoder.decode(SnapshotResult.self, from: data)
                print(snap.text)
                if let saved = snap.screenshot?.outPath {
                    print("(screenshot saved: \(saved) | \(snap.elapsedMs)ms)")
                } else {
                    print("(elapsed: \(snap.elapsedMs)ms)")
                }
            }

        case "screenshot":
            let crop = flagValue(args, "--crop").flatMap { parseDoubleCSV($0) }
            let outPath = flagValue(args, "--out") ?? flagValue(args, "-o")
            let opts = ScreenshotOptions(
                app: appTarget,
                scale: doubleFlag(args, "--scale") ?? 1.0,
                format: flagValue(args, "--format") ?? (outPath?.hasSuffix(".png") == true ? "png" : "jpeg"),
                quality: doubleFlag(args, "--quality") ?? 0.78,
                crop: crop,
                grid: hasFlag(args, "--grid"),
                gridStep: intFlag(args, "--grid-step") ?? 50,
                annotate: hasFlag(args, "--annotate"),
                outPath: outPath,
                includeBase64: hasFlag(args, "--base64") || outPath == nil,
                detectState: hasFlag(args, "--detect-state")
            )
            let data = try await executor.call(method: "screenshot", params: opts)
            printPrettyData(data)

        case "ocr":
            let req = OCRRequest(
                app: appTarget,
                query: flagValue(args, "--query") ?? positionalArgs(args).first,
                caseSensitive: hasFlag(args, "--case-sensitive"),
                fast: hasFlag(args, "--fast"),
                crop: flagValue(args, "--crop").flatMap { parseDoubleCSV($0) }
            )
            let data = try await executor.call(method: "ocr", params: req)
            printPrettyData(data)

        case "click", "long-press":
            let pos = positionalArgs(args)
            var target = flagValue(args, "--target")
            var x: Double? = doubleFlag(args, "--x")
            var y: Double? = doubleFlag(args, "--y")
            if target == nil && x == nil {
                if pos.count == 1 {
                    target = pos[0]
                } else if pos.count >= 2, let px = Double(pos[0]), let py = Double(pos[1]) {
                    x = px; y = py
                }
            }
            let req = ClickRequest(
                app: appTarget,
                target: target,
                occurrence: intFlag(args, "--occurrence") ?? 0,
                x: x,
                y: y,
                normalized: hasFlag(args, "--normalized"),
                clicks: intFlag(args, "--clicks") ?? 1,
                button: flagValue(args, "--button") ?? "left",
                holdMs: intFlag(args, "--hold-ms") ?? (cmd == "long-press" ? 600 : 40),
                waitAfterMs: intFlag(args, "--wait-ms") ?? 0,
                settle: hasFlag(args, "--settle"),
                observe: parseObserveFlag(args)
            )
            var fgReq = req
            if hasFlag(args, "--foreground") { fgReq.foreground = true }
            let data = try await executor.call(method: "click", params: fgReq)
            printPrettyData(data)

        case "fill":
            let pos = positionalArgs(args)
            let target = flagValue(args, "--target") ?? (pos.count >= 2 ? pos[0] : nil)
            let text = flagValue(args, "--text") ?? (pos.count >= 2 ? pos[1] : pos.first)
            guard let text = text else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use fill --target <@ref|text=...> --text <text> [--clear] [--enter]")
            }
            let req = FillRequest(
                app: appTarget, target: target, occurrence: intFlag(args, "--occurrence") ?? 0,
                x: doubleFlag(args, "--x"), y: doubleFlag(args, "--y"), normalized: hasFlag(args, "--normalized"),
                text: text, clearFirst: hasFlag(args, "--clear"), pressEnter: hasFlag(args, "--enter"),
                focusDelayMs: intFlag(args, "--focus-delay-ms") ?? 220, charDelayMs: intFlag(args, "--char-delay-ms") ?? 16,
                waitAfterMs: intFlag(args, "--wait-ms") ?? 0, settle: hasFlag(args, "--settle"),
                observe: parseObserveFlag(args), inputMode: try parseInputModeFlag(args)
            )
            let data = try await executor.call(method: "fill", params: req)
            printPrettyData(data)

        case "type":
            let pos = positionalArgs(args)
            guard let text = flagValue(args, "--text") ?? pos.first else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use type <text> [--clear] [--enter] [--paste|--keys|--input-mode auto|keys|paste]")
            }
            let req = TypeRequest(
                app: appTarget, text: text, pressEnter: hasFlag(args, "--enter"), clearFirst: hasFlag(args, "--clear"),
                charDelayMs: intFlag(args, "--char-delay-ms") ?? 16, waitAfterMs: intFlag(args, "--wait-ms") ?? 0,
                settle: hasFlag(args, "--settle"), observe: parseObserveFlag(args), inputMode: try parseInputModeFlag(args)
            )
            let data = try await executor.call(method: "type", params: req)
            printPrettyData(data)

        case "clipboard":
            try await runClipboardCLI(args: args, appTarget: appTarget, executor: executor)

        case "key":
            let pos = positionalArgs(args)
            guard let key = pos.first else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use key <home|app_switcher|spotlight|return|delete|cmd+a> [--repeat N]")
            }
            let req = KeyRequest(
                app: appTarget,
                key: key,
                repeatCount: intFlag(args, "--repeat") ?? 1,
                waitAfterMs: intFlag(args, "--wait-ms") ?? 0,
                settle: hasFlag(args, "--settle"),
                observe: parseObserveFlag(args)
            )
            var fgReq = req
            if hasFlag(args, "--foreground") { fgReq.foreground = true }
            let data = try await executor.call(method: "key", params: fgReq)
            printPrettyData(data)

        case "menu":
            let pos = positionalArgs(args)
            guard let path = flagValue(args, "--path") ?? (pos.isEmpty ? nil : pos.joined(separator: " ")) else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use --app <mac app> [--window <title>] menu \"Product > Build\"")
            }
            let req = MenuRequest(app: appTarget, path: path, waitAfterMs: intFlag(args, "--wait-ms"),
                                  settle: hasFlag(args, "--settle"), observe: parseObserveFlag(args))
            var fgReq = req
            if hasFlag(args, "--foreground") { fgReq.foreground = true }
            let data = try await executor.call(method: "menu", params: fgReq)
            printPrettyData(data)

        case "scroll":
            let pos = positionalArgs(args)
            let dir = flagValue(args, "--dir") ?? pos.first
            let delta = intFlag(args, "--delta") ?? 45
            let allowFallback: Bool? = hasFlag(args, "--no-focus-fallback")
                ? false
                : (hasFlag(args, "--focus-fallback") ? true : nil)
            let req = ScrollRequest(
                app: appTarget,
                x: doubleFlag(args, "--x"),
                y: doubleFlag(args, "--y"),
                normalized: hasFlag(args, "--normalized"),
                direction: dir,
                deltaX: intFlag(args, "--dx") ?? 0,
                deltaY: intFlag(args, "--dy") ?? -abs(delta),
                steps: intFlag(args, "--steps") ?? 8,
                stepDelayMs: intFlag(args, "--step-delay-ms") ?? 14,
                usePhase: hasFlag(args, "--phase"),
                allowFocusFallback: allowFallback,
                waitAfterMs: intFlag(args, "--wait-ms") ?? 0,
                settle: hasFlag(args, "--settle"),
                observe: parseObserveFlag(args)
            )
            let data = try await executor.call(method: "scroll", params: req)
            printPrettyData(data)

        case "swipe":
            let pos = positionalArgs(args)
            guard pos.count >= 4,
                  let x1 = Double(pos[0]), let y1 = Double(pos[1]),
                  let x2 = Double(pos[2]), let y2 = Double(pos[3]) else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use swipe <x1> <y1> <x2> <y2> [--duration-ms 320] [--steps 20]")
            }
            let req = SwipeRequest(
                app: appTarget,
                x1: x1, y1: y1, x2: x2, y2: y2,
                normalized: hasFlag(args, "--normalized"),
                durationMs: intFlag(args, "--duration-ms") ?? 320,
                steps: intFlag(args, "--steps") ?? 20,
                waitAfterMs: intFlag(args, "--wait-ms") ?? 0,
                settle: hasFlag(args, "--settle"),
                observe: parseObserveFlag(args)
            )
            let data = try await executor.call(method: "swipe", params: req)
            printPrettyData(data)

        case "click-text":
            let pos = positionalArgs(args)
            guard let query = pos.first else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use click-text <query> [--exact] [--occurrence N]")
            }
            let req = ClickTextRequest(
                app: appTarget,
                query: query,
                exact: hasFlag(args, "--exact"),
                occurrence: intFlag(args, "--occurrence") ?? 0,
                clicks: intFlag(args, "--clicks") ?? 1,
                holdMs: intFlag(args, "--hold-ms") ?? 40,
                waitAfterMs: intFlag(args, "--wait-ms") ?? 0,
                settle: hasFlag(args, "--settle"),
                observe: parseObserveFlag(args)
            )
            let data = try await executor.call(method: "click_text", params: req)
            printPrettyData(data)

        case "wait-text":
            let pos = positionalArgs(args)
            guard let query = pos.first else {
                throw MirrorUseError.invalidArgument("Usage: mirror-use wait-text <query> [--disappear] [--timeout-ms 10000]")
            }
            let req = WaitTextRequest(
                app: appTarget,
                query: query,
                disappear: hasFlag(args, "--disappear"),
                timeoutMs: intFlag(args, "--timeout-ms") ?? 10_000,
                pollIntervalMs: intFlag(args, "--poll-ms") ?? 350,
                observe: parseObserveFlag(args, default: .snapshot)
            )
            let data = try await executor.call(method: "wait_text", params: req)
            printPrettyData(data)

        case "wait-change":
            let req = WaitChangeRequest(
                app: appTarget,
                timeoutMs: intFlag(args, "--timeout-ms") ?? 4_000,
                stableMs: intFlag(args, "--stable-ms") ?? 250,
                changeThreshold: doubleFlag(args, "--threshold") ?? 0.012,
                observe: parseObserveFlag(args, default: .snapshot)
            )
            let data = try await executor.call(method: "wait_change", params: req)
            printPrettyData(data)

        case "batch":
            let jsonText: String
            if let inline = flagValue(args, "--json") {
                jsonText = inline
            } else {
                let stdinData = FileHandle.standardInput.readDataToEndOfFile()
                guard let s = String(data: stdinData, encoding: .utf8), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw MirrorUseError.invalidArgument("Usage: mirror-use batch --json '<BatchRequest JSON>' (or pipe JSON via stdin)")
                }
                jsonText = s
            }
            var req = try decoder.decode(BatchRequest.self, from: Data(jsonText.utf8))
            if req.app == nil { req.app = appTarget }
            let data = try await executor.call(method: "batch", params: req)
            printPrettyData(data)

        case "pack":
            let sub = args.first ?? "list"
            let subArgs = Array(args.dropFirst())
            switch sub {
            case "list":
                let req = PackListRequest(app: appTarget, matchCurrentScreen: hasFlag(subArgs, "--match"))
                let data = try await executor.call(method: "pack_list", params: req)
                printPrettyData(data)
            case "get":
                guard let id = positionalArgs(subArgs).first else {
                    throw MirrorUseError.invalidArgument("Usage: mirror-use pack get <pack-id>")
                }
                let data = try await executor.call(method: "pack_get", params: PackGetRequest(id: id))
                printPrettyData(data)
            case "run":
                let pos = positionalArgs(subArgs)
                guard pos.count >= 2 else {
                    throw MirrorUseError.invalidArgument("Usage: mirror-use pack run <pack-id> <recipe-id> [--param key=val ...]")
                }
                var params: [String: String] = [:]
                var idx = 0
                while idx < subArgs.count {
                    if subArgs[idx] == "--param", idx + 1 < subArgs.count {
                        let kv = subArgs[idx + 1]
                        if let eq = kv.firstIndex(of: "=") {
                            params[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
                        }
                        idx += 2
                    } else {
                        idx += 1
                    }
                }
                let req = PackRunRequest(
                    app: appTarget,
                    packId: pos[0],
                    recipeId: pos[1],
                    params: params,
                    settleAfter: !hasFlag(subArgs, "--no-settle"),
                    observe: flagValue(subArgs, "--observe").flatMap { ObserveMode(rawValue: $0.lowercased()) }
                )
                let data = try await executor.call(method: "pack_run", params: req)
                printPrettyData(data)
            case "learn":
                let pos = positionalArgs(subArgs)
                guard pos.count >= 2 else {
                    throw MirrorUseError.invalidArgument("Usage: mirror-use pack learn <pack-id> \"<tip>\" [--hint <keyword>]")
                }
                let hint = flagValue(subArgs, "--hint")
                let req = PackSaveRequest(
                    id: pos[0],
                    addAppHints: hint.map { [$0] },
                    addTips: [pos[1]]
                )
                let data = try await executor.call(method: "pack_save", params: req)
                printPrettyData(data)
            case "save":
                let jsonText: String
                if let inline = flagValue(subArgs, "--json") {
                    jsonText = inline
                } else if let filePath = flagValue(subArgs, "--file") {
                    jsonText = try String(contentsOfFile: (filePath as NSString).expandingTildeInPath, encoding: .utf8)
                } else {
                    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
                    jsonText = String(data: stdinData, encoding: .utf8) ?? ""
                }
                let req = try decoder.decode(PackSaveRequest.self, from: Data(jsonText.utf8))
                let data = try await executor.call(method: "pack_save", params: req)
                printPrettyData(data)
            default:
                throw MirrorUseError.invalidArgument("Usage: mirror-use pack <list|get|run|learn|save>")
            }

        default:
            throw MirrorUseError.invalidArgument("Unknown command '\(cmd)'. Run 'mirror-use --help'.")
        }
    }

    // MARK: - Helpers

    private static let valueFlags: Set<String> = [
        "--out", "-o", "--scale", "--format", "--quality", "--crop", "--grid-step",
        "--query", "--target", "--occurrence", "--clicks", "--button", "--hold-ms",
        "--wait-ms", "--observe", "--text", "--x", "--y", "--focus-delay-ms",
        "--char-delay-ms", "--repeat", "--dir", "--delta", "--dx", "--dy",
        "--steps", "--step-delay-ms", "--duration-ms", "--timeout-ms", "--poll-ms",
        "--stable-ms", "--threshold", "--json", "--with-screenshot", "--param", "--hint", "--file",
        "--name", "--bundle", "--kind", "--scroll", "--alias", "--pack", "--path", "--input-mode", "--slot",
    ]

    static func hasFlag(_ args: [String], _ flag: String) -> Bool { args.contains(flag) }

    static func flagValue(_ args: [String], _ flag: String) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        let next = args[idx + 1]
        if next.hasPrefix("--") && flag == "--with-screenshot" { return nil }
        return next
    }

    static func intFlag(_ args: [String], _ flag: String) -> Int? { flagValue(args, flag).flatMap(Int.init) }
    static func doubleFlag(_ args: [String], _ flag: String) -> Double? { flagValue(args, flag).flatMap(Double.init) }
    static func positionalArgs(_ args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if valueFlags.contains(a) {
                i += 2
            } else if a.hasPrefix("--") {
                i += 1
            } else {
                out.append(a)
                i += 1
            }
        }
        return out
    }

    private static func parseDoubleCSV(_ s: String) -> [Double]? {
        let vals = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return vals.count == 4 ? vals : nil
    }

    static func parseObserveFlag(_ args: [String], default def: ObserveMode = .none) -> ObserveMode {
        guard let raw = flagValue(args, "--observe")?.lowercased(),
              let mode = ObserveMode(rawValue: raw) else { return def }
        return mode
    }

    /// `--json` on its own asks for the full receipt; `--json '{...}'` is batch's inline input.
    static var wantsFullJSON: Bool {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--json") else { return false }
        let next = i + 1 < a.count ? a[i + 1].trimmingCharacters(in: .whitespaces) : ""
        return !(next.hasPrefix("{") || next.hasPrefix("["))
    }

    static func printPrettyData(_ data: Data) {
        // An action that came back with a snapshot: print a one-line receipt and the snapshot's text map
        // instead of every node twice (agents read the text; `--json` gives the full structure).
        if !wantsFullJSON, let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           (dict["snapshot"] as? [String: Any])?["text"] is String || (dict["action"] is String && dict["deliveryMethod"] != nil) || dict["receipts"] is [Any] {
            let text = (dict["snapshot"] as? [String: Any])?["text"] as? String
            var head: [String] = []
            for key in ["ok", "action", "completed", "total", "elapsedMs", "focusStolen", "cursorMoved", "deliveryMethod"] {
                guard let v = dict[key] else { continue }
                if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                    head.append("\(key)=\(n.boolValue)")
                } else {
                    head.append("\(key)=\(v)")
                }
            }
            print(head.joined(separator: " "))
            if let detail = dict["detail"] as? String { print("detail: \(detail)") }
            if let warning = dict["warning"] as? String { print("WARNING: \(warning)") }
            if let steps = dict["receipts"] as? [[String: Any]] {
                for (i, r) in steps.enumerated() {
                    if let w = r["warning"] as? String { print("WARNING (step \(i + 1)): \(w)") }
                }
            }
            if let path = (dict["screenshot"] as? [String: Any])?["outPath"] as? String { print("screenshot: \(path)") }
            if let text {
                print("")
                print(text)
            }
            return
        }
        if let obj = try? JSONSerialization.jsonObject(with: data),
           let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: pretty, encoding: .utf8) {
            print(str)
        } else if let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    private static func printUsage() {
        print("""
        iphone-mirror-use v\(MirrorUseVersion.current) (build \(MirrorUseVersion.buildStamp)) — operate iPhone (via iPhone Mirroring) and Mac apps in the background for AI agents

        Usage:
          mirror-use mcp                                Start stdio MCP server (Antigravity / Claude Code / Claude Desktop)
          mirror-use skill                              Print compact agent usage guide (ego-lite style)
          mirror-use doctor                             Check MirrorUse.app daemon, permissions, and iPhone Mirroring state
          mirror-use status                             JSON window info, permissions, and screen state
          mirror-use snapshot [--with-screenshot path]  Fast text-first @1..@N snapshot (optional Set-of-Mark image)
                                                        Mac apps read from Accessibility; --ocr adds text recognition
          mirror-use screenshot --out path [options]    Silent background screenshot (--crop, --grid, --annotate, --scale)
          mirror-use click <@ref|text=...|x y>          Background tap / long-press (--hold-ms 600); Mac apps: Accessibility press
          mirror-use fill --target @ref --text "..."    Atomic click + clear (--clear) + input (--paste|--keys) + Enter (--enter)
          mirror-use type "<text>" [--enter] [--clear]  Background text input (--paste|--keys|--input-mode auto|keys|paste)
          mirror-use clipboard set|get|clear|list|paste MirrorUse private staging clipboard + guarded atomic paste (--slot <name>)
          mirror-use key <home|app_switcher|spotlight|return|delete|cmd+a>  (Mac apps: menu shortcuts press the menu item)
          mirror-use menu "Product > Build"             Mac apps: press a menu item for the target window
                                                        --foreground (click/key/menu): bring the app forward
                                                        briefly, for commands that only run in front
          mirror-use scroll <up|down|left|right> [--steps 6] [--delta 40]  (iPhone: errors if the window can't come forward)
          mirror-use swipe <x1> <y1> <x2> <y2> [--duration-ms 320]
          mirror-use ocr [--query "..."]                Apple Vision OCR with logical bounding boxes
          mirror-use wait-text "<query>"                Adaptive wait for text to appear or disappear
          mirror-use wait-change                        Adaptive wait for UI transition to finish settling
          mirror-use batch --json '<JSON>'              Multi-step sequence in one round-trip; only "actions" is required
          mirror-use app list | discover | add | remove Manage registered target apps (~/.config/iphone-mirror-use/apps.json)
          mirror-use pack list [--match]                List installed Experience Packs (auto-match current screen)
          mirror-use pack get <id>                      Inspect a pack's tips, danger zones, and recipes
          mirror-use pack run <id> <recipe> [--param k=v]  Run a parameterized recipe from a pack
          mirror-use pack learn <id> "<tip>"            Save a newly discovered tip into a user pack
          mirror-use pause | hud                        Stop all agents (only the person resumes) or inspect the glow state
          mirror-use audit [--tail N] [--verify]        Check the audit log and show its last entries (--verify re-reads
                                                        every file instead of trusting finished days' checkpoints)
          sudo /Library/Application\\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin [--tail N]      Read the admin (root-only) copy
                                                        (doctor also shows the install location and signing)
          mirror-use daemon-start | daemon-stop         Manage persistent MirrorUse.app background daemon
          mirror-use window                             Open the MirrorUse window (status, permissions, settings)
          mirror-use permissions                        Ask macOS to list MirrorUse.app for Accessibility + Screen Recording
          mirror-use hud-demo [--theme ID] [--screen NAME] Preview the window activity glow on a stand-in window

        Action flags: --settle waits for the screen to settle (and past blank/loading frames);
        --observe snapshot|screenshot|both returns the new screen with the receipt.

        Global options:
          --app, -a <id>      Target app ID or alias from apps.json (default: iphone-mirroring)
          --window <title>    Mac apps with several windows (Xcode): part of the window title, or its id
          --socket <path>     Custom Unix socket path (default /tmp/iphone-mirror-use-<uid>.sock)
          --json              Print the full JSON receipt instead of the short receipt + screen text
          --version           Show version and build (commit + build time)

        First run: ./scripts/build-app.sh (or --system for a root-owned install with the admin audit log),
        grant permissions in the MirrorUse window, then mirror-use doctor.
        A new build pauses agents until the person resumes (Touch ID or password); only the person resumes.
        Agents: read `mirror-use skill` before acting.
        """)
    }
}
