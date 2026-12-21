import Foundation
import XCTest
@testable import MirrorUseCore

final class SecurityTests: XCTestCase {
    // MARK: Caller identity

    func testAgentRecognition() {
        XCTAssertEqual(CallerIdentity.agentKindOf(
            path: "/Users/x/Library/Application Support/Claude/claude-code/2.1.330/abc/claude.app/Contents/MacOS/claude",
            argv: ["claude", "--model=claude-opus-5-5"]), "claude-code")
        XCTAssertEqual(CallerIdentity.agentKindOf(path: "/opt/homebrew/bin/codex", argv: ["codex", "exec"]), "codex")
        XCTAssertEqual(CallerIdentity.agentKindOf(
            path: "/opt/homebrew/bin/node", argv: ["node", "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js"]), "gemini")
        // Desktop apps are hosts, not agents.
        XCTAssertNil(CallerIdentity.agentKindOf(path: "/Applications/Claude.app/Contents/MacOS/Claude", argv: ["Claude"]))
        XCTAssertNil(CallerIdentity.agentKindOf(path: "/bin/zsh", argv: ["/bin/zsh", "-c", "claude"]))
    }

    func testLaunchArgumentParsing() {
        let argv = ["claude", "--effort=high", "--model", "claude-opus-5-5", "--resume=995a01a9"]
        XCTAssertEqual(CallerIdentity.option(argv, ["--model", "-m"]), "claude-opus-5-5")
        XCTAssertEqual(CallerIdentity.option(argv, ["--effort"]), "high")
        XCTAssertEqual(CallerIdentity.option(argv, ["--resume"]), "995a01a9")
        XCTAssertNil(CallerIdentity.option(["x", "--model"], ["--model"]))
        XCTAssertEqual(CallerIdentity.configValue(["codex", "-c", "model_reasoning_effort=\"high\""], "model_reasoning_effort"), "high")
        XCTAssertEqual(CallerIdentity.appBundleName("/Applications/Claude.app/Contents/MacOS/Claude"), "Claude")
    }

    func testIdentifiesThisProcess() {
        let me = CallerIdentity.of(pid: getpid())
        XCTAssertEqual(me.peerPid, getpid())
        XCTAssertFalse(me.chain.isEmpty)
        XCTAssertEqual(me.chain.first?.pid, getpid())
    }

    // MARK: Protected apps

    func testProtectedApps() {
        XCTAssertTrue(ProtectedApps.isProtected(bundleID: "com.apple.Terminal", appName: nil))
        XCTAssertTrue(ProtectedApps.isProtected(bundleID: nil, appName: "System Settings"))
        XCTAssertTrue(ProtectedApps.isProtected(bundleID: MirrorUseVersion.hostBundleIdentifier, appName: nil))
        XCTAssertTrue(ProtectedApps.isProtected(bundleID: "com.nssurge.surge-mac", appName: "Surge"))
        XCTAssertFalse(ProtectedApps.isProtected(bundleID: "com.apple.dt.Xcode", appName: "Xcode"))
        XCTAssertFalse(ProtectedApps.isProtected(bundleID: "com.apple.ScreenContinuity", appName: "iPhone Mirroring"))
    }

    // MARK: Audit log

