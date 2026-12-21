import Darwin
import Foundation
import os
import Security
import ServiceManagement

/// What MirrorUse.app may ask the administrator helper.
@objc public protocol AuditHelperXPC {
    /// Appends one entry (an encoded `AuditEntry`) to the root-owned log.
    func append(_ entry: Data, reply: @escaping (Bool, String?) -> Void)
    /// Verifies the root-owned log and returns `{ok, entries, lastSeq, problems, directory, paused,
    /// lastSourceSeq, signing}` as JSON. Entries themselves are never returned: the admin log is readable by
    /// root only (`sudo /Library/Application\\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin`). `full` re-reads every file instead of using checkpoints.
    func report(full: Bool, reply: @escaping (Data) -> Void)
}

/// A copy of the audit log that no user-level program can delete or forge, and the authority on whether
/// MirrorUse is paused.
///
/// MirrorUse.app registers its own executable as a launchd daemon (`MirrorUse audit-helper`, running as root,
/// approved once by the person in System Settings › General › Login Items). The helper keeps a separate
/// chain in `/Library/Application Support/MirrorUse/audit`: the folder is root-owned, files carry the system
/// append-only flag (no one can delete them, and only root can clear the flag), and the signing key and
/// latest head are root-only files. It accepts entries only over XPC from a process whose signature meets
/// `CodeSigningInfo.clientRequirement` (Developer ID + team ID when MirrorUse is signed that way), and it
/// assigns sequence numbers and hashes itself.
///
/// Because launchd runs the helper as root, MirrorUse registers it only when the app is installed where no
/// user-level program can change it (`InstallTrust`), and the helper itself refuses to run from anywhere
/// else. A copy in `~/Applications` gets no helper.
public enum AuditHelper {
    public static let label = "io.github.leizikang.iphonemirroruse.audithelper"
    public static let plistName = label + ".plist"
    public static let directory = URL(fileURLWithPath: "/Library/Application Support/MirrorUse/audit", isDirectory: true)
    public static let keyDirectory = URL(fileURLWithPath: "/Library/Application Support/MirrorUse/keys", isDirectory: true)
    /// The admin log is readable by root only: it holds the full text agents typed.
    public static let logDirMode: mode_t = 0o700
    public static let logFileMode: mode_t = 0o600
    static let logger = Logger(subsystem: AuditLog.subsystem, category: "audit-helper")

    // MARK: - Registration (from MirrorUse.app)

    /// "enabled", "requires approval", "not registered" or "not found" (the app bundle lacks the daemon).
    public static var status: String {
        switch SMAppService.daemon(plistName: plistName).status {
        case .enabled: return "enabled"
        case .requiresApproval: return "requires approval"
        case .notRegistered: return "not registered"
        case .notFound: return "not found"
        @unknown default: return "unknown"
        }
    }

    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var installVerdict: InstallTrust.Verdict?
    nonisolated(unsafe) private static var setupNote: String?

    /// Registers the helper only when this copy of MirrorUse is installed where only root can change it.
    /// From a user-writable location it never registers, and it removes a registration it made earlier
    /// (an older MirrorUse registered from `~/Applications`), so root no longer runs a file an agent could
    /// replace. It leaves the registration alone when a root-owned copy is installed at
    /// `InstallTrust.systemAppPath`: that copy owns it.
    @discardableResult
    public static func setUp(install: InstallTrust.Verdict) -> String {
        stateLock.lock(); installVerdict = install; stateLock.unlock()
        let service = SMAppService.daemon(plistName: plistName)
        var note: String?
        if install.trusted {
            if service.status != .enabled {
                do { try service.register() } catch {
                    logger.error("register failed: \(error.localizedDescription, privacy: .public)")
                    note = "Registering the admin helper failed: \(error.localizedDescription)"
                }
            }
        } else if trustedSystemInstallExists(besides: install.bundlePath) {
            note = "This copy (\(install.bundlePath)) is user-writable; the root-owned copy at \(InstallTrust.systemAppPath) runs the admin helper. Delete this copy."
        } else if service.status == .enabled || service.status == .requiresApproval {
            do {
                try service.unregister()
                logger.notice("unregistered the admin helper: install location is user-writable")
                note = "Removed the admin helper registration because this copy is user-writable."
            } catch {
                logger.fault("unregister failed: \(error.localizedDescription, privacy: .public)")
                note = "Couldn't remove the admin helper registration (\(error.localizedDescription)). Remove MirrorUse in System Settings › General › Login Items, or root keeps running a file you can change."
            }
        }
        stateLock.lock(); setupNote = note; stateLock.unlock()
        return status
    }

