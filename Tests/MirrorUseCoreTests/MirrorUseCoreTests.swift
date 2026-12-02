import CoreGraphics
import Foundation
import XCTest
@testable import MirrorUseCore

final class MirrorUseCoreTests: XCTestCase {
    func testKeySpecParsing() throws {
        let home = try BackgroundInput.parseKeySpec("home")
        XCTAssertEqual(home.keyCode, 18)
        XCTAssertTrue(home.flags.contains(.maskCommand))

        let switcher = try BackgroundInput.parseKeySpec("app_switcher")
        XCTAssertEqual(switcher.keyCode, 19)
        XCTAssertTrue(switcher.flags.contains(.maskCommand))

        let spotlight = try BackgroundInput.parseKeySpec("spotlight")
        XCTAssertEqual(spotlight.keyCode, 20)
        XCTAssertTrue(spotlight.flags.contains(.maskCommand))

        let cmdShiftA = try BackgroundInput.parseKeySpec("cmd+shift+a")
        XCTAssertEqual(cmdShiftA.keyCode, 0)
        XCTAssertTrue(cmdShiftA.flags.contains(.maskCommand))
        XCTAssertTrue(cmdShiftA.flags.contains(.maskShift))

        XCTAssertThrowsError(try BackgroundInput.parseKeySpec("nonexistent_key_xyz"))
    }

    func testWindowCoordinateResolution() throws {
        let win = MirrorWindowInfo(
            pid: 123,
            windowID: 456,
            title: "iPhone Mirroring",
            frame: RectDTO(x: 100, y: 50, width: 400, height: 800),
            backingScale: 2.0,
            isOnScreen: true,
            isFrontmost: false
        )

        let absPt = try WindowLocator.resolvePoint(x: 200, y: 400, normalized: false, window: win)
        XCTAssertEqual(absPt.local.x, 200, accuracy: 0.01)
        XCTAssertEqual(absPt.screen.x, 300, accuracy: 0.01)
        XCTAssertEqual(absPt.screen.y, 450, accuracy: 0.01)

        let normPt = try WindowLocator.resolvePoint(x: 0.5, y: 0.25, normalized: true, window: win)
        XCTAssertEqual(normPt.local.x, 200, accuracy: 0.01)
        XCTAssertEqual(normPt.local.y, 200, accuracy: 0.01)
        XCTAssertEqual(normPt.screen.x, 300, accuracy: 0.01)
        XCTAssertEqual(normPt.screen.y, 250, accuracy: 0.01)

        XCTAssertThrowsError(try WindowLocator.resolvePoint(x: 450, y: 100, normalized: false, window: win))
        XCTAssertThrowsError(try WindowLocator.resolvePoint(x: 1.2, y: 0.5, normalized: true, window: win))
    }

    func testSnapshotStoreBuildAndRefResolution() throws {
        let win = MirrorWindowInfo(
            pid: 1,
            windowID: 2,
            title: "iPhone Mirroring",
            frame: RectDTO(x: 0, y: 0, width: 401, height: 884),
            backingScale: 2.0,
            isOnScreen: true,
            isFrontmost: false
        )
        let ocr = OCRResult(
            windowWidth: 401,
            windowHeight: 884,
            screenState: .ready,
            stateHint: nil,
            items: [
                OCRItem(text: "搜索职位", confidence: 0.99, box: RectDTO(x: 50, y: 100, width: 120, height: 24), center: PointDTO(x: 110, y: 112)),
                OCRItem(text: "立即投递", confidence: 0.98, box: RectDTO(x: 280, y: 400, width: 80, height: 28), center: PointDTO(x: 320, y: 414)),
                OCRItem(text: "消息", confidence: 0.99, box: RectDTO(x: 260, y: 810, width: 32, height: 18), center: PointDTO(x: 276, y: 819)),
            ]
        )

        var store = SnapshotStore(loadPersisted: false)
        let snap = store.build(from: ocr, window: win, elapsedMs: 95, persistToDisk: false)

        XCTAssertEqual(snap.snapshotId, 1)
        XCTAssertEqual(snap.nodes.count, 3)
        XCTAssertEqual(snap.nodes[0].zone, .topBar)
        XCTAssertEqual(snap.nodes[1].zone, .content)
        XCTAssertEqual(snap.nodes[2].zone, .bottomBar)
        XCTAssertTrue(snap.text.contains("@2   \"立即投递\""))

        let byRef = try store.resolve(target: "@2")
        XCTAssertEqual(byRef.text, "立即投递")
        XCTAssertEqual(byRef.center.x, 320, accuracy: 0.1)

        let byText = try store.resolve(target: "text=消息")
        XCTAssertEqual(byText.ref, "@3")

        XCTAssertThrowsError(try store.resolve(target: "@99"))
    }

