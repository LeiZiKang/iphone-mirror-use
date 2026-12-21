import Darwin
import Foundation
import Security

/// Who asked the daemon to do something: a best-effort label, not proof of identity.
///
/// The socket gives the peer's process ID (`LOCAL_PEERPID`); from there we walk up the process tree to the
/// agent that started it and read that process's launch arguments (`--model`, `--effort`, `--resume`) and
/// code signature. The request's own parameters don't feed into it, but a program can still pass itself
/// off: name an executable `codex`, start it with any `--model`, or detach from its parent so no agent shows
/// up in the chain. `agentSigner` helps spot an unsigned or renamed copy; nothing here is checked against
/// an allow list. Treat agent, model and effort as what the caller appears to be.
public struct CallerIdentity: Codable, Sendable, Equatable {
    public struct Process: Codable, Sendable, Equatable {
        public let pid: Int32
        public let name: String
        public let path: String
        /// Start time (Unix seconds), so a reused pid can't be confused with the original process.
        public let started: Double
    }

    /// The process connected to the socket (usually `mirror-use` run by the agent's shell or MCP).
    public let peerPid: Int32
    /// Peer first, then its parents up to (not including) launchd.
    public let chain: [Process]
    /// "claude-code", "codex", "gemini", ... or nil when no known agent is among the ancestors.
    public let agent: String?
    public let agentPid: Int32?
    public let agentStarted: Double?
    public let agentPath: String?
    /// Team ID and signing identifier of the agent's executable, or "unsigned" / "invalid signature".
    public let agentSigner: String?
    public let model: String?
    public let effort: String?
    public let sessionId: String?
    /// Where `sessionId` came from: "agent-args" (strong) or "shell-env" (weaker: set by the agent's
    /// harness when it started the shell, but a command can re-exec that shell with other values).
    public let sessionSource: String?
    /// The desktop app session that hosts the agent, when the host provides one (Claude desktop).
    public let hostSessionId: String?
    /// The nearest app bundle among the ancestors (Claude, Antigravity, Terminal, Cursor, ...).
    public let hostApp: String?
    /// The agent's working directory (its project).
    public let cwd: String?

    /// Short label for the activity list and glow pill: "claude-code · claude-opus-5-5 · high".
    public var label: String {
        var parts = [agent ?? hostApp ?? chain.first?.name ?? "unknown"]
        if let model { parts.append(model) }
        if let effort { parts.append(effort) }
        return parts.joined(separator: " · ")
    }

    public static let unknown = CallerIdentity(
        peerPid: 0, chain: [], agent: nil, agentPid: nil, agentStarted: nil, agentPath: nil, agentSigner: nil,
        model: nil, effort: nil, sessionId: nil, sessionSource: nil, hostSessionId: nil, hostApp: nil, cwd: nil
    )

    /// The daemon itself (its own window, menu bar, and the Stop button).
    public static let person = CallerIdentity(
        peerPid: getpid(), chain: [], agent: "person (MirrorUse window or menu bar)", agentPid: nil, agentStarted: nil,
        agentPath: nil, agentSigner: nil, model: nil, effort: nil, sessionId: nil, sessionSource: nil,
        hostSessionId: nil, hostApp: "MirrorUse", cwd: nil
    )

    // MARK: - Resolution

    /// The identity of whatever is connected to `fd`, a Unix-domain socket accepted by the daemon.
    public static func ofSocketPeer(_ fd: Int32) -> CallerIdentity {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        // SOL_LOCAL = 0, LOCAL_PEERPID = 2 (sys/un.h)
        guard getsockopt(fd, 0, 2, &pid, &len) == 0, pid > 0 else { return .unknown }
        return of(pid: pid)
    }