    /// Whether a root-owned MirrorUse is installed at the system location (other than `path`).
    public static func trustedSystemInstallExists(besides path: String? = nil) -> Bool {
        let system = URL(fileURLWithPath: InstallTrust.systemAppPath).resolvingSymlinksInPath().path
        guard system != path, FileManager.default.fileExists(atPath: system) else { return false }
        return InstallTrust.evaluate(bundle: URL(fileURLWithPath: system)).trusted
    }

    /// Whether the daemon must ask the helper for the pause state at startup (and treat no answer as a
    /// reason to start paused).
    /// True when this copy's helper is enabled, or when this is another copy and a root-owned one exists
    /// (its helper then decides, so launching a user-writable copy can't skip the pause).
    public static var expected: Bool {
        status == "enabled"
            || trustedSystemInstallExists(besides: InstallTrust.currentBundle.resolvingSymlinksInPath().path)
    }

    /// What to tell the person when the helper isn't protecting the log.
    public static var statusAdvice: String? {
        stateLock.lock(); let install = installVerdict; let note = setupNote; stateLock.unlock()
        if let install, !install.trusted {
            if trustedSystemInstallExists(besides: install.bundlePath) { return note }
            var text = "Admin protection for the audit log is off: MirrorUse is installed where you (and any program running as you) can change it (\(install.reasons.first ?? install.bundlePath)). Until it is installed with scripts/build-app.sh --system, any program running as you can delete the log and clear a pause."
            if let note { text += " " + note }
            return text
        }
        switch status {
        case "enabled": return note
        case "requires approval":
            return "Admin protection for the audit log is off: allow MirrorUse in System Settings › General › Login Items (administrator password). Until then any program running as you can delete the log and clear a pause."
        default:
            return "Admin protection for the audit log isn't installed (\(status)). Until it is, any program running as you can delete the log and clear a pause." + (note.map { " " + $0 } ?? "")
        }
    }

    public static func requireTrustedReader(uid: uid_t, trusted: @autoclosure () -> Bool) throws {
        if uid == 0 && !trusted() {
            throw MirrorUseError.permissionDenied("Untrusted installation. Use the system install: sudo /Library/Application\\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin")
        }
    }

    // MARK: - Reading the admin log (`sudo /Library/Application\\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin`)

