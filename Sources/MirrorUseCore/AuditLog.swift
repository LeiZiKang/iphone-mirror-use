import CryptoKit
import Darwin
import Foundation
import os
import Security

/// One record in the audit log. Written by the daemon only; nothing in it comes from what an agent says
/// about itself (the caller is read from the kernel, the time from the daemon's clock).
public struct AuditEntry: Codable, Sendable {
    public var seq: Int
    public var time: String
    /// request, result, daemon_start, pause, resume, stop_pressed, shutdown, tamper_detected, refused
    public var event: String
    /// Hash of the previous entry ("genesis" for the first one).
    public var prev: String
    public var requestId: String?
    public var method: String?
    public var app: String?
    /// The request parameters, with long strings shortened.
    public var params: String?
    public var caller: CallerIdentity?
    public var ok: Bool?
    public var error: String?
    /// A short summary of the result (action, detail, delivery method).
    public var result: String?
    public var elapsedMs: Int?
    public var daemonPid: Int32
    public var daemonBuild: String
    public var note: String?
}

/// Where the log's secret key and its latest head are kept. The real store is the login Keychain, where
/// the item belongs to MirrorUse.app: any other program reading it makes macOS ask the person.
public protocol AuditKeyStore: Sendable {
    func load(_ account: String) -> Data?
    func save(_ data: Data, _ account: String) -> Bool
}

public struct KeychainAuditKeyStore: AuditKeyStore {
    public let service: String
    public init(service: String = "io.github.leizikang.iphonemirroruse.audit") { self.service = service }

    public func load(_ account: String) -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    public func save(_ data: Data, _ account: String) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return true }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "MirrorUse audit log (\(account))"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

/// Key and head kept as root-only files, for the administrator helper (root needs no Keychain, and no
/// user-level process can read or replace these files).
public struct FileAuditKeyStore: AuditKeyStore {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    public func load(_ account: String) -> Data? {
        try? Data(contentsOf: directory.appendingPathComponent(account))
    }

    public func save(_ data: Data, _ account: String) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(directory.path, 0o700)
        let url = directory.appendingPathComponent(account)
        let tmp = directory.appendingPathComponent(".\(account).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        return rename(tmp.path, url.path) == 0
    }
}

/// For tests.
public final class MemoryAuditKeyStore: AuditKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}
    public func load(_ account: String) -> Data? { lock.lock(); defer { lock.unlock() }; return items[account] }
    public func save(_ data: Data, _ account: String) -> Bool { lock.lock(); items[account] = data; lock.unlock(); return true }
    public func remove(_ account: String) { lock.lock(); items[account] = nil; lock.unlock() }
}

/// Tamper-evident record of everything MirrorUse is asked to do.
///
/// - Every line is `hash<TAB>mac<TAB>json`. `hash` is SHA-256 of the JSON bytes, the JSON names the previous
///   line's hash (`prev`), and `mac` is HMAC-SHA256 of the hash with a random key only MirrorUse.app can read.
///   Editing, inserting or reordering lines breaks the chain; writing a valid new line needs the key.
/// - The latest `seq:hash` is also kept in the Keychain, so deleting or truncating files is caught too.
/// - Files are append-only (`chflags uappnd`) and private (0600 in a 0700 folder).
/// - A compact copy of each entry goes to the macOS unified log, which only an administrator can erase and
///   which records the sending process.
/// - The log is written before an action runs (`request`) and after (`result`), so even an action that
///   crashes the daemon leaves a trace.
public final class AuditLog: @unchecked Sendable {
    public static let subsystem = "io.github.leizikang.iphonemirroruse"

    public struct Report: Codable, Sendable {
        public let ok: Bool
        public let entries: Int
        public let lastSeq: Int
        public let problems: [String]
        public let paused: Bool
        public let directory: String
    }

