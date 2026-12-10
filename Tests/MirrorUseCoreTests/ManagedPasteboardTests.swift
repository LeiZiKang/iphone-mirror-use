import Foundation
import XCTest
@testable import MirrorUseCore

private final class MockPasteboardBackend: PasteboardBackend {
    var items: [PasteboardItemSnapshot] = []
    private(set) var changeCount: Int = 10
    private(set) var writeCount: Int = 0
    private(set) var restoreCount: Int = 0
    var onWrite: ((Int) -> Void)?

    var currentPlainText: String? {
        guard let data = items.first?.representations.first(where: { $0.type == "public.utf8-plain-text" })?.data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func captureSnapshot() -> [PasteboardItemSnapshot] {
        items
    }

    @discardableResult
    func writeTransientString(_ string: String) -> Int {
        writeCount += 1
        items = [PasteboardItemSnapshot(representations: [
            PasteboardRepresentation(type: "public.utf8-plain-text", data: Data(string.utf8)),
        ])]
        changeCount += 1
        let written = changeCount
        onWrite?(writeCount)
        return written
    }

    @discardableResult
    func restoreSnapshot(_ snapshot: [PasteboardItemSnapshot]) -> Int {
        restoreCount += 1
        items = snapshot
        changeCount += 1
        return changeCount
    }

    func simulateExternalCopy(_ string: String) {
        items = [PasteboardItemSnapshot(representations: [
            PasteboardRepresentation(type: "public.utf8-plain-text", data: Data(string.utf8)),
        ])]
        changeCount += 1
    }
}

private final class StubPausedSink: ActivitySink, @unchecked Sendable {
    var paused: Bool
    init(paused: Bool) { self.paused = paused }
    func handleActivity(_ event: ActivityEvent) {}
    func isPaused() -> Bool { paused }
    func setPaused(_ paused: Bool) { self.paused = paused }
    func currentHUDState() -> HUDStateResponse {
        HUDStateResponse(paused: paused, hudEnabled: true, activeApp: nil, activeAction: nil, recent: [])
    }
}

final class ManagedPasteboardTests: XCTestCase {
    func testPrivateSlotsNeverTouchSystemPasteboard() {
        let backend = MockPasteboardBackend()
        let pb = ManagedPasteboard(backend: backend, sleepMs: { _ in })

        let s1 = pb.set("Hello from agent A", slot: "agent-a")
        let s2 = pb.set("默认槽位内容", slot: "  ")
        XCTAssertTrue(s1.hasValue)
        XCTAssertEqual(s1.slot, "agent-a")
        XCTAssertEqual(s2.slot, ManagedPasteboard.defaultSlot)

        XCTAssertEqual(pb.get(slot: "agent-a").text, "Hello from agent A")
        XCTAssertEqual(pb.get(slot: nil).text, "默认槽位内容")
        XCTAssertEqual(pb.list().slots?.map(\.slot), ["agent-a", "default"])

        let cleared = pb.clear(slot: "agent-a")
        XCTAssertFalse(cleared.hasValue)
        XCTAssertNil(pb.get(slot: "agent-a").text)
        XCTAssertEqual(pb.get(slot: nil).text, "默认槽位内容")

        XCTAssertEqual(backend.writeCount, 0)
        XCTAssertEqual(backend.restoreCount, 0)
        XCTAssertEqual(backend.changeCount, 10)
    }

    func testAutoPasteHeuristicForIPhoneMirroring() {
        XCTAssertFalse(ManagedPasteboard.shouldUsePasteForIPhoneMirroring(""))
        XCTAssertFalse(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("Safari"))
        XCTAssertFalse(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("Swift 6.0"))
        XCTAssertFalse(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("前程无忧"))
        XCTAssertFalse(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("十六个汉字以内可以直输测试完毕"))

        // > 16 UTF-16 non-ASCII characters would be split and overwritten by iOS marked-text handling.
        XCTAssertTrue(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("这是一段超过十六个汉字的中文句子用来验证自动切粘贴"))
        // Multiple non-ASCII runs separated by ASCII spaces/punctuation.
        XCTAssertTrue(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("你好 世界"))
        // Mixed Chinese and ASCII letters can get captured by iOS pinyin candidate bar.
        XCTAssertTrue(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("你好iOS"))
        // Multiline text avoids submitting chat/search forms on Return.
        XCTAssertTrue(ManagedPasteboard.shouldUsePasteForIPhoneMirroring("line 1\nline 2"))
        // Long ASCII avoids slow per-keystroke loops.
        XCTAssertTrue(ManagedPasteboard.shouldUsePasteForIPhoneMirroring(String(repeating: "a", count: 49)))
    }

