import XCTest
@testable import MirrorUseCore

final class IslandTests: XCTestCase {
    func testClickAndDragRouting() {
        for stop in [false, true] {
            var calls: [String] = []
            var click = Island.Press(onStopButton: stop)
            click.move(dx: 0, dy: -4)
            click.finish(onStop: { calls.append("stop") }, onOpenSettings: { calls.append("settings") })
            XCTAssertEqual(calls, [stop ? "stop" : "settings"])

            var drag = Island.Press(onStopButton: stop)
            drag.move(dx: 3, dy: 3)
            drag.move(dx: 0, dy: 0)
            XCTAssertTrue(drag.dragging)
            drag.finish(onStop: { calls.append("stop") }, onOpenSettings: { calls.append("settings") })
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testPinnedEdges() {
        let area = CGRect(x: -1200, y: 40, width: 1200, height: 820)
        for width: CGFloat in [38, 76, 260, 300] {
            let size = CGSize(width: width, height: 38)
            XCTAssertEqual(Island.frame(in: area, size: size, left: true, y: 0.22).minX, -1188)
            XCTAssertEqual(Island.frame(in: area, size: size, left: false, y: 0.22).maxX, -12)
        }
        XCTAssertEqual(Island.clamp(-1), 0.08)
        XCTAssertEqual(Island.clamp(2), 0.92)
    }

    func testReconnect() {
        XCTAssertEqual(Island.screen(["a", "b"], saved: "c", main: "b", name: { $0 }), "b")
        XCTAssertEqual(Island.screen(["a", "b", "c"], saved: "c", main: "b", name: { $0 }), "c")
    }

    func testDeadlines() {
        XCTAssertEqual(Island.state(alert: false, paused: false, active: true, hover: false, age: 1.79), .expanded)
        XCTAssertEqual(Island.state(alert: false, paused: false, active: true, hover: false, age: 1.8), .compact)
        XCTAssertEqual(Island.state(alert: false, paused: false, active: true, hover: true, age: 9), .expanded)
        XCTAssertEqual(Island.state(alert: true, paused: true, active: false, hover: false, age: 999), .alert)
        XCTAssertEqual(Island.state(alert: false, paused: true, active: false, hover: true, age: 4), .paused)
        XCTAssertEqual(Island.state(alert: false, paused: true, active: false, hover: false, age: 3.99), .paused)
        for age in [4.0, 600] {
            XCTAssertEqual(Island.state(alert: false, paused: true, active: false, hover: false, age: age), .pausedCompact)
            XCTAssertEqual(Island.state(alert: false, paused: true, active: false, hover: true, age: age), .paused)
        }
        XCTAssertEqual(Island.state(alert: false, paused: false, active: false, hover: false, age: 0), .done)
        XCTAssertEqual(Island.state(alert: false, paused: false, active: false, hover: false, age: 1.2), .hidden)
    }

    func testPresence() throws {
        XCTAssertEqual(Presence.stored("dock"), .dockOnly)
        XCTAssertEqual(Presence.stored("menuBar"), .menuBarOnly)
        XCTAssertEqual(Presence.stored("dockAndMenuBar"), .dockAndMenuBar)
        XCTAssertEqual(Presence.stored(""), .dockOnly)
        XCTAssertEqual(Presence.statusName, "io.github.leizikang.iphonemirroruse.statusitem")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh")).contains("LSUIElement"))
    }

    func testAdminTrust() {
        XCTAssertThrowsError(try AuditHelper.requireTrustedReader(uid: 0, trusted: false))
        XCTAssertNoThrow(try AuditHelper.requireTrustedReader(uid: 0, trusted: true))
        XCTAssertNoThrow(try AuditHelper.requireTrustedReader(uid: 501, trusted: false))
    }

    func testFocusMayChangeAfterWriteAheadLog() throws {
        for method in ["fill", "batch"] {
            for target in [["target": "@2"], ["target": "Login"], ["x": "20", "y": "30"]] {
                var step = target
                step["text"] = "secret"
                let params: Any = method == "batch" ? ["actions": [step]] as Any : step
                let data = try JSONSerialization.data(withJSONObject: params)
                let summary = try XCTUnwrap(AuditLog.summarize(params: data, passwordField: MirrorEngine.changesFocus(method),
                                                               uncertainFocus: true))
                XCTAssertFalse(summary.contains("secret"))
                XCTAssertTrue(summary.contains("6 characters"))
            }
        }
        XCTAssertEqual(MirrorEngine.macFillDetail("secret", focusedSecure: true, targetSecure: false), AuditLog.passwordNote(6))
        XCTAssertEqual(MirrorEngine.macFillDetail("secret", focusedSecure: false, targetSecure: true), AuditLog.passwordNote(6))
    }
}
