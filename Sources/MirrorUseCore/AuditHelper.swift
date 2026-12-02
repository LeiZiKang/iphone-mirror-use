import Darwin
import Foundation
import os
import Security
import ServiceManagement

/// What MirrorUse.app may ask the administrator helper.
@objc public protocol AuditHelperXPC {
    /// Appends one entry (an encoded `AuditEntry`) to the root-owned log.
    func append(_ entry: Data, reply: @escaping (Bool, String?) -> Void)
    /// Verifies the root-owned log and returns `{ok, entries, lastSeq, problems, directory, tail}` as JSON.
    func report(tail: Int, reply: @escaping (Data) -> Void)
}

/// A copy of the audit log that no user-level program can delete or forge.
///
/// MirrorUse.app registers its own executable as a launchd daemon (`MirrorUse audit-helper`, running as root,
/// approved once by the person in System Settings › General › Login Items). The helper keeps a separate
/// chain in `/Library/Application Support/MirrorUse/audit`: the folder is root-owned, files carry the system
/// append-only flag (no one can delete them, and only root can clear the flag), and the signing key and
/// latest head are root-only files. It accepts entries only over XPC from a process signed exactly like
/// itself (same team and identifier), and it assigns sequence numbers and hashes itself.
public enum AuditHelper {
    public static let label = "io.github.leizikang.iphonemirroruse.audithelper"
    public static let plistName = label + ".plist"
    public static let directory = URL(fileURLWithPath: "/Library/Application Support/MirrorUse/audit", isDirectory: true)
    static let keyDirectory = URL(fileURLWithPath: "/Library/Application Support/MirrorUse/keys", isDirectory: true)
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

    /// Registers the helper with launchd if it isn't yet. macOS then asks the person to approve it in
    /// System Settings › General › Login Items; until then `status` says "requires approval".
    @discardableResult
    public static func registerIfNeeded() -> String {
        let service = SMAppService.daemon(plistName: plistName)
        guard service.status != .enabled else { return "enabled" }
        do {
            try service.register()
        } catch {
            logger.error("register failed: \(error.localizedDescription, privacy: .public)")
        }
        return status
    }

    /// What to tell the person when the helper isn't protecting the log.
    public static var statusAdvice: String? {
        switch status {
        case "enabled": return nil
        case "requires approval":
            return "Admin protection for the audit log is off: allow MirrorUse in System Settings › General › Login Items (administrator password). Until then the log can be deleted by any program running as you."
        default:
            return "Admin protection for the audit log isn't installed (\(status)). Until it is, the log can be deleted by any program running as you."
        }
    }

    // MARK: - Server (root, started by launchd)

    public static func runServer() -> Never {
        guard getuid() == 0 else {
            fputs("audit-helper runs as root under launchd; MirrorUse.app registers it.\n", stderr)
            exit(1)
        }
        let log = AuditLog(
            directory: directory, keyStore: FileAuditKeyStore(directory: keyDirectory), mirrorToUnifiedLog: false,
            appendOnlyFiles: true, dirMode: 0o755, fileMode: 0o644, appendFlag: UInt32(SF_APPEND)
        )
        let report = log.open(build: MirrorUseVersion.build, startEvent: "helper_start")
        if !report.ok {
            logger.fault("audit log check failed: \(report.problems.joined(separator: " "), privacy: .public)")
        }
        let requirement = ownRequirement()
        if requirement == nil {
            logger.fault("helper has no code signature; refusing every connection")
        }
        let delegate = ListenerDelegate(log: log, requirement: requirement)
        let listener = NSXPCListener(machServiceName: label)
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime(delegate) { dispatchMain() }
    }

    /// The helper's own designated requirement: clients must be signed exactly like it (same identifier and
    /// signing certificate), which means MirrorUse.app built from this project and signed by its owner.
    static func ownRequirement() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var req: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req else { return nil }
        var text: CFString?
        guard SecRequirementCopyString(req, [], &text) == errSecSuccess, let text else { return nil }
        let s = text as String
        // An ad-hoc signature's requirement is just a code hash: refuse rather than accept a self-signed copy.
        return s.contains("anchor apple") ? s : nil
    }

    private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
        let log: AuditLog
        let requirement: String?
        init(log: AuditLog, requirement: String?) { self.log = log; self.requirement = requirement }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            guard let requirement else { return false }
            // The kernel-checked signature of the connecting process must satisfy our requirement, or every
            // message on this connection is rejected.
            connection.setCodeSigningRequirement(requirement)
            connection.exportedInterface = NSXPCInterface(with: AuditHelperXPC.self)
            connection.exportedObject = Service(log: log, peerPid: connection.processIdentifier)
            connection.resume()
            return true
        }
    }

    private final class Service: NSObject, AuditHelperXPC {
        let log: AuditLog
        let peerPid: pid_t
        init(log: AuditLog, peerPid: pid_t) { self.log = log; self.peerPid = peerPid }

        func append(_ entry: Data, reply: @escaping (Bool, String?) -> Void) {
            guard var e = try? JSONDecoder().decode(AuditEntry.self, from: entry) else {
                reply(false, "not an audit entry")
                return
            }
            if e.daemonPid != peerPid {
                e.note = [e.note, "sent by pid \(peerPid), not the daemon pid it names"].compactMap { $0 }.joined(separator: "; ")
            }
            log.append(e)
            reply(true, nil)
        }

        func report(tail: Int, reply: @escaping (Data) -> Void) {
            let r = log.verify()
            let entries = log.tail(max(0, min(tail, 500))).compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
            let out: [String: Any] = [
                "ok": r.ok, "entries": r.entries, "lastSeq": r.lastSeq, "problems": r.problems,
                "directory": r.directory, "tail": entries,
            ]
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

    /// Sends an entry without waiting (the user-level log already has it).
    public func send(_ entry: AuditEntry) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        proxy { [weak self] in self?.noteFailure($0.localizedDescription) }?.append(data) { [weak self] ok, error in
            guard let self else { return }
            if ok { self.lock.lock(); self.sent += 1; self.lock.unlock() } else { self.noteFailure(error ?? "rejected") }
        }
    }

    /// The helper's own verification and its last `tail` entries, or nil when it can't be reached.
    public func report(tail: Int, timeout: TimeInterval = 3) -> [String: Any]? {
        guard AuditHelper.status == "enabled" else { return nil }
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        proxy({ [weak self] error in
            self?.noteFailure(error.localizedDescription)
            done.signal()
        })?.report(tail: tail) { data in
            box.value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
        return box.value
    }

    private final class ResultBox: @unchecked Sendable { var value: [String: Any]? }
}