    func testRoutingByTargetKindAndPasteboardLane() {
        let iphone = AppTargetConfig.iphoneMirroringDefault
        let macApp = AppTargetConfig(id: "notes", name: "Notes", bundleId: "com.apple.Notes", kind: .macosApp)

        XCTAssertFalse(MirrorEngine.shouldUseManagedPaste(target: macApp, text: "很长的中文测试超过十六个字符的内容啊", mode: .auto))
        XCTAssertTrue(MirrorEngine.shouldUseManagedPaste(target: macApp, text: "hi", mode: .paste))
        XCTAssertFalse(MirrorEngine.shouldUseManagedPaste(target: iphone, text: "很长的中文测试超过十六个字符的内容啊", mode: .keys))
        XCTAssertTrue(MirrorEngine.shouldUseManagedPaste(target: iphone, text: "hi", mode: .paste))

        XCTAssertFalse(MirrorEngine.requestNeedsPasteboardLane(method: "clipboard", target: iphone, params: ["action": "set", "text": "hi"]))
        XCTAssertTrue(MirrorEngine.requestNeedsPasteboardLane(method: "clipboard", target: iphone, params: ["action": "paste"]))
        XCTAssertTrue(MirrorEngine.requestNeedsPasteboardLane(method: "fill", target: iphone, params: ["text": "你好 世界"]))
        XCTAssertFalse(MirrorEngine.requestNeedsPasteboardLane(method: "fill", target: iphone, params: ["text": "Safari"]))
        XCTAssertTrue(MirrorEngine.requestNeedsPasteboardLane(method: "batch", target: macApp, params: ["actions": [["op": "paste", "text": "x"]]]))
    }

    func testPasteTransactionRestoresMultiTypeSnapshotCleanly() throws {
        let backend = MockPasteboardBackend()
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47])
        let original: [PasteboardItemSnapshot] = [
            PasteboardItemSnapshot(representations: [
                PasteboardRepresentation(type: "public.utf8-plain-text", data: Data("person's text".utf8)),
                PasteboardRepresentation(type: "public.png", data: pngBytes),
            ]),
        ]
        backend.items = original

        let pb = ManagedPasteboard(backend: backend, sleepMs: { _ in })
        var pastedPayload: String?
        var undoCount = 0

        let result = try pb.pasteTransaction(
            text: "你好，这是专属剪贴板粘贴的内容",
            settleMs: 60,
            pollIntervalMs: 20,
            triggerPaste: { pastedPayload = backend.currentPlainText },
            triggerUndo: { undoCount += 1 }
        )