    func testScreenStateClassification() {
        let locked = VisionOCR.classifyScreenState(items: [
            OCRItem(text: "iPhone in Use", confidence: 0.99, box: RectDTO(x: 0, y: 0, width: 100, height: 20), center: PointDTO(x: 50, y: 10))
        ])
        XCTAssertEqual(locked.0, .inUse)

        let ready = VisionOCR.classifyScreenState(items: [
            OCRItem(text: "Messages", confidence: 0.99, box: RectDTO(x: 0, y: 0, width: 100, height: 20), center: PointDTO(x: 50, y: 10))
        ])
        XCTAssertEqual(ready.0, .ready)
    }

    func testFrameDiffDetectsDifference() throws {
        func solidImage(gray: UInt8) -> CGImage {
            let cs = CGColorSpaceCreateDeviceGray()
            var data = [UInt8](repeating: gray, count: 32 * 64)
            let ctx = CGContext(data: &data, width: 32, height: 64, bitsPerComponent: 8, bytesPerRow: 32, space: cs, bitmapInfo: 0)!
            return ctx.makeImage()!
        }

        let fpBlack = try XCTUnwrap(FrameDiff.compute(from: solidImage(gray: 0)))
        let fpSame = try XCTUnwrap(FrameDiff.compute(from: solidImage(gray: 0)))
        let fpWhite = try XCTUnwrap(FrameDiff.compute(from: solidImage(gray: 255)))

        XCTAssertEqual(fpBlack.difference(from: fpSame), 0.0, accuracy: 0.001)
        XCTAssertEqual(fpBlack.difference(from: fpWhite), 1.0, accuracy: 0.001)
    }

    func testExperiencePackRecipeTemplateExpansion() throws {
        let stepJSON = """
        [
          {"op": "fill", "target": "text={{label}}", "text": "{{query}}", "pressEnter": true}
        ]
        """
        let steps = try JSONDecoder().decode([BatchStep].self, from: Data(stepJSON.utf8))
        let expanded = try ExperiencePackStore.expandSteps(steps, params: ["label": "搜索", "query": "Swift"])
        XCTAssertEqual(expanded[0].target, "text=搜索")
        XCTAssertEqual(expanded[0].text, "Swift")

        XCTAssertThrowsError(try ExperiencePackStore.expandSteps(steps, params: ["label": "搜索"]))
    }

    func testAppRegistryResolution() throws {
        let tmpFile = "/tmp/imu-test-apps-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: tmpFile) }
        setenv("MIRROR_USE_APPS_FILE", tmpFile, 1)
        defer { unsetenv("MIRROR_USE_APPS_FILE") }

        let defApp = try AppRegistry.resolve(nil)
        XCTAssertEqual(defApp.id, "iphone-mirroring")

        let added = try AppRegistry.upsert(AppAddRequest(
            id: "boss",
            name: "BOSS直聘",
            aliases: ["BossZP"],
            bundleId: "com.hpbr.bosszhipin",
            kind: .iosOnMac
        ))
        XCTAssertEqual(added.id, "boss")
        XCTAssertEqual(try AppRegistry.resolve("BossZP").bundleId, "com.hpbr.bosszhipin")
        XCTAssertEqual(try AppRegistry.resolve("com.hpbr.bosszhipin").id, "boss")
        XCTAssertTrue(try AppRegistry.remove(id: "boss"))
        XCTAssertThrowsError(try AppRegistry.resolve("boss"))
    }