    private func makeLog() -> (AuditLog, URL, MemoryAuditKeyStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        let keys = MemoryAuditKeyStore()
        return (AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false), dir, keys)
    }

    private func entry(_ event: String) -> AuditEntry {
        AuditEntry(seq: 0, time: "", event: event, prev: "", method: "click", caller: .unknown,
                   daemonPid: 1, daemonBuild: "test")
    }

    private func onlyFile(_ dir: URL) throws -> URL {
        let name = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: dir.path).first { $0.hasPrefix("audit-") })
        return dir.appendingPathComponent(name)
    }

    func testCleanLogVerifies() throws {
        let (log, dir, _) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(log.open(build: "t").ok)
        log.append(entry("request"))
        log.append(entry("result"))
        let r = log.verify()
        XCTAssertTrue(r.ok, r.problems.joined())
        XCTAssertEqual(r.entries, 3) // daemon_start + 2
        XCTAssertFalse(r.paused)
        XCTAssertEqual(log.tail(2).count, 2)
    }

    func testEditedLineIsDetected() throws {
        let (log, dir, _) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        log.append(entry("request"))
        let file = try onlyFile(dir)
        let text = try String(contentsOf: file, encoding: .utf8)
        try text.replacingOccurrences(of: "\"click\"", with: "\"scroll\"").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(log.verify().ok)
    }

    func testForgedLineIsDetected() throws {
        let (log, dir, _) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        let file = try onlyFile(dir)
        // A line with a correct hash but no access to the key.
        let body = #"{"daemonBuild":"x","daemonPid":1,"event":"resume","prev":"genesis","seq":9,"time":"t"}"#
        let line = "\(AuditLog.sha256(Data(body.utf8)))\t\(String(repeating: "0", count: 64))\t\(body)\n"
        let h = try FileHandle(forWritingTo: file)
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try h.close()
        let r = log.verify()
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.problems.joined().contains("signature"))
    }

    func testDeletedLinesAreDetected() throws {
        let (log, dir, _) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        log.append(entry("request"))
        log.append(entry("result"))
        let file = try onlyFile(dir)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        // Cut off the newest entry: the Keychain head no longer matches.
        try (lines.dropLast().joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(log.verify().ok)
    }

    func testTamperOrPauseMakesNextStartPaused() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        log.append(entry("stop_pressed"))
        // A restarted daemon (same files and key) starts paused: quitting can't undo Stop.
        let again = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        XCTAssertTrue(again.open(build: "t").paused)
        again.append(entry("resume"))
        let third = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        XCTAssertFalse(third.open(build: "t").paused)

        // A missing key with existing files is tampering: start paused.
        keys.remove("hmac-key")
        let fourth = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        let r = fourth.open(build: "t")
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.paused)
    }

    // MARK: Finding 2 — root helper only for a root-owned install

    func testInstallTrustRules() {
        let dir = S_IFDIR
        XCTAssertNil(InstallTrust.problem(path: "/x", meta: .init(uid: 0, gid: 0, mode: dir | 0o755)))
        XCTAssertNil(InstallTrust.problem(path: "/x", meta: .init(uid: 0, gid: 0, mode: dir | 0o775)), "wheel-writable is root-only")
        XCTAssertNil(InstallTrust.problem(path: "/x", meta: .init(uid: 0, gid: 80, mode: dir | 0o755)))
        XCTAssertNotNil(InstallTrust.problem(path: "/x", meta: .init(uid: 501, gid: 20, mode: dir | 0o755)), "user-owned")
        XCTAssertNotNil(InstallTrust.problem(path: "/x", meta: .init(uid: 0, gid: 80, mode: dir | 0o775)), "admin-writable (/Applications)")
        XCTAssertNotNil(InstallTrust.problem(path: "/x", meta: .init(uid: 0, gid: 0, mode: S_IFREG | 0o646)), "world-writable")
    }

    func testUserOwnedBundleIsNotTrusted() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)/MirrorUse.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: app.appendingPathComponent("Contents/MacOS/MirrorUse").path, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let v = InstallTrust.evaluate(bundle: app)
        XCTAssertFalse(v.trusted)
        XCTAssertTrue(v.reasons.joined().contains("not root"), v.reasons.joined(separator: "; "))
    }

    func testRootOwnedTreeIsTrustedAndAnyUserWritableItemIsNot() {
        // Simulated metadata: the whole tree root-owned, except one file inside the bundle.
        let app = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        guard FileManager.default.fileExists(atPath: app.path) else { return }
        XCTAssertTrue(InstallTrust.evaluate(bundle: app).trusted, InstallTrust.evaluate(bundle: app).reasons.joined(separator: "; "))
        let plist = app.appendingPathComponent("Contents/Info.plist").path
        let v = InstallTrust.evaluate(bundle: app) { path in
            path == plist ? .init(uid: 501, gid: 20, mode: S_IFREG | 0o644) : InstallTrust.meta(path)
        }
        XCTAssertFalse(v.trusted)
        // A user-writable folder above the bundle (like /Applications for an admin) is enough to refuse.
        let parent = app.deletingLastPathComponent().path
        let w = InstallTrust.evaluate(bundle: app) { path in
            path == parent ? .init(uid: 0, gid: 80, mode: S_IFDIR | 0o775) : InstallTrust.meta(path)
        }
        XCTAssertFalse(w.trusted)
        XCTAssertTrue(w.reasons.joined().contains("writable by group"))
    }

    func testSymlinkInsideBundleIsNotTrusted() {
        let app = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        guard FileManager.default.fileExists(atPath: app.path) else { return }
        let plist = app.appendingPathComponent("Contents/Info.plist").path
        let v = InstallTrust.evaluate(bundle: app) { path in
            path == plist ? .init(uid: 0, gid: 0, mode: S_IFLNK | 0o755) : InstallTrust.meta(path)
        }
        XCTAssertFalse(v.trusted)
    }

    // MARK: Finding 1 — who the helper accepts

    func testHelperRequirementPrefersDeveloperIDWithTeam() throws {
        let devID = try XCTUnwrap(CodeSigningInfo.clientRequirement(
            identifier: "io.github.leizikang.iphonemirroruse", teamID: "ABCDE12345", isDeveloperID: true,
            designated: "identifier x and anchor apple generic"))
        XCTAssertTrue(devID.contains("certificate leaf[subject.OU] = \"ABCDE12345\""))
        XCTAssertTrue(devID.contains("1.2.840.113635.100.6.1.13"))
        XCTAssertTrue(devID.hasPrefix("identifier \"io.github.leizikang.iphonemirroruse\""))
        var req: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(devID as CFString, [], &req), errSecSuccess, "valid requirement syntax")

        let dev = "identifier \"x\" and anchor apple generic and certificate leaf[subject.CN] = \"Apple Development: A\""
        XCTAssertEqual(CodeSigningInfo.clientRequirement(identifier: "x", teamID: "T", isDeveloperID: false, designated: dev), dev)
        XCTAssertNil(CodeSigningInfo.clientRequirement(identifier: "x", teamID: nil, isDeveloperID: false, designated: "cdhash H\"abc\""),
                     "ad-hoc: refuse everyone")
        XCTAssertNotEqual(CodeSigningInfo.clientRequirement(identifier: "x", teamID: "T\" or true", isDeveloperID: true, designated: nil)?
            .contains("or true"), true, "a strange team id is never pasted into the requirement")
    }

    // MARK: Finding 1 — a replaced build pauses

    func testReplacedBinaryStartsPausedUntilResumedWithNewHash() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(log.open(build: "A", binaryHash: "hashA").paused)
        // Same build again: not paused.
        let same = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        XCTAssertFalse(same.open(build: "A", binaryHash: "hashA").paused)
        // Another executable: paused, and the log says which builds.
        let swapped = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        let r = swapped.open(build: "B", binaryHash: "hashB")
        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.ok, "a replaced build is not tampering")
        XCTAssertEqual(r.binaryReplaced, "A → B")
        XCTAssertTrue(swapped.tail(5).contains { $0.contains("\"binary_replaced\"") && $0.contains("A → B") })
        // Restarting the replaced build doesn't clear the pause.
        let again = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        XCTAssertTrue(again.open(build: "B", binaryHash: "hashB").paused)
        // The person's resume (recorded with the accepted executable) clears it.
        again.append(AuditEntry(seq: 0, time: "", event: "resume", prev: "", caller: .person, daemonPid: 1,
                                daemonBuild: "B", note: nil, binary: "hashB"))
        let after = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        XCTAssertFalse(after.open(build: "B", binaryHash: "hashB").paused)
    }

    // MARK: Finding 3 — the pause can't be cleared

    func testAdminHelperDecidesThePause() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        log.append(entry("request"))
        let reopen = { AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false) }
        // The helper says paused, the user log doesn't: paused.
        let r = reopen().open(build: "t", authority: .state(.init(paused: true, entries: 10, lastSourceSeq: nil)))
        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.ok)
        // Helper expected but not answering: paused.
        XCTAssertTrue(reopen().open(build: "t", authority: .unreachable("timeout")).paused)
    }

    func testWipedUserLogIsTamperingWhenHelperHasEntries() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        // An agent deletes the log files and both Keychain items.
        try FileManager.default.removeItem(at: dir)
        keys.remove("hmac-key"); keys.remove("head")
        let fresh = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        let r = fresh.open(build: "t", authority: .state(.init(paused: false, entries: 42, lastSourceSeq: 7)))
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.problems.joined().contains("admin audit log has 42 entries"))
    }

    func testTruncatedUserLogIsTamperingWhenHelperIsAhead() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        log.append(entry("request")) // user log ends at #2
        let r = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
            .open(build: "t", authority: .state(.init(paused: false, entries: 9, lastSourceSeq: 5)))
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.paused)
    }

    func testHelperRecordsSourceSequence() throws {
        let (log, dir, _) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "helper")
        var e = entry("request")
        e.sourceSeq = 17
        try log.write(e)
        XCTAssertEqual(log.verify().lastSourceSeq, 17)
    }

    func testWipedLogWithoutHelperIsCaughtByOtherTraces() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        try FileManager.default.removeItem(at: dir)
        keys.remove("hmac-key"); keys.remove("head")
        // Earlier entries still in the unified log (simulated): not a first install.
        let traced = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false,
                              priorTraceProbe: { .found("unified log entry at 2026-12-02") })
        let r = traced.open(build: "t")
        XCTAssertTrue(r.paused)
        XCTAssertFalse(r.ok)

        // A real first install (no traces anywhere): not paused.
        let dir2 = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let first = AuditLog(directory: dir2, keyStore: MemoryAuditKeyStore(), mirrorToUnifiedLog: false,
                             appendOnlyFiles: false, priorTraceProbe: { .none })
        XCTAssertFalse(first.open(build: "t").paused)
    }

    func testFilesDeletedButKeyKeptIsTampering() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        try FileManager.default.removeItem(at: dir)
        keys.remove("head")
        let r = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false).open(build: "t")
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.paused)
    }

    // MARK: Finding 7 — write failures

    func testWriteFailureThrowsAndCallsHandler() throws {
        let (log, dir, _) = makeLog()
        defer { chmod(dir.path, 0o700); try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        let failures = FailureBox()
        log.onWriteFailure = { failures.add($0) }
        let file = try onlyFile(dir)
        chmod(file.path, 0o400)
        chmod(dir.path, 0o500)
        XCTAssertThrowsError(try log.write(entry("request")))
        XCTAssertNil(log.append(entry("result")))
        XCTAssertEqual(failures.count, 1)
        // A failed write doesn't advance the chain: once writable again, the log still verifies.
        chmod(dir.path, 0o700); chmod(file.path, 0o600)
        XCTAssertNotNil(log.append(entry("result")))
        XCTAssertTrue(log.verify().ok, log.verify().problems.joined())
    }

    func testRequestThatCantBeRecordedIsRefused() async throws {
        let (log, dir, _) = makeLog()
        defer { chmod(dir.path, 0o700); try? FileManager.default.removeItem(at: dir) }
        log.open(build: "t")
        let failures = FailureBox()
        log.onWriteFailure = { failures.add($0) }
        let file = try onlyFile(dir)
        chmod(file.path, 0o400)
        chmod(dir.path, 0o500)
        let engine = MirrorEngine(modeName: "test", activitySink: nil, audit: log)
        let resp = await engine.dispatch(DaemonRequest(method: "apps_list"))
        XCTAssertFalse(resp.ok)
        XCTAssertTrue(resp.error?.contains("couldn't record") == true, resp.error ?? "")
        XCTAssertEqual(failures.count, 1)
    }

    func testFileModeIsSetBeforeClose() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // 0666 is narrowed by the umask when the file is created; fchmod must still set it exactly.
        let log = AuditLog(directory: dir, keyStore: MemoryAuditKeyStore(), mirrorToUnifiedLog: false,
                           appendOnlyFiles: false, fileMode: 0o666)
        log.open(build: "t")
        let attrs = try FileManager.default.attributesOfItem(atPath: try onlyFile(dir).path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o666)
    }

    // MARK: Round 2 — unified log search that didn't finish

    func testUnifiedLogSearchOnlyCountsAFinishedSearchAsEmpty() {
        let finished = Data(#"{"count":0,"finished":1}"#.utf8)
        XCTAssertEqual(AuditLog.parseUnifiedLogSearch(finished, exitStatus: 0, timedOut: false), .none)
        if case .unknown = AuditLog.parseUnifiedLogSearch(Data(), exitStatus: 0, timedOut: false) {} else {
            XCTFail("no closing record: the search didn't finish")
        }
        if case .unknown = AuditLog.parseUnifiedLogSearch(Data(), exitStatus: 15, timedOut: true, timeout: 90) {} else {
            XCTFail("timeout is not 'nothing found'")
        }
        if case .unknown = AuditLog.parseUnifiedLogSearch(finished, exitStatus: 1, timedOut: false) {} else {
            XCTFail("a failed log process is not 'nothing found'")
        }
        let hit = Data((#"{"eventMessage":"seq=3 event=request","timestamp":"2026-12-02 10:00:00.1-0500"}"# + "\n").utf8)
        if case .found = AuditLog.parseUnifiedLogSearch(hit, exitStatus: 15, timedOut: true) {} else {
            XCTFail("a trace found before the timeout still counts")
        }
    }

    func testUnfinishedTraceSearchStartsPaused() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = MemoryAuditKeyStore()
        let log = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false,
                           priorTraceProbe: { .unknown("took longer than 90 s") })
        let r = log.open(build: "t")
        XCTAssertTrue(r.paused)
        XCTAssertTrue(r.ok, "not tampering, just unconfirmed")
        XCTAssertTrue(r.pauseReasons.joined().contains("90 s"))
        // The pause is recorded, so the next start (files and key now present) stays paused.
        let next = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        XCTAssertTrue(next.open(build: "t").paused)
    }

    // MARK: Round 2 — checkpoints keep verification flat

    private func dayLog(_ dir: URL, _ keys: MemoryAuditKeyStore, day: String) -> AuditLog {
        let log = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        log.dayProvider = { day }
        return log
    }

    func testFinishedDaysAreTakenFromCheckpoints() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = MemoryAuditKeyStore()
        let d1 = dayLog(dir, keys, day: "2026-11-01")
        d1.open(build: "t")
        d1.append(entry("request"))
        d1.append(entry("stop_pressed")) // paused at the end of day 1
        let d2 = dayLog(dir, keys, day: "2026-11-02")
        XCTAssertTrue(d2.open(build: "t").paused)
        d2.append(entry("request"))
        let d3 = dayLog(dir, keys, day: "2026-11-03")
        let first = d3.open(build: "t")
        XCTAssertTrue(first.paused, "pause carried across files and checkpoints")
        XCTAssertTrue(first.ok, first.problems.joined())

        // Day 2 was still the newest file when day 3 opened; the first check after that records it.
        XCTAssertEqual(d3.verify().filesRead, 2)
        // From now on day 1 and day 2 come from checkpoints; only day 3 is read.
        let quick = d3.verify()
        XCTAssertTrue(quick.ok, quick.problems.joined())
        XCTAssertTrue(quick.paused)
        XCTAssertEqual(quick.filesRead, 1)
        XCTAssertEqual(quick.filesFromCheckpoint, 2)
        XCTAssertEqual(quick.entries, d3.verify(full: true).entries)

        // A resume on day 3 clears it; a later start agrees.
        d3.append(AuditEntry(seq: 0, time: "", event: "resume", prev: "", caller: .person, daemonPid: 1, daemonBuild: "t"))
        XCTAssertFalse(dayLog(dir, keys, day: "2026-11-04").open(build: "t").paused)
    }

    func testCheckpointsDontHideBrokenChains() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = MemoryAuditKeyStore()
        dayLog(dir, keys, day: "2026-11-01").open(build: "t")
        dayLog(dir, keys, day: "2026-11-02").open(build: "t")
        let d3 = dayLog(dir, keys, day: "2026-11-03")
        d3.open(build: "t")
        XCTAssertTrue(d3.verify().ok)
        // Deleting a finished day breaks the link between its neighbours.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("audit-2026-11-02.log"))
        XCTAssertFalse(d3.verify().ok)
    }

    func testChangedSizeOrForgedCheckpointMeansReadingAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = MemoryAuditKeyStore()
        let d1 = dayLog(dir, keys, day: "2026-11-01")
        d1.open(build: "t")
        d1.append(entry("request"))
        let d2 = dayLog(dir, keys, day: "2026-11-02")
        d2.open(build: "t")
        XCTAssertTrue(d2.verify().ok)
        // Cutting the last line off day 1 changes its size: it is read again and the break is found.
        let f1 = dir.appendingPathComponent("audit-2026-11-01.log")
        let lines = try String(contentsOf: f1, encoding: .utf8).split(separator: "\n")
        try (lines.dropLast().joined(separator: "\n") + "\n").write(to: f1, atomically: true, encoding: .utf8)
        XCTAssertFalse(d2.verify().ok)

        // A checkpoint file not signed with the key is ignored (everything is read).
        let dir2 = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let k2 = MemoryAuditKeyStore()
        dayLog(dir2, k2, day: "2026-11-01").open(build: "t")
        let e2 = dayLog(dir2, k2, day: "2026-11-02")
        e2.open(build: "t")
        _ = e2.verify()
        let cp = dir2.appendingPathComponent("checkpoints")
        var text = try String(contentsOf: cp, encoding: .utf8)
        text = String(repeating: "0", count: 64) + text.drop { $0 != "\n" }
        try text.write(to: cp, atomically: true, encoding: .utf8)
        XCTAssertEqual(e2.verify().filesFromCheckpoint, 0)
    }

    func testFullVerifyFindsAnEditThatKeepsTheSize() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = MemoryAuditKeyStore()
        let d1 = dayLog(dir, keys, day: "2026-11-01")
        d1.open(build: "t")
        d1.append(entry("request"))
        let d2 = dayLog(dir, keys, day: "2026-11-02")
        d2.open(build: "t")
        _ = d2.verify()
        let f1 = dir.appendingPathComponent("audit-2026-11-01.log")
        let edited = try String(contentsOf: f1, encoding: .utf8).replacingOccurrences(of: "\"click\"", with: "\"swipe\"")
        try edited.write(to: f1, atomically: true, encoding: .utf8)
        XCTAssertTrue(d2.verify().ok, "quick check trusts the finished file's checkpoint (documented)")
        XCTAssertFalse(d2.verify(full: true).ok, "--verify reads every line")
    }

    // MARK: Round 2 — helper keeps the last source sequence

    func testHelperStartDoesntEraseLastSourceSequence() throws {
        let (log, dir, keys) = makeLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        log.open(build: "helper", startEvent: "helper_start")
        var e = entry("request")
        e.sourceSeq = 17
        try log.write(e)
        // The helper restarts: its own helper_start entry has no source sequence.
        let restarted = AuditLog(directory: dir, keyStore: keys, mirrorToUnifiedLog: false, appendOnlyFiles: false)
        let r = restarted.open(build: "helper", startEvent: "helper_start")
        XCTAssertEqual(r.lastSourceSeq, 17)
        XCTAssertEqual(restarted.verify().lastSourceSeq, 17)
    }

    // MARK: Round 2 — paused means no app information

    func testStatusAndDiscoveryAreRefusedWhilePaused() async throws {
        let sink = PausedSink()
        let engine = MirrorEngine(modeName: "test", activitySink: sink, audit: nil)
        for method in ["status", "apps_discover", "apps_list"] {
            let resp = await engine.dispatch(DaemonRequest(method: method))
            XCTAssertFalse(resp.ok, method)
            XCTAssertTrue(resp.error?.contains("paused") == true, "\(method): \(resp.error ?? "")")
        }
        // `health` (used by doctor) still answers, without app or window details.
        let health = await engine.dispatch(DaemonRequest(method: "health"))
        XCTAssertTrue(health.ok)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(health.resultJSON)) as? [String: Any])
        XCTAssertEqual(obj["paused"] as? Bool, true)
        XCTAssertNotNil(obj["permissions"])
        XCTAssertNil(obj["window"])
    }

    func testDiscoveryLeavesOutProtectedApps() {
        func app(_ name: String, _ bid: String) -> DiscoveredAppEntry {
            DiscoveredAppEntry(name: name, bundleId: bid, pid: 1, windowTitle: "secret title", windowID: 1,
                               frame: RectDTO(x: 0, y: 0, width: 300, height: 300), isIOSWrapper: false, registeredAs: nil)
        }
        let kept = ProtectedApps.withoutProtected([
            app("Terminal", "com.apple.Terminal"), app("Xcode", "com.apple.dt.Xcode"), app("Keychain Access", "com.apple.keychainaccess"),
        ])
        XCTAssertEqual(kept.map(\.name), ["Xcode"])
    }

    // MARK: Round 2 — password fields and the admin log's readers

    func testPasswordFieldTypingIsLoggedAsLengthOnly() throws {
        let fill = try JSONSerialization.data(withJSONObject: ["app": "x", "target": "@3", "text": "hunter2"])
        let s = try XCTUnwrap(AuditLog.summarize(params: fill, passwordField: true))
        XCTAssertFalse(s.contains("hunter2"))
        XCTAssertTrue(s.contains("typed 7 characters into a password field"))
        let batch = try JSONSerialization.data(withJSONObject: ["actions": [["op": "type", "text": "s3cret!"], ["op": "click", "target": "@1"]]])
        let b = try XCTUnwrap(AuditLog.summarize(params: batch, passwordField: true))
        XCTAssertFalse(b.contains("s3cret"))
        // Anywhere else the full text is kept (the person wants to read it).
        XCTAssertTrue(try XCTUnwrap(AuditLog.summarize(params: fill)).contains("hunter2"))
        XCTAssertTrue(AccessibilityText.isSecureTextField(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertTrue(AccessibilityText.isSecureTextField(role: "AXSecureTextField", subrole: nil))
        XCTAssertFalse(AccessibilityText.isSecureTextField(role: "AXTextField", subrole: nil))
        XCTAssertEqual(AccessibilitySnapshot.roleName("AXTextField", subrole: "AXSecureTextField"), "password")
    }

    func testAdminLogIsRootOnlyAndUnreadableLogSaysSudo() throws {
        XCTAssertEqual(AuditHelper.logDirMode & 0o077, 0, "no group or other access to the admin log folder")
        XCTAssertEqual(AuditHelper.logFileMode & 0o077, 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("admin-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { chmod(dir.path, 0o700); try? FileManager.default.removeItem(at: dir) }
        chmod(dir.path, 0o000)
        XCTAssertThrowsError(try AuditHelper.readAdminLog(tail: 5, directory: dir, keyDirectory: dir)) { error in
            guard case MirrorUseError.permissionDenied(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("sudo /Library/Application\\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin"), "\(error)")
        }
        chmod(dir.path, 0o700)
        // Readable (as root would be): verifies and returns entries without writing anything.
        let log = AuditLog(directory: dir, keyStore: FileAuditKeyStore(directory: dir.appendingPathComponent("keys")),
                           mirrorToUnifiedLog: false, appendOnlyFiles: false)
        log.open(build: "t", startEvent: "helper_start")
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let out = try AuditHelper.readAdminLog(tail: 5, directory: dir, keyDirectory: dir.appendingPathComponent("keys"))
        XCTAssertEqual(out["ok"] as? Bool, true)
        XCTAssertEqual((out["tail"] as? [Any])?.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), before)
    }

    func testParamsAreShortened() {
        let long = String(repeating: "a", count: 900)
        let s = AuditLog.summarize(params: try? JSONSerialization.data(withJSONObject: ["text": long, "app": "x"]))
        XCTAssertNotNil(s)
        XCTAssertTrue(s!.contains("(900 chars)"))
        XCTAssertLessThan(s!.count, 600)
    }
}

private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return items.count }
}

private final class PausedSink: ActivitySink, @unchecked Sendable {
    func isPaused() -> Bool { true }
    func setPaused(_ paused: Bool) {}
    func handleActivity(_ event: ActivityEvent) {}
    func currentHUDState() -> HUDStateResponse {
        HUDStateResponse(paused: true, hudEnabled: true, activeApp: nil, activeAction: nil, recent: [])
    }
}