    /// Verifies the admin log in full and returns it with its last `tail` entries, reading the files directly
    /// without changing anything. Only root can read them; anyone else gets an error saying to use sudo.
    public static func readAdminLog(tail: Int, directory: URL = AuditHelper.directory,
                                    keyDirectory: URL = AuditHelper.keyDirectory) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw MirrorUseError.invalidArgument("There is no admin audit log at \(directory.path) (the admin helper has never run).")
        }
        guard FileManager.default.isReadableFile(atPath: directory.path),
              (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) != nil else {
            throw MirrorUseError.permissionDenied(
                "The admin audit log is readable by root only, because it holds the full text agents typed. Run: sudo /Library/Application\\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin"
            )
        }
        let log = AuditLog(directory: directory, keyStore: FileAuditKeyStore(directory: keyDirectory),
                           mirrorToUnifiedLog: false, appendOnlyFiles: false)
        let r = log.verify(full: true, saveCheckpoints: false)
        let entries = log.tail(max(1, min(tail, 500))).compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        return [
            "ok": r.ok, "entries": r.entries, "lastSeq": r.lastSeq, "problems": r.problems, "paused": r.paused,
            "directory": r.directory, "keyReadable": FileManager.default.isReadableFile(atPath: keyDirectory.path),
            "tail": entries,
        ]
    }

    // MARK: - Server (root, started by launchd)

    public static func runServer() -> Never {
        guard getuid() == 0 else {
            fputs("audit-helper runs as root under launchd; MirrorUse.app registers it.\n", stderr)
            exit(1)
        }
        // Root must never run a file a user-level program can replace. (This can't stop a replaced binary,
        // which wouldn't contain this check; MirrorUse.app not registering the helper from such a place does.)
        let install = InstallTrust.evaluateCurrent()
        guard install.trusted else {
            logger.fault("refusing to run as root from a user-writable location: \(install.summary, privacy: .public)")
            exit(78) // EX_CONFIG
        }
        let log = AuditLog(
            directory: directory, keyStore: FileAuditKeyStore(directory: keyDirectory), mirrorToUnifiedLog: false,
            appendOnlyFiles: true, dirMode: logDirMode, fileMode: logFileMode, appendFlag: UInt32(SF_APPEND)
        )
        // Older builds made the files world-readable; the folder's new mode already blocks reading them.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            chmod(directory.appendingPathComponent(name).path, logFileMode)
        }
        let report = log.open(build: MirrorUseVersion.build, startEvent: "helper_start")
        if !report.ok {
            logger.fault("audit log check failed: \(report.problems.joined(separator: " "), privacy: .public)")
        }
        let signing = CodeSigningInfo.current()
        let requirement = signing.clientRequirement
        if requirement == nil {
            logger.fault("helper has no usable code signature (\(signing.kind, privacy: .public)); refusing every connection")
        }
        let delegate = ListenerDelegate(log: log, requirement: requirement, signing: signing)
        let listener = NSXPCListener(machServiceName: label)
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime(delegate) { dispatchMain() }
    }

    private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
        let log: AuditLog
        let requirement: String?
        let signing: CodeSigningInfo
        init(log: AuditLog, requirement: String?, signing: CodeSigningInfo) {
            self.log = log; self.requirement = requirement; self.signing = signing
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            guard let requirement else { return false }
            // The kernel-checked signature of the connecting process must satisfy our requirement, or every
            // message on this connection is rejected.
            connection.setCodeSigningRequirement(requirement)
            connection.exportedInterface = NSXPCInterface(with: AuditHelperXPC.self)
            connection.exportedObject = Service(log: log, peerPid: connection.processIdentifier, signing: signing)
            connection.resume()
            return true
        }
    }

    private final class Service: NSObject, AuditHelperXPC {
        let log: AuditLog
        let peerPid: pid_t
        let signing: CodeSigningInfo
        init(log: AuditLog, peerPid: pid_t, signing: CodeSigningInfo) {
            self.log = log; self.peerPid = peerPid; self.signing = signing
        }

        func append(_ entry: Data, reply: @escaping (Bool, String?) -> Void) {
            guard var e = try? JSONDecoder().decode(AuditEntry.self, from: entry) else {
                reply(false, "not an audit entry")
                return
            }
            if e.daemonPid != peerPid {
                e.note = [e.note, "sent by pid \(peerPid), not the daemon pid it names"].compactMap { $0 }.joined(separator: "; ")
            }
            // Keep the user log's sequence number, so a later start can tell the user log was cut short.
            e.sourceSeq = e.seq
            do {
                _ = try log.write(e)
                reply(true, nil)
            } catch {
                reply(false, "admin log write failed: \(error)")
            }
        }

        func report(full: Bool, reply: @escaping (Data) -> Void) {
            let r = log.verify(full: full)
            var out: [String: Any] = [
                "ok": r.ok, "entries": r.entries, "lastSeq": r.lastSeq, "problems": r.problems,
                "directory": r.directory, "paused": r.paused, "signing": signing.summary,
                "fullCheck": full, "readableBy": "root only (sudo /Library/Application\\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin)",
            ]
            if let s = r.lastSourceSeq { out["lastSourceSeq"] = s }
            reply((try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data())
        }
    }
}