    public let directory: URL
    private let keyStore: AuditKeyStore
    private let mirrorToUnifiedLog: Bool
    private let appendOnlyFiles: Bool
    private let dirMode: mode_t
    private let fileMode: mode_t
    /// `UF_APPEND` (the owner can clear it) for the user's copy; `SF_APPEND` (only root can clear it, and a
    /// flagged file can't be deleted) for the administrator helper's copy.
    private let appendFlag: UInt32
    /// Called with each entry after it is written (the daemon forwards it to the administrator helper).
    private let onAppend: (@Sendable (AuditEntry) -> Void)?
    private let logger = Logger(subsystem: AuditLog.subsystem, category: "audit")
    private let lock = NSLock()
    private var key: SymmetricKey?
    private var seq = 0
    private var lastHash = "genesis"

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MirrorUse/audit", isDirectory: true)
    }

    public init(directory: URL = AuditLog.defaultDirectory, keyStore: AuditKeyStore = KeychainAuditKeyStore(),
                mirrorToUnifiedLog: Bool = true, appendOnlyFiles: Bool = true,
                dirMode: mode_t = 0o700, fileMode: mode_t = 0o600, appendFlag: UInt32 = UInt32(UF_APPEND),
                onAppend: (@Sendable (AuditEntry) -> Void)? = nil) {
        self.directory = directory
        self.keyStore = keyStore
        self.mirrorToUnifiedLog = mirrorToUnifiedLog
        self.appendOnlyFiles = appendOnlyFiles
        self.dirMode = dirMode
        self.fileMode = fileMode
        self.appendFlag = appendFlag
        self.onAppend = onAppend
    }

    // MARK: - Opening and verification

    /// Verifies the existing log, sets up the key on first use, and records the daemon start. When the
    /// log was tampered with (or the person or an agent had paused MirrorUse before), the returned report
    /// says `paused`: the daemon must start paused, and only the person can resume it.
    @discardableResult
    public func open(build: String, startEvent: String = "daemon_start") -> Report {
        lock.lock()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: Int(dirMode)])
        chmod(directory.path, dirMode)

        var problems: [String] = []
        let hasFiles = !logFiles().isEmpty
        if let k = keyStore.load("hmac-key"), k.count == 32 {
            key = SymmetricKey(data: k)
        } else {
            let fresh = SymmetricKey(size: .bits256)
            key = fresh
            _ = keyStore.save(fresh.withUnsafeBytes { Data($0) }, "hmac-key")
            if hasFiles { problems.append("The log's key is missing from the Keychain, so existing entries can't be checked.") }
        }
        let scan = scanLocked()
        problems += scan.problems
        seq = scan.lastSeq
        lastHash = scan.lastHash
        if let head = keyStore.load("head").flatMap({ String(data: $0, encoding: .utf8) }) {
            if !scan.hashes.contains(head) {
                problems.append("The last entry recorded in the Keychain (\(head.prefix(24))…) is missing from the files: entries were deleted or the files were cut short.")
            }
        } else if hasFiles && problems.isEmpty {
            problems.append("The Keychain has no record of the log's last entry.")
        }
        lock.unlock()

        let paused = scan.paused || !problems.isEmpty
        if !problems.isEmpty {
            append(AuditEntry(seq: 0, time: "", event: "tamper_detected", prev: "", caller: nil, ok: false,
                              error: problems.joined(separator: " "), daemonPid: getpid(), daemonBuild: build,
                              note: "MirrorUse starts paused until the person resumes it."))
        }
        append(AuditEntry(seq: 0, time: "", event: startEvent, prev: "", caller: nil, daemonPid: getpid(),
                          daemonBuild: build, note: paused ? "starting paused" : nil))
        return Report(ok: problems.isEmpty, entries: scan.count, lastSeq: scan.lastSeq, problems: problems,
                      paused: paused, directory: directory.path)
    }

    /// Re-checks the whole log against the key and the Keychain head (for `mirror-use audit --verify`).
    public func verify() -> Report {
        lock.lock(); defer { lock.unlock() }
        let scan = scanLocked()
        var problems = scan.problems
        if let head = keyStore.load("head").flatMap({ String(data: $0, encoding: .utf8) }), !scan.hashes.contains(head) {
            problems.append("The last entry recorded in the Keychain is missing from the files.")
        }
        return Report(ok: problems.isEmpty, entries: scan.count, lastSeq: scan.lastSeq, problems: problems,
                      paused: scan.paused, directory: directory.path)
    }

    private struct Scan {
        var count = 0
        var lastSeq = 0
        var lastHash = "genesis"
        var hashes: Set<String> = []
        var problems: [String] = []
        var paused = false
    }

    private func scanLocked() -> Scan {
        var s = Scan()
        let decoder = JSONDecoder()
        for file in logFiles() {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                s.problems.append("\(file.lastPathComponent) can't be read.")
                continue
            }
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
                let where_ = "\(file.lastPathComponent) line \(n + 1)"
                let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3 else { s.problems.append("\(where_): not an audit entry."); continue }
                let hash = String(parts[0]), mac = String(parts[1]), body = Data(parts[2].utf8)
                if Self.sha256(body) != hash { s.problems.append("\(where_): content was changed (hash mismatch).") }
                if let key, Self.hmac(hash, key) != mac { s.problems.append("\(where_): not written by MirrorUse (signature mismatch).") }
                guard let e = try? decoder.decode(AuditEntry.self, from: body) else {
                    s.problems.append("\(where_): unreadable entry."); continue
                }
                if e.prev != s.lastHash && !(s.count == 0 && e.prev == "genesis") {
                    s.problems.append("\(where_): entry #\(e.seq) doesn't follow #\(s.lastSeq) (lines removed, added or reordered).")
                }
                switch e.event {
                case "pause", "stop_pressed", "tamper_detected": s.paused = true
                case "resume": s.paused = false
                default: break
                }
                s.count += 1
                s.lastSeq = e.seq
                s.lastHash = hash
                s.hashes.insert("\(e.seq):\(hash)")
            }
        }
        if s.problems.count > 20 { s.problems = Array(s.problems.prefix(20)) + ["…and more."] }
        return s
    }

    private func logFiles() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("audit-") && $0.hasSuffix(".log") }.sorted().map { directory.appendingPathComponent($0) }
    }

    // MARK: - Writing

    /// Appends an entry (its `seq`, `time` and `prev` are filled in here) and returns its sequence number.
    @discardableResult
    public func append(_ draft: AuditEntry) -> Int {
        lock.lock(); defer { lock.unlock() }
        if key == nil {
            if let k = keyStore.load("hmac-key"), k.count == 32 { key = SymmetricKey(data: k) }
        }
        var e = draft
        seq += 1
        e.seq = seq
        e.time = Self.timestamp()
        e.prev = lastHash
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let body = try? encoder.encode(e), let key else { return seq }
        let hash = Self.sha256(body)
        let mac = Self.hmac(hash, key)
        var line = Data("\(hash)\t\(mac)\t".utf8)
        line.append(body)
        line.append(0x0A)

        let file = directory.appendingPathComponent("audit-\(Self.day()).log")
        let fd = Darwin.open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, fileMode)
        if fd >= 0 {
            flock(fd, LOCK_EX)
            line.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress, $0.count) }
            fsync(fd)
            flock(fd, LOCK_UN)
            Darwin.close(fd)
            fchmod(fd, fileMode)
            if appendOnlyFiles { chflags(file.path, appendFlag) }
        }
        lastHash = hash
        _ = keyStore.save(Data("\(seq):\(hash)".utf8), "head")
        if mirrorToUnifiedLog {
            let c = e.caller
            let summary = [
                "seq=\(seq)", "event=\(e.event)", e.method.map { "method=\($0)" }, e.app.map { "app=\($0)" },
                c?.agent.map { "agent=\($0)" }, c?.model.map { "model=\($0)" }, c?.effort.map { "effort=\($0)" },
                c?.sessionId.map { "session=\($0)" }, c?.agentPid.map { "agentPid=\($0)" },
                c.map { "peerPid=\($0.peerPid)" }, e.ok.map { "ok=\($0)" }, "hash=\(hash.prefix(16))",
            ].compactMap { $0 }.joined(separator: " ")
            logger.notice("\(summary, privacy: .public)")
        }
        onAppend?(e)
        return seq
    }

    /// The last `count` entries' JSON, oldest first.
    public func tail(_ count: Int) -> [String] {
        lock.lock(); defer { lock.unlock() }
        var out: [String] = []
        for file in logFiles().reversed() {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let bodies = text.split(separator: "\n").compactMap { line -> String? in
                let parts = line.split(separator: "\t", maxSplits: 2)
                return parts.count == 3 ? String(parts[2]) : nil
            }
            out = bodies.suffix(count - out.count) + out
            if out.count >= count { break }
        }
        return out
    }

    // MARK: - Helpers

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hmac(_ hash: String, _ key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(hash.utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    static func timestamp() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f.string(from: Date())
    }

    static func day() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    /// Request parameters for the log: long strings shortened, so a pasted document doesn't bloat it.
    public static func summarize(params: Data?, limit: Int = 500) -> String? {
        guard let params, !params.isEmpty else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: params) else {
            return String(decoding: params.prefix(limit), as: UTF8.self)
        }
        func shorten(_ v: Any) -> Any {
            if let s = v as? String { return s.count > limit ? String(s.prefix(limit)) + "…(\(s.count) chars)" : s }
            if let a = v as? [Any] { return a.prefix(50).map(shorten) }
            if let d = v as? [String: Any] { return d.mapValues(shorten) }
            return v
        }
        guard let data = try? JSONSerialization.data(withJSONObject: shorten(obj), options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// A one-line summary of a result for the log.
    public static func summarize(result: Data?) -> String? {
        guard let result, let obj = try? JSONSerialization.jsonObject(with: result) as? [String: Any] else { return nil }
        var parts: [String] = []
        for k in ["action", "detail", "deliveryMethod", "focusStolen", "cursorMoved", "warning"] {
            if let v = obj[k] { parts.append("\(k)=\(String(describing: v).prefix(200))") }
        }
        if let nodes = obj["nodes"] as? [Any] { parts.append("nodes=\(nodes.count)") }
        if let steps = obj["receipts"] as? [Any] { parts.append("steps=\(steps.count)") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