    public static func of(pid peer: pid_t) -> CallerIdentity {
        var chain: [Process] = []
        var args: [pid_t: ProcArgs] = [:]
        var pid = peer
        while pid > 1, chain.count < 16, let info = bsdInfo(pid) {
            let path = executablePath(pid) ?? ""
            chain.append(Process(pid: pid, name: info.name, path: path, started: info.started))
            args[pid] = procArgs(pid)
            pid = info.ppid
        }

        var agentIndex: Int?
        var agentKind: String?
        for (i, p) in chain.enumerated() {
            if let kind = agentKindOf(path: p.path, argv: args[p.pid]?.argv ?? []) {
                agentIndex = i
                agentKind = kind
                break
            }
        }

        // The app hosting the agent: the nearest app bundle above the agent (the agent's own bundled CLI,
        // like Claude Code's claude.app, doesn't count).
        func hostApp(above index: Int) -> String? {
            chain.dropFirst(index + 1).lazy.compactMap { appBundleName($0.path) }.first { $0 != "MirrorUse" }
        }

        guard let ai = agentIndex, let kind = agentKind else {
            return CallerIdentity(
                peerPid: peer, chain: chain, agent: nil, agentPid: nil, agentStarted: nil, agentPath: nil,
                agentSigner: nil, model: nil, effort: nil, sessionId: nil, sessionSource: nil, hostSessionId: nil,
                hostApp: hostApp(above: 0), cwd: chain.first.flatMap { workingDirectory($0.pid) }
            )
        }
        let agent = chain[ai]
        let argv = args[agent.pid]?.argv ?? []
        let env = args[agent.pid]?.env ?? [:]

        var session = option(argv, ["--resume", "--session-id", "--session"])
        var sessionSource: String? = session == nil ? nil : "agent-args"
        if session == nil, ai > 0 {
            // The shell the agent's harness started (the agent's direct child on our chain).
            let childEnv = args[chain[ai - 1].pid]?.env ?? [:]
            if let s = childEnv["CLAUDE_CODE_SESSION_ID"] ?? childEnv["CODEX_SESSION_ID"] ?? childEnv["GEMINI_SESSION_ID"] {
                session = s
                sessionSource = "shell-env"
            }
        }
        if session == nil, let s = env["CLAUDE_CODE_SESSION_ID"] {
            session = s
            sessionSource = "agent-env"
        }

        return CallerIdentity(
            peerPid: peer,
            chain: chain,
            agent: kind,
            agentPid: agent.pid,
            agentStarted: agent.started,
            agentPath: agent.path,
            agentSigner: signer(pid: agent.pid),
            model: option(argv, ["--model", "-m"]) ?? env["ANTHROPIC_MODEL"],
            effort: option(argv, ["--effort", "--reasoning-effort"]) ?? configValue(argv, "model_reasoning_effort")
                ?? env["CLAUDE_EFFORT"],
            sessionId: session,
            sessionSource: sessionSource,
            hostSessionId: env["CLAUDE_CODE_HOST_SESSION_ID"],
            hostApp: hostApp(above: ai),
            cwd: workingDirectory(agent.pid)
        )
    }

    // MARK: - Agent recognition

    /// Known agent command-line tools: executable names, plus path or package fragments for tools launched
    /// through Node or Python (where the executable is `node` and the tool is argv[1]).
    static let agentPatterns: [(kind: String, names: Set<String>, fragments: [String])] = [
        ("claude-code", ["claude"], ["/claude-code/", "@anthropic-ai/claude-code"]),
        ("codex", ["codex"], ["@openai/codex"]),
        ("gemini", ["gemini"], ["@google/gemini-cli"]),
        ("copilot", ["copilot"], ["@github/copilot"]),
        ("antigravity", ["agy"], []),
        ("kimi", ["kimi"], []),
        ("deepseek-harness", ["dsh"], []),
        ("cursor-agent", ["cursor-agent"], []),
        ("opencode", ["opencode"], []),
        ("aider", ["aider"], []),
        ("goose", ["goose"], []),
    ]