    /// Regression: NSEvent-synthesized keys crashed BOSS直聘 (uncaught exception in UIKit's Mac key bridge).
    /// The low-level key path must refuse every target except iPhone Mirroring, before posting anything.
    func testSyntheticKeysRefusedForIOSOnMacApps() {
        let boss = MirrorWindowInfo(
            appId: "boss", appName: "BOSS直聘", bundleId: "com.hpbr.bosszhipin",
            pid: 0, windowID: 0, title: "BOSS直聘",
            frame: RectDTO(x: 0, y: 0, width: 642, height: 951),
            backingScale: 2, isOnScreen: true, isFrontmost: false
        )
        XCTAssertThrowsError(try BackgroundInput.typeText(window: boss, request: TypeRequest(text: "iOS 开发"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("Refusing to send synthetic key events"))
        }
    }

    func testTextSelectorPrefersExactThenControls() throws {
        let win = MirrorWindowInfo(
            appId: "maimai-test-\(UUID().uuidString)", appName: "脉脉", bundleId: "com.taou.NeiTui",
            pid: 0, windowID: 0, title: "脉脉", frame: RectDTO(x: 0, y: 0, width: 642, height: 951),
            backingScale: 2, isOnScreen: true, isFrontmost: false
        )
        func item(_ text: String, _ y: Double, role: String? = nil) -> OCRItem {
            OCRItem(text: text, confidence: 1, box: RectDTO(x: 10, y: y, width: 40, height: 14),
                    center: PointDTO(x: 30, y: y + 7), role: role)
        }
        let ocr = OCRResult(windowWidth: 642, windowHeight: 951, screenState: .ready, stateHint: nil, items: [
            item("人脉圈", 60), item("人脉需求 319281", 170), item("人脉专场", 600, role: "button"), item("人脉", 920),
        ])
        var store = SnapshotStore(appId: win.appId, loadPersisted: false)
        _ = store.build(from: ocr, window: win, elapsedMs: 0, persistToDisk: false)

        XCTAssertEqual(try store.resolve(target: "text=人脉").text, "人脉")          // exact beats the header
        XCTAssertEqual(try store.resolve(target: "text=人脉", occurrence: 1).text, "人脉专场") // then controls
        XCTAssertEqual(try store.resolve(target: "text=人脉", occurrence: 2).text, "人脉圈")
        XCTAssertThrowsError(try store.resolve(target: "text=人脉", occurrence: 9)) // never silently clamps
    }

    func testIPhoneTypingUnitsKeepCJKRunsTogether() {
        XCTAssertEqual(BackgroundInput.typingUnits("iOS 开发 上海"), ["i", "O", "S", " ", "开发", " ", "上海"])
        XCTAssertEqual(BackgroundInput.typingUnits("前程无忧😀"), ["前程无忧😀"])
        let long = String(repeating: "职", count: 20)
        XCTAssertEqual(BackgroundInput.typingUnits(long).map(\.count), [16, 4])
    }

    /// Half-hidden rows read as garbage are squat for their width; small but whole text is not.
    func testClippedLineShapeCheck() {
        func item(_ text: String, w: Double, h: Double) -> OCRItem {
            OCRItem(text: text, confidence: 0.3, box: RectDTO(x: 0, y: 0, width: w, height: h), center: PointDTO(x: w / 2, y: h / 2))
        }
        // Measured on BOSS直聘: a row half under the sticky header.
        XCTAssertTrue(ClippedLineFilter.looksCutInHalf(item("買父工：猫头脚", w: 74.9, h: 8.3)))
        // 脉脉's small "AI简历" badge: whole glyphs, just a small font.
        XCTAssertFalse(ClippedLineFilter.looksCutInHalf(item("AI简历＞", w: 33.6, h: 8.3)))
        // Latin-only text is never judged by shape.
        XCTAssertFalse(ClippedLineFilter.looksCutInHalf(item("U3D", w: 22.1, h: 8.5)))
        // Measured on 智联招聘: a line half under the white bottom bar (no edge to detect).
        XCTAssertLessThan(ClippedLineFilter.squashRatio(item("小木味茶中塗口出牌", w: 134.1, h: 7.2)) ?? 1, 0.7)
        XCTAssertGreaterThan(ClippedLineFilter.squashRatio(item("AI简历＞", w: 33.6, h: 8.3)) ?? 0, 0.85)
        XCTAssertTrue(ClippedLineFilter.containsKana("オーチの公ミ"))
        XCTAssertFalse(ClippedLineFilter.containsKana("上海・金桥 ー 全栈"))
    }

    func testBatchRequestDefaultsAndReadableErrors() throws {
        let req = try JSONDecoder().decode(BatchRequest.self, from: Data(#"{"actions":[{"op":"sleep","ms":5}]}"#.utf8))
        XCTAssertTrue(req.settleAfter)
        XCTAssertEqual(req.observe, .snapshot)
        XCTAssertThrowsError(try JSONDecoder().decode(BatchRequest.self, from: Data(#"{"actions":[{"ms":5}]}"#.utf8))) { error in
            XCTAssertTrue(readableError(error).contains("\"op\""), readableError(error))
        }
    }

    func testAccessibilityLabelMatching() {
        XCTAssertTrue(AccessibilitySnapshot.labelMatches("iOS客户端开发工程师/iOS工程师\n20-30k\n上海前言  100-499人", expected: "上海前言 100-499人"))
        XCTAssertTrue(AccessibilitySnapshot.labelMatches("iOS", expected: "ios"))
        XCTAssertTrue(AccessibilitySnapshot.labelMatches("全栈工程师", expected: "全栈工程帅")) // OCR misread
        XCTAssertFalse(AccessibilitySnapshot.labelMatches("竞争激烈？让简历脱颖而出！", expected: "iOS"))
        XCTAssertFalse(AccessibilitySnapshot.labelMatches(nil, expected: "iOS"))
    }

    func testWindowSelectorSplitting() {
        XCTAssertEqual(WindowLocator.splitWindowSelector("xcode@MyApp").app, "xcode")
        XCTAssertEqual(WindowLocator.splitWindowSelector("xcode@MyApp").window, "MyApp")
        XCTAssertEqual(WindowLocator.splitWindowSelector("@33394").window, "33394")
        XCTAssertNil(WindowLocator.splitWindowSelector("@33394").app)
        XCTAssertNil(WindowLocator.splitWindowSelector("boss").window)
        XCTAssertNil(WindowLocator.splitWindowSelector(nil).app)
    }

    func testMenuTitleNormalization() {
        XCTAssertEqual(BackgroundInput.normalizedMenuTitle(" Clean Build Folder… "), "clean build folder")
        XCTAssertEqual(BackgroundInput.normalizedMenuTitle("Save As..."), "save as")
        XCTAssertEqual(BackgroundInput.normalizedMenuTitle("Build"), "build")
    }

    func testTidyDropsDuplicatesOfNumberedLinesAndRepeats() {
        func item(_ text: String, y: Double, role: String? = nil) -> OCRItem {
            OCRItem(text: text, confidence: 1, box: RectDTO(x: 0, y: y, width: 300, height: 18), center: PointDTO(x: 150, y: y + 9), role: role)
        }
        let items = [item("/// doc comment", y: 100, role: "line 5"), item("/// doc comment", y: 100)]
            + (0..<6).map { item("Minimap Landmark", y: Double(200 + $0 * 3)) } + [item("Run", y: 10, role: "button")]
        let tidy = AccessibilitySnapshot.tidy(items)
        XCTAssertEqual(tidy.filter { $0.text == "/// doc comment" }.count, 1)
        XCTAssertEqual(tidy.first { $0.text == "/// doc comment" }?.role, "line 5")
        XCTAssertEqual(tidy.filter { $0.text == "Minimap Landmark" }.count, 1)
        XCTAssertEqual(tidy.first?.text, "Run")
    }

    func testLaneGateSerializesOneLaneAndRunsOthersInParallel() async {
        let gate = LaneGate()
        let log = LockedLog()
        let start = Date()
        await withTaskGroup(of: Void.self) { group in
            for (i, key) in ["a", "a", "b"].enumerated() {
                group.addTask {
                    await gate.run([key]) {
                        log.append("start \(i)")
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        log.append("end \(i)")
                    }
                }
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        // Two "a" requests queue (0.4 s); "b" runs alongside them.
        XCTAssertGreaterThan(elapsed, 0.38)
        XCTAssertLessThan(elapsed, 0.6)
        let entries = log.entries
        let aStarts = entries.enumerated().filter { $0.element == "start 0" || $0.element == "start 1" }.map(\.offset)
        let aEnds = entries.enumerated().filter { $0.element == "end 0" || $0.element == "end 1" }.map(\.offset)
        XCTAssertLessThan(aEnds[0], aStarts[1], "the second request on lane a must wait for the first")
    }
}

final class LockedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var entries: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
