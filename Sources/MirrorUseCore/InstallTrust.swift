import CryptoKit
import Darwin
import Foundation
import Security

/// Whether an installed copy of MirrorUse can be changed by the person's own account (and so by any
/// agent running as them).
///
/// The administrator helper runs MirrorUse's executable as root. That is only safe when no user-level
/// program can replace the executable or anything it loads: the app bundle, every file in it, and every
/// folder above it must be owned by root and writable by no one else. A folder writable by a group other
/// than `wheel` doesn't count as safe: on macOS `/Applications` is writable by the `admin` group, so an
/// administrator account (and its agents) can rename a root-owned bundle there and put another in its place.
public enum InstallTrust {
    /// Where `scripts/build-app.sh --system` installs MirrorUse: a folder only root can change.
    public static let systemAppPath = "/Library/Application Support/MirrorUse/MirrorUse.app"

    public struct Verdict: Codable, Sendable, Equatable {
        public let trusted: Bool
        /// What makes the location user-changeable (empty when trusted). At most a few items.
        public let reasons: [String]
        public let bundlePath: String

        public var summary: String {
            trusted ? "root-owned (\(bundlePath))" : "user-writable (\(bundlePath)): \(reasons.joined(separator: "; "))"
        }
    }

    /// The parts of `lstat` the check uses (so tests can describe root-owned files they can't create).
    public struct Meta: Sendable, Equatable {
        public let uid: uid_t
        public let gid: gid_t
        public let mode: mode_t
        public init(uid: uid_t, gid: gid_t, mode: mode_t) { self.uid = uid; self.gid = gid; self.mode = mode }

        public var isSymlink: Bool { mode & S_IFMT == S_IFLNK }
        public var isDirectory: Bool { mode & S_IFMT == S_IFDIR }
    }

    /// Why one item (file or folder) is user-changeable, or nil when only root can change it.
    public static func problem(path: String, meta: Meta) -> String? {
        if meta.uid != 0 { return "\(path) is owned by uid \(meta.uid), not root" }
        if meta.mode & S_IWOTH != 0 { return "\(path) is writable by everyone" }
        if meta.mode & S_IWGRP != 0 && meta.gid != 0 {
            let name = getgrgid(meta.gid).flatMap { String(cString: $0.pointee.gr_name) } ?? "\(meta.gid)"
            return "\(path) is writable by group \(name)"
        }
        return nil
    }

    public static func meta(_ path: String) -> Meta? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Meta(uid: st.st_uid, gid: st.st_gid, mode: st.st_mode)
    }

    /// Checks the bundle (every item inside it, recursively) and every folder above it up to `/`.
    public static func evaluate(bundle: URL, meta: (String) -> Meta? = InstallTrust.meta) -> Verdict {
        let root = bundle.resolvingSymlinksInPath().standardizedFileURL.path
        var reasons: [String] = []
        func note(_ s: String) { if reasons.count < 5 { reasons.append(s) } }

        // Folders above the bundle.
        var dir = (root as NSString).deletingLastPathComponent
        while true {
            if let m = meta(dir) {
                if let p = problem(path: dir, meta: m) { note(p) }
            } else {
                note("\(dir) can't be read")
            }
            if dir == "/" || dir.isEmpty { break }
            dir = (dir as NSString).deletingLastPathComponent
        }

        // The bundle and everything in it.
        guard let rootMeta = meta(root) else {
            return Verdict(trusted: false, reasons: ["\(root) doesn't exist"], bundlePath: root)
        }
        if let p = problem(path: root, meta: rootMeta) { note(p) }
        if rootMeta.isDirectory {
            let items = FileManager.default.enumerator(atPath: root)
            while let rel = items?.nextObject() as? String {
                let path = (root as NSString).appendingPathComponent(rel)
                guard let m = meta(path) else { note("\(path) can't be read"); continue }
                if m.isSymlink { note("\(path) is a symbolic link"); continue }
                if let p = problem(path: path, meta: m) { note(p) }
                if reasons.count >= 5 { break }
            }
        }
        return Verdict(trusted: reasons.isEmpty, reasons: reasons, bundlePath: root)
    }

    /// The running executable's bundle (or, for a bare binary such as `swift build` output, its folder).
    public static var currentBundle: URL {
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "/"))
            .resolvingSymlinksInPath()
        let macOS = exe.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        if macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" {
            return contents.deletingLastPathComponent()
        }
        return macOS
    }

    public static func evaluateCurrent() -> Verdict { evaluate(bundle: currentBundle) }

    /// SHA-256 of a file (the daemon records which executable it runs, to notice a replaced build).
    public static func sha256(ofFile path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            let chunk = h.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The running executable on disk.
    public static var currentExecutablePath: String {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "/"))
            .resolvingSymlinksInPath().path
    }

    /// The build stamp written into a bundle's Info.plist, read fresh from disk.
    public static func buildStamp(ofBundle bundle: URL) -> String? {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plist), let stamp = dict["CFBundleVersion"] as? String,
              !stamp.isEmpty, stamp != "__BUILD_STAMP__" else { return nil }
        return stamp
    }
}