/// MirrorUse.app's side: forwards every audit entry to the helper and reads its report.
public final class AuditHelperClient: @unchecked Sendable {
    public static let shared = AuditHelperClient()
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    public private(set) var sent = 0
    public private(set) var failed = 0
    public private(set) var lastError: String?
    /// Whether to talk to the helper at all. Set at daemon start (`AuditHelper.expected`): connecting to the
    /// helper's Mach service makes launchd start it as root, which must not happen for a stale registration
    /// left by a user-writable copy.
    public var active = false

    private func proxy(_ onError: @escaping (Error) -> Void) -> AuditHelperXPC? {
        lock.lock(); defer { lock.unlock() }
        if connection == nil {
            let c = NSXPCConnection(machServiceName: AuditHelper.label, options: .privileged)
            c.remoteObjectInterface = NSXPCInterface(with: AuditHelperXPC.self)
            c.invalidationHandler = { [weak self] in
                self?.lock.lock(); self?.connection = nil; self?.lock.unlock()
            }
            c.resume()
            connection = c
        }
        return connection?.remoteObjectProxyWithErrorHandler(onError) as? AuditHelperXPC
    }

    private func noteFailure(_ message: String) {
        lock.lock(); failed += 1; lastError = message; lock.unlock()
    }

    /// Sends an entry. Entries that change whether MirrorUse is paused wait (briefly) for the helper, so a
    /// restart right after a resume or Stop doesn't race the message; others don't wait (the user-level log
    /// already has them).
    public func send(_ entry: AuditEntry) {
        guard active, let data = try? JSONEncoder().encode(entry) else { return }
        let wait = AuditLog.pausingEvents.contains(entry.event) || AuditLog.resumingEvents.contains(entry.event)
        let done = DispatchSemaphore(value: 0)
        proxy { [weak self] in
            self?.noteFailure($0.localizedDescription)
            done.signal()
        }?.append(data) { [weak self] ok, error in
            if let self {
                if ok { self.lock.lock(); self.sent += 1; self.lock.unlock() } else { self.noteFailure(error ?? "rejected") }
            }
            done.signal()
        }
        if wait { _ = done.wait(timeout: .now() + 2) }
    }

    /// What the helper says about the pause state, for `AuditLog.open`: `.none` when no helper is expected,
    /// `.unreachable` when one is expected but doesn't answer.
    public func authority(timeout: TimeInterval = 3) -> AuditAuthority {
        active = AuditHelper.expected
        guard active else { return .none }
        guard let r = report(timeout: timeout) else {
            return .unreachable("the admin audit helper didn't answer")
        }
        let problems = r["problems"] as? [String] ?? []
        return .state(AuditAuthority.State(
            paused: r["paused"] as? Bool ?? true, entries: r["entries"] as? Int ?? 0,
            lastSourceSeq: r["lastSourceSeq"] as? Int, ok: r["ok"] as? Bool ?? false, problems: problems
        ))
    }

    /// The helper's own verification (no entries), or nil when it can't be reached.
    public func report(full: Bool = false, timeout: TimeInterval = 3) -> [String: Any]? {
        guard active else { return nil }
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        proxy({ [weak self] error in
            self?.noteFailure(error.localizedDescription)
            done.signal()
        })?.report(full: full) { data in
            box.value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
        return box.value
    }

    private final class ResultBox: @unchecked Sendable { var value: [String: Any]? }
}