        XCTAssertEqual(pastedPayload, "你好，这是专属剪贴板粘贴的内容")
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(result.conflictsDetected, 0)
        XCTAssertTrue(result.restoredPreviousClipboard)
        XCTAssertNil(result.warning)
        XCTAssertEqual(undoCount, 0)
        XCTAssertEqual(backend.items, original)
    }

    func testPasteTransactionDetectsPrePasteExternalOverwriteAndRetries() throws {
        let backend = MockPasteboardBackend()
        backend.simulateExternalCopy("original")
        backend.onWrite = { writeNum in
            if writeNum == 1 {
                backend.simulateExternalCopy("external-agent-noise")
            }
        }

        let pb = ManagedPasteboard(backend: backend, sleepMs: { _ in })
        var pastedPayloads: [String] = []
        var undoCount = 0

        let result = try pb.pasteTransaction(
            text: "clean message",
            settleMs: 40,
            pollIntervalMs: 20,
            triggerPaste: { pastedPayloads.append(backend.currentPlainText ?? "") },
            triggerUndo: { undoCount += 1 }
        )

        XCTAssertEqual(pastedPayloads, ["clean message"])
        XCTAssertEqual(undoCount, 0)
        XCTAssertEqual(result.attempts, 2)
        XCTAssertEqual(result.conflictsDetected, 1)
        XCTAssertTrue(result.restoredPreviousClipboard)
        XCTAssertNotNil(result.warning)
    }

    func testPasteTransactionDetectsMidPastePollutionUndoesAndRetries() throws {
        let backend = MockPasteboardBackend()
        backend.simulateExternalCopy("user-copy")

        var sleepCalls = 0
        let pb = ManagedPasteboard(backend: backend, sleepMs: { _ in
            sleepCalls += 1
            if sleepCalls == 1 {
                backend.simulateExternalCopy("other-agent-polluted")
            }
        })
        var pasteCount = 0
        var undoCount = 0

        let result = try pb.pasteTransaction(
            text: "target message",
            settleMs: 40,
            pollIntervalMs: 20,
            triggerPaste: { pasteCount += 1 },
            triggerUndo: { undoCount += 1 }
        )

        XCTAssertEqual(pasteCount, 2)
        XCTAssertEqual(undoCount, 1)
        XCTAssertEqual(result.attempts, 2)
        XCTAssertEqual(result.conflictsDetected, 1)
        XCTAssertTrue(result.restoredPreviousClipboard)
        XCTAssertNotNil(result.warning)
    }

    func testPasteTransactionFailsWhenExternalWritesPersistWithoutClobberingNewerClipboard() {
        let backend = MockPasteboardBackend()
        var attempt = 0
        let pb = ManagedPasteboard(backend: backend, sleepMs: { _ in
            attempt += 1
            backend.simulateExternalCopy("external-\(attempt)")
        })
        var undoCount = 0

        XCTAssertThrowsError(try pb.pasteTransaction(
            text: "target",
            settleMs: 40,
            pollIntervalMs: 20,
            maxAttempts: 3,
            triggerPaste: {},
            triggerUndo: { undoCount += 1 }
        ))
        XCTAssertEqual(undoCount, 3)
        XCTAssertEqual(backend.restoreCount, 0)
        XCTAssertTrue(backend.currentPlainText?.hasPrefix("external-") == true)
    }

    func testPasteTransactionRestoresClipboardWhenTriggerPasteThrows() {
        let backend = MockPasteboardBackend()
        backend.simulateExternalCopy("keep-me")
        let pb = ManagedPasteboard(backend: backend, sleepMs: { _ in })

        XCTAssertThrowsError(try pb.pasteTransaction(
            text: "transient",
            settleMs: 40,
            triggerPaste: { throw MirrorUseError.inputFailed("menu unavailable") },
            triggerUndo: {}
        ))
        XCTAssertEqual(backend.currentPlainText, "keep-me")
        XCTAssertEqual(backend.restoreCount, 1)
    }

    func testTypedTextVisibilityMatchesPrefixOrScrolledSuffix() {
        let longText = "这是一段很长的中文消息用来验证单行输入框横向滚动后只露出末尾文字"
        let tailNode = SnapshotNode(
            ref: "@1",
            index: 1,
            text: "滚动后只露出末尾文字",
            zone: .content,
            confidence: 0.99,
            box: RectDTO(x: 10, y: 10, width: 200, height: 24),
            center: PointDTO(x: 110, y: 22)
        )
        let unrelatedNode = SnapshotNode(
            ref: "@2",
            index: 2,
            text: "发送",
            zone: .content,
            confidence: 0.99,
            box: RectDTO(x: 320, y: 10, width: 40, height: 24),
            center: PointDTO(x: 340, y: 22)
        )
        XCTAssertTrue(MirrorEngine.isTypedTextVisible(longText, in: [tailNode]))
        XCTAssertFalse(MirrorEngine.isTypedTextVisible(longText, in: [unrelatedNode]))
    }

    func testEngineClipboardDispatchHonorsPauseAndPasswordRedaction() async throws {
        let backend = MockPasteboardBackend()
        let pb = ManagedPasteboard(backend: backend, sleepMs: { _ in })
        let sink = StubPausedSink(paused: false)
        let engine = MirrorEngine(modeName: "test", activitySink: sink, audit: nil, pasteboard: pb)

        let setParams = try JSONEncoder().encode(ClipboardRequest(action: "set", slot: "s1", text: "staged text"))
        let setResp = await engine.dispatch(DaemonRequest(id: "1", method: "clipboard", paramsJSON: setParams))
        XCTAssertTrue(setResp.ok)

        let getParams = try JSONEncoder().encode(ClipboardRequest(action: "get", slot: "s1"))
        let getResp = await engine.dispatch(DaemonRequest(id: "2", method: "clipboard", paramsJSON: getParams))
        XCTAssertTrue(getResp.ok)
        let decoded = try JSONDecoder().decode(ClipboardResponse.self, from: try XCTUnwrap(getResp.resultJSON))
        XCTAssertEqual(decoded.text, "staged text")

        // When paused, clipboard operations must be refused like every other app method.
        sink.paused = true
        let pausedResp = await engine.dispatch(DaemonRequest(id: "3", method: "clipboard", paramsJSON: getParams))
        XCTAssertFalse(pausedResp.ok)
        XCTAssertTrue(pausedResp.error?.contains("paused") == true)

        // Password-field redaction covers clipboard paste params too.
        let secretParams = try JSONEncoder().encode(ClipboardRequest(action: "paste", text: "s3cr3t-pass"))
        let summarized = try XCTUnwrap(AuditLog.summarize(params: secretParams, passwordField: true))
        XCTAssertFalse(summarized.contains("s3cr3t-pass"))
        XCTAssertTrue(summarized.contains("11 characters"))
    }
}