    static func agentKindOf(path: String, argv: [String]) -> String? {
        let lowerPath = path.lowercased()
        let script = argv.count > 1 ? argv[1].lowercased() : ""
        let bases: Set<String> = [
            (lowerPath as NSString).lastPathComponent,
            (script as NSString).lastPathComponent,
        ]
        let isAppMain = lowerPath.contains(".app/contents/macos/")
        for p in agentPatterns {
            let byFragment = p.fragments.contains { lowerPath.contains($0) || script.contains($0) }
            // A desktop app's own executable (Claude.app, Codex.app) is the host, not the agent; its agent
            // runs as a child process. Only a fragment match (e.g. Claude Code's bundled CLI) counts there.
            let byName = !isAppMain && !bases.isDisjoint(with: p.names)
            if byFragment || byName { return p.kind }
        }
        return nil
    }

    /// `--flag=value` or `--flag value`.
    static func option(_ argv: [String], _ names: [String]) -> String? {
        for (i, a) in argv.enumerated() {
            for n in names {
                if a.hasPrefix(n + "=") { return String(a.dropFirst(n.count + 1)) }
                if a == n, i + 1 < argv.count, !argv[i + 1].hasPrefix("-") { return argv[i + 1] }
            }
        }
        return nil
    }

    /// Codex-style `-c key=value`.
    static func configValue(_ argv: [String], _ key: String) -> String? {
        for (i, a) in argv.enumerated() where (a == "-c" || a == "--config") && i + 1 < argv.count {
            let kv = argv[i + 1]
            if kv.hasPrefix(key + "=") { return String(kv.dropFirst(key.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        }
        return nil
    }

    static func appBundleName(_ path: String) -> String? {
        guard let r = path.range(of: ".app/Contents/MacOS/") else { return nil }
        return (String(path[..<r.lowerBound]) as NSString).lastPathComponent
    }

    // MARK: - Process inspection

    struct BSDInfo { let ppid: pid_t; let name: String; let started: Double }

    static func bsdInfo(_ pid: pid_t) -> BSDInfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let name = withUnsafeBytes(of: info.pbi_name) { raw -> String in
            let s = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            return s
        }
        let comm = withUnsafeBytes(of: info.pbi_comm) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
        return BSDInfo(
            ppid: pid_t(info.pbi_ppid),
            name: name.isEmpty ? comm : name,
            started: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
        )
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }

    static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    struct ProcArgs { let argv: [String]; let env: [String: String] }

    /// argv and the environment the process was started with (KERN_PROCARGS2; same-user processes only).
    static func procArgs(_ pid: pid_t) -> ProcArgs? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        let argc = buf.withUnsafeBytes { Int($0.load(as: Int32.self)) }
        var i = 4
        while i < size, buf[i] != 0 { i += 1 } // exec path
        while i < size, buf[i] == 0 { i += 1 } // padding
        var strings: [String] = []
        var start = i
        while i < size {
            if buf[i] == 0 {
                if i > start { strings.append(String(decoding: buf[start..<i], as: UTF8.self)) }
                start = i + 1
            }
            i += 1
        }
        let argv = Array(strings.prefix(argc))
        var env: [String: String] = [:]
        for kv in strings.dropFirst(argc) {
            guard let eq = kv.firstIndex(of: "=") else { continue }
            env[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
        }
        return ProcArgs(argv: argv, env: env)
    }

    /// "TEAMID identifier" for a validly signed process, "unsigned" or "invalid signature" otherwise.
    static func signer(pid: pid_t) -> String {
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return "unknown" }
        if SecCodeCheckValidity(code, [], nil) != errSecSuccess { return "invalid signature" }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return "unknown" }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return "unknown" }
        let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
        let ident = dict[kSecCodeInfoIdentifier as String] as? String
        if team == nil && ident == nil { return "unsigned" }
        return [team ?? "no-team", ident ?? ""].joined(separator: " ")
    }
}
