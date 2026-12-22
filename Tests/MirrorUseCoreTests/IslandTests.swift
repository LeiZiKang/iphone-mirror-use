import SwiftUI
@testable import MirrorUseCLI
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
        for width: CGFloat in [38, 76, 246, 260, 300] {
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

@MainActor
extension IslandTests {
    private func makePanel() -> BoardPanel {
        _ = NSApplication.shared
        return BoardPanel(contentRect: CGRect(origin: .zero, size: BoardPanel.canvas),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    }

    func testStationaryCanvas() throws {
        let area = CGRect(x: -1200, y: 40, width: 1200, height: 820)
        for left in [true, false] {
            let panel = makePanel()
            panel.model.dockedLeft = left
            panel.model.pill = Samples.pill(.pausedCompact)
            panel.contentView = NSHostingView(rootView: BoardView(model: panel.model))
            let frame = Island.frame(in: area, size: BoardPanel.canvas, left: left, y: 0.22)
            panel.setFrame(frame, display: false)
            let settled = panel.frame
            for state in [Island.State.pausedCompact, .paused, .alert, .pausedCompact] {
                panel.update(Samples.pill(state))
                panel.contentView?.layoutSubtreeIfNeeded()
                XCTAssertEqual(panel.frame, settled)
                let rect = try XCTUnwrap(panel.pillAnchor?.screenRect)
                XCTAssertEqual(left ? rect.minX : rect.maxX, left ? -1188 : -12, accuracy: 0.01)
            }
        }
    }

    func testDelayedExitUsesCurrentBounds() async throws {
        let panel = makePanel()
        panel.contentView = NSView(frame: CGRect(origin: .zero, size: BoardPanel.canvas))
        let anchor = PillAnchor.Anchor(frame: CGRect(x: 282, y: 71, width: 38, height: 38))
        panel.contentView?.addSubview(anchor)
        var changes: [Bool] = []
        panel.onHover = { changes.append($0) }
        anchor.enter()
        var point = panel.convertPoint(toScreen: CGPoint(x: 80, y: 90))
        anchor.resolveExit { point }
        anchor.frame = CGRect(x: 74, y: 71, width: 246, height: 38)
        try await Task.sleep(for: .milliseconds(150))
        point.x -= 11
        anchor.resolveExit { point }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(changes, [true])
        point.x -= 2
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(changes, [true, false])
    }

    func testDragSnapsAtVisibleCenter() throws {
        let panel = makePanel()
        panel.contentView = NSView(frame: CGRect(origin: .zero, size: BoardPanel.canvas))
        let anchor = PillAnchor.Anchor(frame: CGRect(x: 282, y: 71, width: 38, height: 38))
        panel.contentView?.addSubview(anchor)
        var snapped: CGPoint?
        panel.snap = { snapped = $0 }
        panel.onHover = { _ in XCTFail("Hover changed during drag") }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            let point = CGPoint(x: type == .leftMouseDown ? 301 : 311, y: 90)
            panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            if type == .leftMouseDragged { anchor.enter() }
        }
        XCTAssertEqual(snapped, panel.convertPoint(toScreen: CGPoint(x: 301, y: 90)))
    }
}
