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
    /// SHA-256 of the executable the daemon runs (on `daemon_start`, and on a `resume` that accepts a new build).
    public var binary: String? = nil
    /// In the administrator helper's copy: the entry's sequence number in the user log it came from.
    public var sourceSeq: Int? = nil
}

/// What the administrator helper says about the pause state when the daemon starts.
public enum AuditAuthority: Sendable {
    /// No helper is installed for this copy (the user log alone decides).
    case none
    /// A helper is expected but didn't answer: start paused.
    case unreachable(String)
    case state(State)

    public struct State: Sendable {
        public var paused: Bool
        public var entries: Int
        /// The user-log sequence number of the last entry the helper received (nil for older entries).
        public var lastSourceSeq: Int?
        public var ok: Bool
        public var problems: [String]
        public init(paused: Bool, entries: Int, lastSourceSeq: Int?, ok: Bool = true, problems: [String] = []) {
            self.paused = paused; self.entries = entries; self.lastSourceSeq = lastSourceSeq
            self.ok = ok; self.problems = problems
        }
    }
}

public enum AuditWriteError: Error, CustomStringConvertible {
    case noKey
    case encode
    case open(path: String, errno: Int32)
    case write(path: String, errno: Int32)
    case head

    public var description: String {
        switch self {
        case .noKey: return "the log's signing key isn't available"
        case .encode: return "the entry couldn't be encoded"
        case let .open(path, e): return "can't open \(path): \(String(cString: strerror(e)))"
        case let .write(path, e): return "can't write \(path): \(String(cString: strerror(e)))"
        case .head: return "can't save the log's latest entry to the Keychain"
        }
    }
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
        /// False when the log was tampered with (see `problems`).
        public let ok: Bool
        public let entries: Int
        public let lastSeq: Int
        public let problems: [String]
        public let paused: Bool
        public let directory: String
        /// Why MirrorUse starts paused other than tampering (a pause in effect, a replaced build, the admin
        /// helper saying so or not answering). Empty when not paused or only `problems` apply.
        public var pauseReasons: [String] = []
        /// "old build → new build" when the executable differs from the one last recorded.
        public var binaryReplaced: String? = nil
        /// User-log sequence number of the last entry in this log that came from a user log (helper copy only).
        public var lastSourceSeq: Int? = nil
        /// How `verify` got there: files read line by line, and finished files taken from checkpoints.
        public var filesRead: Int? = nil
        public var filesFromCheckpoint: Int? = nil
    }

    /// Events after which MirrorUse stays paused until a `resume` (recorded only after the person's
    /// Touch ID or password).
    public static let pausingEvents: Set<String> = [
        "pause", "stop_pressed", "tamper_detected", "binary_replaced", "audit_write_failed", "helper_unreachable",
        "integrity_unconfirmed",
    ]
    public static let resumingEvents: Set<String> = ["resume"]

    /// What a search for an earlier MirrorUse log found.
    public enum PriorTrace: Sendable, Equatable {
        case found(String)
        /// The search finished and found nothing: a first install.
        case none
        /// The search couldn't finish (timeout, error): nothing is known, so MirrorUse starts paused.
        case unknown(String)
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
    /// Called (outside the lock) when an entry couldn't be written; the daemon pauses and alerts.
    public var onWriteFailure: (@Sendable (String) -> Void)?
    /// Looks for traces of an earlier MirrorUse log outside the files and the Keychain (the unified log),
    /// used when both are empty.
    private let priorTraceProbe: (@Sendable () -> PriorTrace)?
    /// Today's file name part (tests replace it to write several days).
    var dayProvider: @Sendable () -> String = { AuditLog.day() }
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
                onAppend: (@Sendable (AuditEntry) -> Void)? = nil,
                priorTraceProbe: (@Sendable () -> PriorTrace)? = nil) {
        self.directory = directory
        self.keyStore = keyStore
        self.mirrorToUnifiedLog = mirrorToUnifiedLog
        self.appendOnlyFiles = appendOnlyFiles
        self.dirMode = dirMode
        self.fileMode = fileMode
        self.appendFlag = appendFlag
        self.onAppend = onAppend
        self.priorTraceProbe = priorTraceProbe
    }

    // MARK: - Opening and verification

    /// Verifies the existing log, sets up the key on first use, and records the daemon start. The returned
    /// report says `paused` when the daemon must start paused (only the person can resume it):
    /// - the log was tampered with (`problems`), including the log files and Keychain items both being gone
    ///   while an earlier MirrorUse left traces elsewhere (the admin helper, the unified log);
    /// - a pause was in effect when the daemon last stopped;
    /// - `authority` (the admin helper) says paused, or is expected and didn't answer;
    /// - `binaryHash` differs from the executable recorded last (MirrorUse was replaced).
    @discardableResult
    public func open(build: String, startEvent: String = "daemon_start", binaryHash: String? = nil,
                     authority: AuditAuthority = .none) -> Report {
        lock.lock()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: Int(dirMode)])
        chmod(directory.path, dirMode)

        var problems: [String] = []
        var reasons: [String] = []
        var unconfirmed: String?
        let hasFiles = !logFiles().isEmpty
        var keyWasMissing = false
        if let k = keyStore.load("hmac-key"), k.count == 32 {
            key = SymmetricKey(data: k)
        } else {
            keyWasMissing = true
            let fresh = SymmetricKey(size: .bits256)
            key = fresh
            if !keyStore.save(fresh.withUnsafeBytes { Data($0) }, "hmac-key") {
                problems.append("The log's key couldn't be saved to the Keychain.")
            }
            if hasFiles { problems.append("The log's key is missing from the Keychain, so existing entries can't be checked.") }
        }
        let scan = scanLocked(full: false)
        problems += scan.problems
        seq = scan.lastSeq
        lastHash = scan.lastHash
        let head = keyStore.load("head").flatMap { String(data: $0, encoding: .utf8) }
        if let head {
            if !scan.hashes.contains(head) {
                problems.append("The last entry recorded in the Keychain (\(head.prefix(24))…) is missing from the files: entries were deleted or the files were cut short.")
            }
        } else if hasFiles && problems.isEmpty {
            problems.append("The Keychain has no record of the log's last entry.")
        }
        if !hasFiles && !keyWasMissing {
            problems.append("The log's key is in the Keychain but the log files are gone: they were deleted.")
        }
        lock.unlock()

        // Compare with the admin helper's copy, which no user-level program can change.
        switch authority {
        case .none:
            // Files and Keychain both empty looks like a first install. Look for traces an earlier MirrorUse
            // left where a user-level program can't erase them, so wiping both isn't a silent reset.
            if !hasFiles && keyWasMissing, let probe = priorTraceProbe {
                switch probe() {
                case let .found(trace):
                    problems.append("The log files and its Keychain items are gone, but MirrorUse ran here before (\(trace)): they were deleted.")
                case let .unknown(why):
                    unconfirmed = "The log files and its Keychain items are missing, and the search for an earlier log didn't finish (\(why)), so this can't be confirmed as a first install."
                case .none:
                    break
                }
            }
        case let .unreachable(why):
            reasons.append("The admin audit helper is installed but didn't answer (\(why)), so the pause state can't be checked.")
        case let .state(state):
            if state.paused { reasons.append("The admin audit log says MirrorUse is paused.") }
            if !state.ok {
                reasons.append("The admin audit log's own check failed: \(state.problems.first ?? "unknown problem").")
            }
            if state.entries > 0 && (!hasFiles || keyWasMissing) {
                problems.append("The admin audit log has \(state.entries) entries, but the user log \(hasFiles ? "lost its key" : "is empty"): it was deleted or reset.")
            } else if let s = state.lastSourceSeq, s > scan.lastSeq {
                problems.append("The admin audit log received entry #\(s), but the user log ends at #\(scan.lastSeq): entries were deleted.")
            }
        }

        var replaced: String?
        if let binaryHash, let last = scan.lastBinary, last != binaryHash {
            replaced = "\(scan.lastBinaryBuild ?? "unknown build") → \(build)"
        }

        if scan.paused { reasons.insert("MirrorUse was paused (\(scan.pausedBy ?? "pause")) and hasn't been resumed.", at: 0) }
        if !problems.isEmpty {
            append(AuditEntry(seq: 0, time: "", event: "tamper_detected", prev: "", caller: nil, ok: false,
                              error: problems.joined(separator: " "), daemonPid: getpid(), daemonBuild: build,
                              note: "MirrorUse starts paused until the person resumes it."))
        }
        if let replaced {
            append(AuditEntry(seq: 0, time: "", event: "binary_replaced", prev: "", caller: nil,
                              daemonPid: getpid(), daemonBuild: build,
                              note: "MirrorUse was replaced (\(replaced)); it stays paused until the person resumes it.",
                              binary: binaryHash))
            reasons.append("MirrorUse was replaced (\(replaced)).")
        }
        if let unconfirmed {
            append(AuditEntry(seq: 0, time: "", event: "integrity_unconfirmed", prev: "", caller: nil, ok: false,
                              daemonPid: getpid(), daemonBuild: build, note: unconfirmed))
            reasons.append(unconfirmed)
        }
        if case .unreachable = authority {
            append(AuditEntry(seq: 0, time: "", event: "helper_unreachable", prev: "", caller: nil, ok: false,
                              daemonPid: getpid(), daemonBuild: build, note: reasons.last))
        }
        let paused = !problems.isEmpty || !reasons.isEmpty
        append(AuditEntry(seq: 0, time: "", event: startEvent, prev: "", caller: nil, daemonPid: getpid(),
                          daemonBuild: build, note: paused ? "starting paused" : nil, binary: binaryHash))
        var report = Report(ok: problems.isEmpty, entries: scan.count, lastSeq: scan.lastSeq, problems: problems,
                            paused: paused, directory: directory.path)
        report.pauseReasons = reasons
        report.binaryReplaced = replaced
        report.lastSourceSeq = scan.lastSourceSeq
        return report
    }

    /// Checks the log against the key and the Keychain head.
    ///
    /// Quick (default): each finished day file that was verified before is taken from its signed checkpoint
    /// when its size and its link to the previous file still match; only the newest file and changed files
    /// are read. Time stays flat as history grows. `full: true` re-reads every line (`mirror-use audit
    /// --verify`): only it notices an older file edited in place without changing its size.
    public func verify(full: Bool = false, saveCheckpoints: Bool = true) -> Report {
        lock.lock(); defer { lock.unlock() }
        if key == nil, let k = keyStore.load("hmac-key"), k.count == 32 { key = SymmetricKey(data: k) }
        let scan = scanLocked(full: full, saveCheckpoints: saveCheckpoints)
        var problems = scan.problems
        if let head = keyStore.load("head").flatMap({ String(data: $0, encoding: .utf8) }), !scan.hashes.contains(head) {
            problems.append("The last entry recorded in the Keychain is missing from the files.")
        }
        var report = Report(ok: problems.isEmpty, entries: scan.count, lastSeq: scan.lastSeq, problems: problems,
                            paused: scan.paused, directory: directory.path)
        report.lastSourceSeq = scan.lastSourceSeq
        report.filesRead = scan.filesRead
        report.filesFromCheckpoint = scan.filesFromCheckpoint
        return report
    }

    /// The chain state after some entries: what a checkpoint keeps for a finished file.
    struct ChainState: Codable, Equatable {
        var count = 0
        var lastSeq = 0
        var lastHash = "genesis"
        var paused = false
        var pausedBy: String?
        var lastBinary: String?
        var lastBinaryBuild: String?
        var lastSourceSeq: Int?
    }

    /// A verified, finished day file.
    struct FileCheckpoint: Codable, Equatable {
        var name: String
        var size: Int
        /// The hash the file's first entry follows (the previous file's last entry).
        var startHash: String
        var end: ChainState
    }

    private struct Scan {
        var state = ChainState()
        var hashes: Set<String> = []
        var problems: [String] = []
        var filesRead = 0
        var filesFromCheckpoint = 0
        var count: Int { state.count }
        var lastSeq: Int { state.lastSeq }
        var lastHash: String { state.lastHash }
        var paused: Bool { state.paused }
        var pausedBy: String? { state.pausedBy }
        var lastBinary: String? { state.lastBinary }
        var lastBinaryBuild: String? { state.lastBinaryBuild }
        var lastSourceSeq: Int? { state.lastSourceSeq }
    }

    private var checkpointURL: URL { directory.appendingPathComponent("checkpoints") }

    /// Checkpoints, if the file is there and signed with the log's key (so a program without the key can't
    /// make a changed file pass as verified).
    private func loadCheckpointsLocked() -> [String: FileCheckpoint] {
        guard let key, let data = try? Data(contentsOf: checkpointURL),
              let nl = data.firstIndex(of: 0x0A) else { return [:] }
        let mac = String(decoding: data[..<nl], as: UTF8.self)
        let body = Data(data[data.index(after: nl)...])
        guard Self.hmac(Self.sha256(body), key) == mac,
              let list = try? JSONDecoder().decode([FileCheckpoint].self, from: body) else { return [:] }
        return Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func saveCheckpointsLocked(_ map: [String: FileCheckpoint]) {
        guard let key else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let body = try? encoder.encode(map.values.sorted { $0.name < $1.name }) else { return }
        var data = Data((Self.hmac(Self.sha256(body), key) + "\n").utf8)
        data.append(body)
        let tmp = directory.appendingPathComponent(".checkpoints.tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data,
                                             attributes: [.posixPermissions: Int(fileMode)]) else { return }
        chmod(tmp.path, fileMode)
        if rename(tmp.path, checkpointURL.path) != 0 { unlink(tmp.path) }
    }

    private func scanLocked(full: Bool, saveCheckpoints: Bool = true) -> Scan {
        var s = Scan()
        let files = logFiles()
        let old = full ? [:] : loadCheckpointsLocked()
        var fresh: [String: FileCheckpoint] = [:]
        for (i, file) in files.enumerated() {
            let name = file.lastPathComponent
            let isLast = i == files.count - 1
            if !isLast, let cp = old[name], cp.startHash == s.state.lastHash,
               let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
               size.intValue == cp.size {
                s.state = cp.end
                s.hashes.insert("\(cp.end.lastSeq):\(cp.end.lastHash)")
                s.filesFromCheckpoint += 1
                fresh[name] = cp
                continue
            }
            guard let data = try? Data(contentsOf: file) else {
                s.problems.append("\(name) can't be read.")
                continue
            }
            s.filesRead += 1
            let startHash = s.state.lastHash
            let problemsBefore = s.problems.count
            scanFile(name, data, &s)
            if !isLast && s.problems.count == problemsBefore {
                fresh[name] = FileCheckpoint(name: name, size: data.count, startHash: startHash, end: s.state)
            }
        }
        if s.problems.count > 20 { s.problems = Array(s.problems.prefix(20)) + ["…and more."] }
        if saveCheckpoints, fresh != old, !fresh.isEmpty || !old.isEmpty { saveCheckpointsLocked(fresh) }
        return s
    }

    private func scanFile(_ name: String, _ data: Data, _ s: inout Scan) {
        let decoder = JSONDecoder()
        let text = String(decoding: data, as: UTF8.self)
        for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
            let where_ = "\(name) line \(n + 1)"
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { s.problems.append("\(where_): not an audit entry."); continue }
            let hash = String(parts[0]), mac = String(parts[1]), body = Data(parts[2].utf8)
            if Self.sha256(body) != hash { s.problems.append("\(where_): content was changed (hash mismatch).") }
            if let key, Self.hmac(hash, key) != mac { s.problems.append("\(where_): not written by MirrorUse (signature mismatch).") }
            guard let e = try? decoder.decode(AuditEntry.self, from: body) else {
                s.problems.append("\(where_): unreadable entry."); continue
            }
            if e.prev != s.state.lastHash && !(s.state.count == 0 && e.prev == "genesis") {
                s.problems.append("\(where_): entry #\(e.seq) doesn't follow #\(s.state.lastSeq) (lines removed, added or reordered).")
            }
            if Self.pausingEvents.contains(e.event) {
                s.state.paused = true
                s.state.pausedBy = e.event
            } else if Self.resumingEvents.contains(e.event) {
                s.state.paused = false
                s.state.pausedBy = nil
            }
            if let b = e.binary, e.event == "daemon_start" || Self.resumingEvents.contains(e.event) {
                s.state.lastBinary = b
                s.state.lastBinaryBuild = e.daemonBuild
            }
            // Only entries forwarded from a user log carry it; the helper's own entries mustn't erase it.
            if let source = e.sourceSeq { s.state.lastSourceSeq = source }
            s.state.count += 1
            s.state.lastSeq = e.seq
            s.state.lastHash = hash
            s.hashes.insert("\(e.seq):\(hash)")
        }
    }

    private func logFiles() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("audit-") && $0.hasSuffix(".log") }.sorted().map { directory.appendingPathComponent($0) }
    }

    // MARK: - Writing

    /// Appends an entry (its `seq`, `time` and `prev` are filled in here) and returns its sequence number,
    /// or nil when it couldn't be written (then `onWriteFailure` is called).
    @discardableResult
    public func append(_ draft: AuditEntry) -> Int? {
        do {
            return try write(draft)
        } catch {
            onWriteFailure?("\(error)")
            return nil
        }
    }

    /// Like `append`, but throws when the entry couldn't be written (the caller must not go ahead with
    /// what it was about to record). `onWriteFailure` is not called.
    @discardableResult
    public func write(_ draft: AuditEntry) throws -> Int {
        lock.lock()
        if key == nil {
            if let k = keyStore.load("hmac-key"), k.count == 32 { key = SymmetricKey(data: k) }
        }
        var e = draft
        e.seq = seq + 1
        e.time = Self.timestamp()
        e.prev = lastHash
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let key else { lock.unlock(); throw AuditWriteError.noKey }
        guard let body = try? encoder.encode(e) else { lock.unlock(); throw AuditWriteError.encode }
        let hash = Self.sha256(body)
        let mac = Self.hmac(hash, key)
        var line = Data("\(hash)\t\(mac)\t".utf8)
        line.append(body)
        line.append(0x0A)

        let file = directory.appendingPathComponent("audit-\(dayProvider()).log")
        let fd = Darwin.open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, fileMode)
        guard fd >= 0 else { let err = errno; lock.unlock(); throw AuditWriteError.open(path: file.path, errno: err) }
        flock(fd, LOCK_EX)
        let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let writeErrno = errno
        let synced = fsync(fd) == 0
        fchmod(fd, fileMode) // before close: on a closed descriptor this does nothing
        flock(fd, LOCK_UN)
        Darwin.close(fd)
        if appendOnlyFiles { chflags(file.path, appendFlag) }
        guard written == line.count, synced else {
            lock.unlock()
            throw AuditWriteError.write(path: file.path, errno: written < 0 ? writeErrno : EIO)
        }
        seq = e.seq
        lastHash = hash
        let headSaved = keyStore.save(Data("\(seq):\(hash)".utf8), "head")
        lock.unlock()
        if mirrorToUnifiedLog {
            let c = e.caller
            let summary = [
                "seq=\(e.seq)", "event=\(e.event)", e.method.map { "method=\($0)" }, e.app.map { "app=\($0)" },
                c?.agent.map { "agent=\($0)" }, c?.model.map { "model=\($0)" }, c?.effort.map { "effort=\($0)" },
                c?.sessionId.map { "session=\($0)" }, c?.agentPid.map { "agentPid=\($0)" },
                c.map { "peerPid=\($0.peerPid)" }, e.ok.map { "ok=\($0)" }, "hash=\(hash.prefix(16))",
            ].compactMap { $0 }.joined(separator: " ")
            logger.notice("\(summary, privacy: .public)")
        }
        onAppend?(e)
        // The entry is in the file, but without the head a later start would report tampering.
        guard headSaved else { throw AuditWriteError.head }
        return e.seq
    }

    /// Searches the unified log (kept by macOS; only an administrator can erase it) for entries an earlier
    /// MirrorUse daemon wrote, within its retention (usually days to a few weeks). A search that times out
    /// or fails is `.unknown`, never `.none`: only a finished search can say there was nothing.
    public static func unifiedLogTrace(days: Int = 30, timeout: TimeInterval = 90) -> PriorTrace {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = ["show", "--style", "ndjson", "--last", "\(days)d", "--predicate",
                          "subsystem == \"\(subsystem)\" AND category == \"audit\" AND eventMessage BEGINSWITH \"seq=\""]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return .unknown("couldn't run /usr/bin/log: \(error.localizedDescription)") }
        let timedOut = TimedOutFlag()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { if proc.isRunning { timedOut.set(); proc.terminate() } }
        timer.resume()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        timer.cancel()
        return parseUnifiedLogSearch(data, exitStatus: proc.terminationStatus, timedOut: timedOut.value,
                                     timeout: timeout)
    }

    /// Reads `log show --style ndjson` output. Complete only when `log` exited normally and printed its
    /// closing `{"finished":1}` record.
    static func parseUnifiedLogSearch(_ data: Data, exitStatus: Int32, timedOut: Bool,
                                      timeout: TimeInterval = 0) -> PriorTrace {
        var found: String?
        var finished = false
        for line in data.split(separator: 0x0A) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if obj["finished"] != nil && obj["eventMessage"] == nil { finished = true; continue }
            guard let msg = obj["eventMessage"] as? String, msg.hasPrefix("seq=") else { continue }
            let when = (obj["timestamp"] as? String).map { String($0.prefix(19)) } ?? "?"
            found = "unified log entry at \(when): \(msg.prefix(60))"
        }
        if let found { return .found(found) }
        if timedOut { return .unknown("the unified log search took longer than \(Int(timeout)) s") }
        if exitStatus != 0 { return .unknown("the unified log search failed (exit status \(exitStatus))") }
        if !finished { return .unknown("the unified log search ended early") }
        return .none
    }

    private final class TimedOutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.lock(); flag = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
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
    /// With `passwordField`, typed text (`text`, and `text` in batch steps) is replaced by its length.
    public static func summarize(params: Data?, limit: Int = 500, passwordField: Bool = false, uncertainFocus: Bool = false) -> String? {
        guard let params, !params.isEmpty else { return nil }
        guard var obj = try? JSONSerialization.jsonObject(with: params) else {
            return passwordField ? "(unreadable parameters to a password field)" : String(decoding: params.prefix(limit), as: UTF8.self)
        }
        if passwordField { obj = redactTyping(obj, uncertain: uncertainFocus) }
        func shorten(_ v: Any) -> Any {
            if let s = v as? String { return s.count > limit ? String(s.prefix(limit)) + "…(\(s.count) chars)" : s }
            if let a = v as? [Any] { return a.prefix(50).map(shorten) }
            if let d = v as? [String: Any] { return d.mapValues(shorten) }
            return v
        }
        guard let data = try? JSONSerialization.data(withJSONObject: shorten(obj), options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func passwordNote(_ count: Int) -> String { "(typed \(count) characters into a password field)" }

    private static func redactTyping(_ v: Any, uncertain: Bool) -> Any {
        if var d = v as? [String: Any] {
            if let t = d["text"] as? String { d["text"] = uncertain ? "(\(t.count) characters)" : passwordNote(t.count) }
            for (k, value) in d where k != "text" { d[k] = redactTyping(value, uncertain: uncertain) }
            return d
        }
        if let a = v as? [Any] { return a.map { redactTyping($0, uncertain: uncertain) } }
        return v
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