/// How the running code is signed, which decides who can produce a copy macOS treats as MirrorUse.
public struct CodeSigningInfo: Codable, Sendable, Equatable {
    /// "developer-id", "apple-development", "ad-hoc" or "unsigned".
    public let kind: String
    public let identifier: String?
    public let teamID: String?
    public let designatedRequirement: String?

    public var summary: String {
        switch kind {
        case "developer-id": return "Developer ID, team \(teamID ?? "?")"
        case "apple-development": return "Apple Development certificate (team \(teamID ?? "?"))"
        default: return kind
        }
    }

    static let developerIDLeaf = "certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    static let developerIDIntermediate = "certificate 1[field.1.2.840.113635.100.6.2.6] exists"

    /// The requirement a client must meet to talk to the administrator helper.
    ///
    /// With a Developer ID signature it pins the identifier, Apple's Developer ID chain and the team ID, so
    /// only code signed with that team's Developer ID key passes. Otherwise it falls back to the designated
    /// requirement of an Apple-issued development certificate. An ad-hoc or unsigned build gets nil: the
    /// helper then refuses every connection.
    public static func clientRequirement(identifier: String?, teamID: String?, isDeveloperID: Bool,
                                         designated: String?) -> String? {
        if isDeveloperID, let identifier, let teamID, !teamID.isEmpty,
           teamID.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return "identifier \"\(identifier)\" and anchor apple generic and \(developerIDIntermediate) and \(developerIDLeaf) and certificate leaf[subject.OU] = \"\(teamID)\""
        }
        if let designated, designated.contains("anchor apple") { return designated }
        return nil
    }

    public var clientRequirement: String? {
        Self.clientRequirement(identifier: identifier, teamID: teamID, isDeveloperID: kind == "developer-id",
                               designated: designatedRequirement)
    }

    /// The running process's own signature.
    public static func current() -> CodeSigningInfo {
        var code: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            return CodeSigningInfo(kind: "unsigned", identifier: nil, teamID: nil, designatedRequirement: nil)
        }
        return of(staticCode)
    }

    static func of(_ staticCode: SecStaticCode) -> CodeSigningInfo {
        var info: CFDictionary?
        SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        let dict = (info as? [String: Any]) ?? [:]
        let identifier = dict[kSecCodeInfoIdentifier as String] as? String
        let teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String

        var designated: String?
        var req: SecRequirement?
        if SecCodeCopyDesignatedRequirement(staticCode, [], &req) == errSecSuccess, let req {
            var text: CFString?
            if SecRequirementCopyString(req, [], &text) == errSecSuccess { designated = text as String? }
        }
        let kind: String
        if identifier == nil {
            kind = "unsigned"
        } else if !(designated?.contains("anchor apple") ?? false) {
            kind = "ad-hoc"
        } else if satisfies(staticCode, "anchor apple generic and \(developerIDLeaf)") {
            kind = "developer-id"
        } else {
            kind = "apple-development"
        }
        return CodeSigningInfo(kind: kind, identifier: identifier, teamID: teamID, designatedRequirement: designated)
    }

    private static func satisfies(_ code: SecStaticCode, _ requirement: String) -> Bool {
        var req: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecStaticCodeCheckValidity(code, [], req) == errSecSuccess
    }
}
