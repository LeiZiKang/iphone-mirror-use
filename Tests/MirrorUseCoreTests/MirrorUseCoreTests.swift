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
}
