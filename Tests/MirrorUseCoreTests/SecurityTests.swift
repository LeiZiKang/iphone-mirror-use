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

    func testParamsAreShortened() {
        let long = String(repeating: "a", count: 900)
        let s = AuditLog.summarize(params: try? JSONSerialization.data(withJSONObject: ["text": long, "app": "x"]))
        XCTAssertNotNil(s)
        XCTAssertTrue(s!.contains("(900 chars)"))
        XCTAssertLessThan(s!.count, 600)
    }
}
