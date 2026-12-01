import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Background, non-focus-stealing, non-cursor-stealing input synthesizer targeting `com.apple.ScreenContinuity`.
///
/// Empirically verified on macOS iPhone Mirroring:
/// 1. Click / double-click / long-press / drag: constructed via `NSEvent.mouseEvent(..., windowNumber: winID).cgEvent`
///    with window-local coordinates (`nsLoc = (localX, primaryScreenH - localY)`), tagged with `field[41] = pid`,
///    and delivered via `postToPid(pid)`. Zero focus steal, zero cursor movement, 1-to-1 pixel accurate.
/// 2. Unicode typing (English, Chinese, emoji) & navigation keys (Return, Delete, Escape, Tab, Arrows):
///    constructed via `NSEvent.keyEvent(..., windowNumber: winID).cgEvent` + `keyboardSetUnicodeString`,
///    tagged with `field[41] = pid`, delivered via `postToPid(pid)`. Zero focus steal, zero clipboard touch.
/// 3. iPhone Mirroring shortcuts (`home`, `app_switcher`, `spotlight`, `control_center`, `cmd+a/c/v/x/z`):
///    invoked directly via `AXMenuBar` (`AXUIElementPerformAction(kAXPressAction)`). Zero focus steal.
/// 4. Scroll wheel: Apple's `ScreenContinuity` drops scroll events when inactive; `scroll` supports strict
///    background mode (`allowFocusFallback: false`) or a human-activity-aware micro-burst (`allowFocusFallback: true`,
///    default) that waits for a lull in user typing/mouse activity, scrolls in ~180ms, and atomically restores
///    cursor and frontmost app.
public enum BackgroundInput {
    private static let fieldTargetUnixPID = CGEventField(rawValue: 41)!
    private static let fieldWindowNumber = CGEventField(rawValue: 51)!
    private static let fieldScrollIsContinuous = CGEventField(rawValue: 88)!
    private static let fieldScrollPhase = CGEventField(rawValue: 99)!

    private static var eventCounter: Int = 1000
    private static let counterLock = NSLock()

    private static func nextEventNumber() -> Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        eventCounter += 1
        return eventCounter
    }

    private static func primaryScreenHeight() -> CGFloat {
        NSScreen.screens.first?.frame.height ?? 1080.0
    }

    /// Converts window-local top-left `(localX, localY)` to the AppKit point that makes
    /// `NSEvent.mouseEvent(..., windowNumber: winID).cgEvent.location == (localX, localY)`.
    private static func appKitWindowLocation(local: CGPoint) -> CGPoint {
        CGPoint(x: local.x, y: primaryScreenHeight() - local.y)
    }

    private static func ensurePermission() throws {
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
            throw MirrorUseError.permissionDenied(
                "Accessibility / PostEvent permission is required. Grant access to MirrorUse.app (or your terminal/IDE) in System Settings -> Privacy & Security -> Accessibility."
            )
        }
    }

    /// Ensures `iPhone Mirroring`'s AppKit process considers itself active for `postToPid` event routing
    /// WITHOUT activating it in WindowServer or stealing foreground keyboard focus from the user's app.
    ///
    /// Verified empirically on macOS: sending `NSEvent.EventSubtype.applicationActivated` (`appKitDefined`,
    /// subtype 1, `windowNumber: 0`) via `postToPid(pid)` followed by `AXMain`/`AXFocused` on its AXWindow
    /// restores background `click`, `type`, and `key` delivery while `NSWorkspace.shared.frontmostApplication`
    /// remains completely unchanged.
    public static func ensureBackgroundActivated(window: MirrorWindowInfo) {
        let app = AXUIElementCreateApplication(window.pid)
        var frontRef: CFTypeRef?
        let gotFront = AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &frontRef) == .success
        let isAlreadyAppActive = (frontRef as? Bool) == true || (frontRef as? Int) == 1

        if !gotFront || !isAlreadyAppActive {
            let ts = ProcessInfo.processInfo.systemUptime
            if let act = NSEvent.otherEvent(
                with: .appKitDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: ts,
                windowNumber: 0,
                context: nil,
                subtype: Int16(NSEvent.EventSubtype.applicationActivated.rawValue),
                data1: 0,
                data2: 0
            )?.cgEvent {
                act.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))
                act.postToPid(window.pid)
                usleep(35_000)
            }
        }

        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let axWin = (winsRef as? [AXUIElement])?.first {
            AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
    }

    private static func withGuard(
        action: String,
        detail: String,
        deliveryMethod: String,
        _ body: () throws -> Void
    ) throws -> ActionReceipt {
        try ensurePermission()
        let frontBefore = WindowLocator.frontmostAppName()
        let bundleBefore = WindowLocator.frontmostBundleID()
        let cursorBefore = WindowLocator.currentCursorLocation()
        let startedAt = ProcessInfo.processInfo.systemUptime

        try body()

        let frontAfter = WindowLocator.frontmostAppName()
        let bundleAfter = WindowLocator.frontmostBundleID()
        let cursorAfter = WindowLocator.currentCursorLocation()

        return ActionReceipt(
            ok: true,
            action: action,
            detail: detail,
            focusStolen: bundleBefore != bundleAfter && !ScreenCapturer.humanFocusActivity(since: startedAt),
            cursorMoved: ScreenCapturer.didCursorMove(before: cursorBefore, after: cursorAfter, startedAt: startedAt),
            frontmostAppBefore: frontBefore,
            frontmostAppAfter: frontAfter,
            deliveryMethod: deliveryMethod
        )
    }

    // MARK: - Click / Double-Click / Long Press (100% Background, Zero Cursor Move)

    /// Plain single tap on an iOS-on-Mac or Mac app through Accessibility "press". Some UIKit apps ignore
    /// synthetic mouse events on their controls (tabs, cards, back buttons) while a press always lands,
    /// on any display and while the window is covered. Returns nil when no pressable control is there.
    public static func pressViaAccessibility(window: MirrorWindowInfo, request: ClickRequest, expectedLabel: String? = nil) throws -> ActionReceipt? {
        guard let rx = request.x, let ry = request.y else { return nil }
        let resolved = try WindowLocator.resolvePoint(x: rx, y: ry, normalized: request.normalized, window: window)
        guard let target = AccessibilitySnapshot.pressableElement(at: resolved.local, in: window, expectedLabel: expectedLabel) else { return nil }
        var pressed = false
        let receipt = try withGuard(
            action: "click",
            detail: String(format: "local=(%.1f, %.1f) pressed %@%@", resolved.local.x, resolved.local.y, target.role,
                           target.label.map { " \"\($0.split(whereSeparator: \.isNewline).joined(separator: " / ").prefix(50))\"" } ?? ""),
            deliveryMethod: "AXPress"
        ) {
            pressed = AXUIElementPerformAction(target.element, kAXPressAction as CFString) == .success
        }
        return pressed ? receipt : nil
    }

    public static func click(window: MirrorWindowInfo, request: ClickRequest) throws -> ActionReceipt {
        guard let rx = request.x, let ry = request.y else {
            throw MirrorUseError.invalidArgument("BackgroundInput.click requires concrete x and y coordinates.")
        }
        let resolved = try WindowLocator.resolvePoint(
            x: rx,
            y: ry,
            normalized: request.normalized,
            window: window
        )
        let nsLoc = appKitWindowLocation(local: resolved.local)
        let isRight = request.button.lowercased() == "right"
        let downType: NSEvent.EventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: NSEvent.EventType = isRight ? .rightMouseUp : .leftMouseUp
        let clicks = max(1, min(request.clicks, 3))
        let holdUs = UInt32(max(15, min(request.holdMs, 10_000))) * 1000
        let winID = Int(window.windowID)

        return try withGuard(
            action: clicks > 1 ? "multi_click" : (request.holdMs >= 300 ? "long_press" : "click"),
            detail: String(format: "local=(%.1f, %.1f) clicks=%d holdMs=%d", resolved.local.x, resolved.local.y, clicks, request.holdMs),
            deliveryMethod: "NSEvent.mouseEvent+postToPid"
        ) {
            ensureBackgroundActivated(window: window)
            for clickNum in 1...clicks {
                let ts = ProcessInfo.processInfo.systemUptime
                let downEvNum = nextEventNumber()
                let upEvNum = nextEventNumber()
                guard let down = NSEvent.mouseEvent(
                    with: downType,
                    location: nsLoc,
                    modifierFlags: [],
                    timestamp: ts,
                    windowNumber: winID,
                    context: nil,
                    eventNumber: downEvNum,
                    clickCount: clickNum,
                    pressure: 1.0
                )?.cgEvent,
                let up = NSEvent.mouseEvent(
                    with: upType,
                    location: nsLoc,
                    modifierFlags: [],
                    timestamp: ts + Double(holdUs) / 1_000_000.0,
                    windowNumber: winID,
                    context: nil,
                    eventNumber: upEvNum,
                    clickCount: clickNum,
                    pressure: 0.0
                )?.cgEvent else {
                    throw MirrorUseError.inputFailed("Failed to construct NSEvent-bridged mouse click.")
                }

                down.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))
                up.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))

                down.postToPid(window.pid)
                usleep(holdUs)
                up.postToPid(window.pid)

                if clickNum < clicks {
                    usleep(55_000)
                }
            }
        }
    }

    // MARK: - Smooth Drag / Swipe (100% Background, Zero Cursor Move)

    public static func swipe(window: MirrorWindowInfo, request: SwipeRequest) throws -> ActionReceipt {
        let start = try WindowLocator.resolvePoint(x: request.x1, y: request.y1, normalized: request.normalized, window: window)
        let end = try WindowLocator.resolvePoint(x: request.x2, y: request.y2, normalized: request.normalized, window: window)
        let steps = max(4, min(request.steps, 120))
        let totalDurationMs = max(60, min(request.durationMs, 5_000))
        let stepUs = UInt32((totalDurationMs * 1000) / steps)
        let winID = Int(window.windowID)
        let evNum = nextEventNumber()

        return try withGuard(
            action: "swipe",
            detail: String(
                format: "from=(%.1f, %.1f) to=(%.1f, %.1f) durationMs=%d steps=%d",
                start.local.x, start.local.y, end.local.x, end.local.y, totalDurationMs, steps
            ),
            deliveryMethod: "NSEvent.mouseEvent+postToPid"
        ) {
            ensureBackgroundActivated(window: window)
            func emit(_ type: NSEvent.EventType, local: CGPoint, dx: Double, dy: Double, pressure: Float) throws {
                let nsLoc = appKitWindowLocation(local: local)
                let ts = ProcessInfo.processInfo.systemUptime
                guard let e = NSEvent.mouseEvent(
                    with: type,
                    location: nsLoc,
                    modifierFlags: [],
                    timestamp: ts,
                    windowNumber: winID,
                    context: nil,
                    eventNumber: evNum,
                    clickCount: 1,
                    pressure: pressure
                )?.cgEvent else {
                    throw MirrorUseError.inputFailed("Failed to create swipe NSEvent.")
                }
                e.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))
                if type == .leftMouseDragged {
                    e.setDoubleValueField(.mouseEventDeltaX, value: dx)
                    e.setDoubleValueField(.mouseEventDeltaY, value: dy)
                }
                e.postToPid(window.pid)
            }

            try emit(.leftMouseDown, local: start.local, dx: 0, dy: 0, pressure: 1.0)
            usleep(22_000)

            var prev = start.local
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let eased = t < 0.5 ? (2 * t * t) : (1 - pow(-2 * t + 2, 2) / 2)
                let pt = CGPoint(
                    x: start.local.x + (end.local.x - start.local.x) * eased,
                    y: start.local.y + (end.local.y - start.local.y) * eased
                )
                try emit(.leftMouseDragged, local: pt, dx: Double(pt.x - prev.x), dy: Double(pt.y - prev.y), pressure: 1.0)
                prev = pt
                usleep(stepUs)
            }

            try emit(.leftMouseUp, local: end.local, dx: 0, dy: 0, pressure: 0.0)
        }
    }

    // MARK: - Scroll Wheel (Human-Activity-Aware Micro-Burst or Strict Background)

    /// Waits briefly (up to 1.2s) if the user typed or moved the mouse within the last ~280ms
    /// so a brief scroll burst never interrupts active human input.
    private static func waitForHumanInputLull(maxWaitMs: Int = 1_200) {
        let deadline = Date().addingTimeInterval(Double(maxWaitMs) / 1000.0)
        while Date() < deadline {
            let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            let sinceMove = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
            let sinceClick = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
            if sinceKey > 0.32 && sinceMove > 0.25 && sinceClick > 0.32 {
                return
            }
            usleep(60_000)
        }
    }

    private static func axScrollActionName(dx: Int, dy: Int) -> String? {
        if abs(dy) >= abs(dx) && dy != 0 {
            return dy < 0 ? "AXScrollDownByPage" : "AXScrollUpByPage"
        }
        if dx != 0 {
            return dx < 0 ? "AXScrollRightByPage" : "AXScrollLeftByPage"
        }
        return nil
    }

    private static func tryAXScroll(
        pid: pid_t,
        screenPoint: CGPoint,
        actionName: String,
        repeats: Int
    ) -> (action: String, count: Int)? {
        let altName = actionName.hasPrefix("AX") ? String(actionName.dropFirst(2)) : "AX\(actionName)"
        let app = AXUIElementCreateApplication(pid)

        var candidates: [(el: AXUIElement, rect: CGRect, matchedAction: String)] = []
        func walk(_ el: AXUIElement, depth: Int) {
            if depth > 14 || candidates.count >= 24 { return }
            var actionsRef: CFArray?
            if AXUIElementCopyActionNames(el, &actionsRef) == .success,
               let actions = actionsRef as? [String] {
                if let matched = actions.first(where: { $0 == actionName || $0 == altName }) {
                    var posRef: CFTypeRef?, sizeRef: CFTypeRef?
                    var pt = CGPoint.zero, sz = CGSize.zero
                    if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success, let p = posRef {
                        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
                    }
                    if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success, let s = sizeRef {
                        AXValueGetValue(s as! AXValue, .cgSize, &sz)
                    }
                    if sz.width >= 80 && sz.height >= 120 {
                        candidates.append((el, CGRect(origin: pt, size: sz), matched))
                    }
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for c in children {
                    walk(c, depth: depth + 1)
                }
            }
        }
        walk(app, depth: 0)
        guard !candidates.isEmpty else { return nil }

        // Prefer scrollable container containing the requested screenPoint; fallback to largest scrollable area.
        let picked = candidates
            .filter { $0.rect.contains(screenPoint) }
            .sorted { ($0.rect.width * $0.rect.height) > ($1.rect.width * $1.rect.height) }
            .first
            ?? candidates.sorted { ($0.rect.width * $0.rect.height) > ($1.rect.width * $1.rect.height) }.first!

        var okCount = 0
        for i in 0..<max(1, repeats) {
            if AXUIElementPerformAction(picked.el, picked.matchedAction as CFString) == .success {
                okCount += 1
            }
            if i + 1 < repeats { usleep(180_000) }
        }
        return okCount > 0 ? (picked.matchedAction, okCount) : nil
    }

    public static func scroll(window: MirrorWindowInfo, target: AppTargetConfig = .iphoneMirroringDefault, request: ScrollRequest) throws -> ActionReceipt {
        let localX = request.x ?? (request.normalized ? 0.5 : window.frame.width * 0.5)
        let localY = request.y ?? (request.normalized ? 0.55 : window.frame.height * 0.55)
        let resolved = try WindowLocator.resolvePoint(x: localX, y: localY, normalized: request.normalized, window: window)

        var dx = request.deltaX
        var dy = request.deltaY
        if let dir = request.direction?.lowercased() {
            // iPhone Mirroring turns each wheel pixel into only ~0.1 pt of scrolling, so the generic 45 px
            // default moved ~40 pt per call. Each iPhone scroll briefly takes over the screen, so make one
            // call count: 8 steps x 500 px ≈ half a screen.
            let floor = target.kind == .iphoneMirroring ? 500 : 45
            let magY = max(abs(dy), floor)
            let magX = max(abs(dx), floor)
            switch dir {
            case "down":
                dy = -magY; dx = 0
            case "up":
                dy = magY; dx = 0
            case "left":
                dx = magX; dy = 0
            case "right":
                dx = -magX; dy = 0
            default:
                throw MirrorUseError.invalidArgument("Unknown scroll direction: \(dir). Expected up|down|left|right.")
            }
        }

        let steps = max(1, min(request.steps, 100))
        let delayUs = UInt32(max(8, min(request.stepDelayMs, 500))) * 1000

        // Determine whether to use strict background postToPid scroll or activity-aware HID micro-burst.
        // Explicit request.allowFocusFallback overrides target.scrollMode.
        let useMicroBurst: Bool
        if let explicit = request.allowFocusFallback {
            useMicroBurst = explicit
        } else {
            switch target.scrollMode {
            case .background:
                useMicroBurst = false
            case .microBurst:
                useMicroBurst = true
            case .auto:
                useMicroBurst = (target.kind == .iphoneMirroring)
            }
        }

        if !useMicroBurst {
            // For Mac / iOS-on-Mac (UIKitForMac) apps, prefer native Accessibility page-scroll actions
            // (`AXScrollDownByPage` / `AXScrollUpByPage` / etc.) — 100% background, zero focus/cursor steal,
            // and works even when the window is occluded. Fall back to postToPid scrollWheel if no AX scroller exists.
            if target.kind != .iphoneMirroring,
               let axDir = axScrollActionName(dx: dx, dy: dy),
               let performed = tryAXScroll(pid: window.pid, screenPoint: resolved.screen, actionName: axDir, repeats: max(1, min(steps / 6, 5))) {
                return try withGuard(
                    action: "scroll",
                    detail: String(format: "app=%@ ax=%@ count=%d at=(%.1f, %.1f)", window.appId, performed.action, performed.count, resolved.local.x, resolved.local.y),
                    deliveryMethod: "AXScroll(pureBackground)"
                ) {
                    // Already executed cleanly inside tryAXScroll; keep guard telemetry consistent.
                }
            }

            return try withGuard(
                action: "scroll",
                detail: String(format: "app=%@ at=(%.1f, %.1f) dx=%d dy=%d steps=%d mode=background", window.appId, resolved.local.x, resolved.local.y, dx, dy, steps),
                deliveryMethod: "postToPid(backgroundScroll)"
            ) {
                ensureBackgroundActivated(window: window)
                let src = CGEventSource(stateID: .privateState)
                for i in 0..<steps {
                    guard let e = CGEvent(
                        scrollWheelEvent2Source: src,
                        units: .pixel,
                        wheelCount: 2,
                        wheel1: Int32(dy),
                        wheel2: Int32(dx),
                        wheel3: 0
                    ) else {
                        throw MirrorUseError.inputFailed("Failed to create scrollWheel CGEvent.")
                    }
                    e.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    e.location = resolved.local
                    e.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))
                    e.setIntegerValueField(fieldWindowNumber, value: Int64(window.windowID))
                    e.setIntegerValueField(fieldScrollIsContinuous, value: 1)
                    e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
                    e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
                    if request.usePhase {
                        let phase: Int64 = (steps == 1 || i == 0) ? 1 : (i == steps - 1 ? 4 : 2)
                        e.setIntegerValueField(fieldScrollPhase, value: phase)
                    }
                    e.postToPid(window.pid)
                    usleep(delayUs)
                }
            }
        }

        // Apple's ScreenContinuity requires the window to be active for scrollWheel forwarding.
        // We wait for a brief human typing/mouse lull, send the wheel burst in ~180ms, and atomically
        // restore both the exact cursor position and previous frontmost app.
        try ensurePermission()
        waitForHumanInputLull()

        let prevApp = NSWorkspace.shared.frontmostApplication
        let frontBefore = prevApp?.localizedName
        let savedCursor = WindowLocator.currentCursorLocation() ?? resolved.screen
        let wasFrontmost = (prevApp?.processIdentifier == window.pid)

        let src = CGEventSource(stateID: .hidSystemState)
        func movePointer(to point: CGPoint) {
            // A full-screen game can detach the mouse from the pointer, so a posted mouseMoved alone may
            // not move it; warping always does.
            CGWarpMouseCursorPosition(point)
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        func restore() {
            movePointer(to: savedCursor)
            if !wasFrontmost, let prev = prevApp {
                func prevFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == prev.processIdentifier }
                prev.activate(options: [])
                var waited = 0
                while !prevFront() && waited < 10 { usleep(15_000); waited += 1 }
                if !prevFront() {
                    // A background process's activate() can be refused (cooperative activation); the
                    // Accessibility attribute gives focus back reliably.
                    AXUIElementSetAttributeValue(AXUIElementCreateApplication(prev.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    waited = 0
                    while !prevFront() && waited < 20 { usleep(15_000); waited += 1 }
                }
                ensureBackgroundActivated(window: window)
            }
        }
        func isFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid }

        if !wasFrontmost, let mirrorApp = NSRunningApplication(processIdentifier: window.pid) {
            mirrorApp.activate(options: [])
            var waited = 0
            while !isFront() && waited < 12 { usleep(15_000); waited += 1 }
            if !isFront() {
                // Activation requests can be refused while another app (a full-screen game) holds focus;
                // Accessibility's AXFrontmost is honored more reliably.
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(window.pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                waited = 0
                while !isFront() && waited < 20 { usleep(15_000); waited += 1 }
            }
            usleep(25_000)
        }

        movePointer(to: resolved.screen)
        usleep(35_000)
        let winRect = CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height)
        let pointerInside = WindowLocator.currentCursorLocation().map { winRect.insetBy(dx: -1, dy: -1).contains($0) } ?? false
        guard isFront(), pointerInside else {
            restore()
            throw MirrorUseError.inputFailed(
                "Could not scroll: iPhone Mirroring " + (isFront() ? "is in front but the pointer could not be placed over it" : "could not be brought to the front")
                    + " (another app, such as a full-screen game, kept focus). iPhone Mirroring ignores background scrolling, "
                    + "so nothing was sent. Tap what is visible instead, or ask the person to leave full screen and try again."
            )
        }

        for i in 0..<steps {
            guard let ev = CGEvent(
                scrollWheelEvent2Source: src,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(dy),
                wheel2: Int32(dx),
                wheel3: 0
            ) else {
                throw MirrorUseError.inputFailed("Failed to create scrollWheel CGEvent.")
            }
            if request.usePhase {
                let phase: Int64 = (steps == 1 || i == 0) ? 1 : (i == steps - 1 ? 4 : 2)
                ev.setIntegerValueField(fieldScrollPhase, value: phase)
            }
            ev.location = resolved.screen
            ev.post(tap: .cghidEventTap)
            usleep(delayUs)
        }

        usleep(35_000)
        // Put the pointer and the previous app back; re-arm background routing for later clicks/typing.
        restore()

        let frontAfter = WindowLocator.frontmostAppName()
        let cursorAfter = WindowLocator.currentCursorLocation()
        return ActionReceipt(
            ok: true,
            action: "scroll",
            detail: String(format: "at=(%.1f, %.1f) dx=%d dy=%d steps=%d", resolved.local.x, resolved.local.y, dx, dy, steps),
            focusStolen: prevApp?.bundleIdentifier != WindowLocator.frontmostBundleID(),
            cursorMoved: ScreenCapturer.didCursorMove(before: savedCursor, after: cursorAfter),
            frontmostAppBefore: frontBefore,
            frontmostAppAfter: frontAfter,
            deliveryMethod: wasFrontmost ? "hidScroll(alreadyFront)" : "hidScrollMicroBurst(restored)"
        )
    }

    // MARK: - Background Unicode Typing (100% Background, Zero Clipboard Touch)

    /// NSEvent-synthesized key events are only safe for iPhone Mirroring. iOS apps on the Mac crash on
    /// them (uncaught exception in UIKit's Mac key bridge); they must use `typeTextViaAccessibility`.
    private static func requireIPhoneMirroringForSyntheticKeys(_ window: MirrorWindowInfo) throws {
        guard window.bundleId == MirrorUseVersion.bundleIdentifier else {
            throw MirrorUseError.inputFailed(
                "Refusing to send synthetic key events to \(window.appName): they can crash iOS-on-Mac apps. Use the Accessibility text path."
            )
        }
    }

    /// Splits text into key events for iPhone Mirroring. ASCII goes one key per character. Runs of other
    /// characters (Chinese, emoji, ...) go as one event of up to 16 UTF-16 units: iOS treats each such
    /// event as replaceable input, so sending "前程无忧" one character at a time leaves only "忧".
    static func typingUnits(_ text: String) -> [String] {
        var units: [String] = []
        var run = ""
        func flush() {
            if !run.isEmpty { units.append(run); run = "" }
        }
        for ch in text {
            if ch.isASCII {
                flush()
                units.append(String(ch))
            } else {
                if run.utf16.count + String(ch).utf16.count > 16 { flush() }
                run.append(ch)
            }
        }
        flush()
        return units
    }

    public static func typeText(window: MirrorWindowInfo, request: TypeRequest) throws -> ActionReceipt {
        try requireIPhoneMirroringForSyntheticKeys(window)
        let charDelayUs = UInt32(max(4, min(request.charDelayMs, 250))) * 1000
        let winID = Int(window.windowID)

        return try withGuard(
            action: "type",
            detail: "len=\(request.text.count) clearFirst=\(request.clearFirst) pressEnter=\(request.pressEnter)",
            deliveryMethod: "NSEvent.keyEvent+Unicode+postToPid"
        ) {
            ensureBackgroundActivated(window: window)
            if request.clearFirst {
                // Neither the Edit menu's Select All nor Cmd+A reaches iOS text fields (with a Chinese
                // keyboard on the phone, Cmd+A even starts pinyin input). On the phone Cmd+Delete deletes
                // only a word, Cmd+arrows don't move the caret and Shift+Cmd+Up doesn't select, while
                // plain Delete and Forward Delete work one character at a time. The tap that focused the
                // field may have put the caret anywhere, so delete forward, then backward, as many times as
                // there can be characters (both do nothing in an empty field).
                let deletes = min(max((request.clearLength ?? 30) + 6, 12), 120)
                let forwardDelete = String(UnicodeScalar(NSDeleteFunctionKey)!)
                for _ in 0..<deletes {
                    try sendNSEventKey(window: window, keyCode: 117, characters: forwardDelete, modifiers: [.function])
                    usleep(10_000)
                }
                for _ in 0..<deletes {
                    try sendNSEventKey(window: window, keyCode: 51, characters: "\u{7f}", modifiers: [])
                    usleep(10_000)
                }
            }

            for unit in typingUnits(request.text) {
                let ch: Character = unit.count == 1 ? unit.first! : "x"
                if unit.count == 1 && ch == "\n" {
                    try sendNSEventKey(window: window, keyCode: 36, characters: "\r", modifiers: [])
                    usleep(charDelayUs)
                    continue
                }
                if unit.count == 1 && ch == "\t" {
                    try sendNSEventKey(window: window, keyCode: 48, characters: "\t", modifiers: [])
                    usleep(charDelayUs)
                    continue
                }

                let str = unit
                let utf16 = Array(str.utf16)
                let ts = ProcessInfo.processInfo.systemUptime

                guard let down = NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: ts,
                    windowNumber: winID,
                    context: nil,
                    characters: str,
                    charactersIgnoringModifiers: str,
                    isARepeat: false,
                    keyCode: 0
                )?.cgEvent,
                let up = NSEvent.keyEvent(
                    with: .keyUp,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: ts + 0.015,
                    windowNumber: winID,
                    context: nil,
                    characters: str,
                    charactersIgnoringModifiers: str,
                    isARepeat: false,
                    keyCode: 0
                )?.cgEvent else {
                    throw MirrorUseError.inputFailed("Failed to construct unicode NSEvent.keyEvent.")
                }

                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                down.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))
                up.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))

                down.postToPid(window.pid)
                usleep(max(10_000, charDelayUs / 2))
                up.postToPid(window.pid)
                usleep(charDelayUs)
            }

            if request.pressEnter {
                usleep(35_000)
                try sendNSEventKey(window: window, keyCode: 36, characters: "\r", modifiers: [])
            }
        }
    }

    // MARK: - Background Key / Shortcut Delivery (AXMenuBar + NSEvent.keyEvent)

    public struct KeyCombo: Equatable, Sendable {
        public let keyCode: CGKeyCode
        public let flags: CGEventFlags

        public init(keyCode: CGKeyCode, flags: CGEventFlags) {
            self.keyCode = keyCode
            self.flags = flags
        }
    }

    /// Maps semantic iPhone Mirroring shortcuts to their macOS AXMenuBar items so they execute
    /// 100% silently in the background without stealing focus.
    private static let axMenuShortcutMap: [String: (menu: String, item: String)] = [
        "home": ("View", "Home Screen"),
        "cmd+1": ("View", "Home Screen"),
        "app_switcher": ("View", "App Switcher"),
        "switcher": ("View", "App Switcher"),
        "recents": ("View", "App Switcher"),
        "cmd+2": ("View", "App Switcher"),
        "spotlight": ("View", "Spotlight"),
        "search": ("View", "Spotlight"),
        "cmd+3": ("View", "Spotlight"),
        "control_center": ("View", "Control Center"),
        "controlcenter": ("View", "Control Center"),
        "cmd+a": ("Edit", "Select All"),
        "select_all": ("Edit", "Select All"),
        "cmd+c": ("Edit", "Copy"),
        "copy": ("Edit", "Copy"),
        "cmd+v": ("Edit", "Paste"),
        "paste": ("Edit", "Paste"),
        "cmd+x": ("Edit", "Cut"),
        "cut": ("Edit", "Cut"),
        "cmd+z": ("Edit", "Undo"),
        "undo": ("Edit", "Undo"),
        "cmd+shift+z": ("Edit", "Redo"),
        "redo": ("Edit", "Redo"),
    ]

    public static func pressMenuItem(pid: pid_t, menuName: String, itemName: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var mbRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &mbRef) == .success,
              let mbRef = mbRef else {
            return false
        }
        let menuBar = mbRef as! AXUIElement
        var menusRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &menusRef) == .success,
              let menus = menusRef as? [AXUIElement] else {
            return false
        }

        for menu in menus {
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(menu, kAXTitleAttribute as CFString, &titleRef)
            if (titleRef as? String) != menuName { continue }

            var submenusRef: CFTypeRef?
            AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &submenusRef)
            for submenu in (submenusRef as? [AXUIElement] ?? []) {
                var itemsRef: CFTypeRef?
                AXUIElementCopyAttributeValue(submenu, kAXChildrenAttribute as CFString, &itemsRef)
                for item in (itemsRef as? [AXUIElement] ?? []) {
                    var itemTitleRef: CFTypeRef?
                    AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &itemTitleRef)
                    if (itemTitleRef as? String) == itemName {
                        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                    }
                }
            }
        }
        return false
    }

    /// Typing for iOS-on-Mac and Mac apps. Never uses NSEvent-synthesized keys (they can crash UIKit apps):
    /// 1. writes the field's value through Accessibility and reads it back (UIKit / AppKit fields);
    /// 2. if the app ignores that (Flutter's hidden text proxy does), types with hardware-style key events;
    /// then submits with a hardware-style Return.
    public static func typeTextViaAccessibility(
        window: MirrorWindowInfo,
        element: AXUIElement?,
        request: TypeRequest
    ) throws -> ActionReceipt {
        var text = request.text
        var pressEnter = request.pressEnter
        if text.hasSuffix("\n") {
            text.removeLast()
            pressEnter = true
        }
        let field = element ?? AccessibilityText.focusedElement(pid: window.pid)
        guard let field else {
            throw MirrorUseError.inputFailed(
                "No focused text field found in \(window.appName). Use fill with a target (@ref, text=..., or x/y) on the input box."
            )
        }
        var method = "AXValue"
        let receipt = try withGuard(
            action: "type",
            detail: "len=\(text.count) clearFirst=\(request.clearFirst) pressEnter=\(pressEnter)",
            deliveryMethod: "AXValue|hardwareKeys"
        ) {
            do {
                try AccessibilityText.write(text, to: field, replace: request.clearFirst)
            } catch {
                method = "hardwareKeys"
                if request.clearFirst {
                    AccessibilityText.selectAll(in: field)
                    postHardwareKey(pid: window.pid, keyCode: 51, flags: [])
                }
                typeWithHardwareKeys(pid: window.pid, text: text, charDelayMs: request.charDelayMs)
                let now = AccessibilityText.value(of: field)
                if !text.isEmpty && !now.contains(text) {
                    throw MirrorUseError.inputFailed(
                        "\(window.appName) did not accept the text (field shows \"\(now.prefix(40))\"). Tap the input box first."
                    )
                }
            }
            if pressEnter {
                usleep(60_000)
                postHardwareKey(pid: window.pid, keyCode: 36, flags: [])
            }
        }
        return ActionReceipt(
            ok: receipt.ok, action: receipt.action, detail: receipt.detail,
            focusStolen: receipt.focusStolen, cursorMoved: receipt.cursorMoved,
            frontmostAppBefore: receipt.frontmostAppBefore, frontmostAppAfter: receipt.frontmostAppAfter,
            deliveryMethod: method + (pressEnter ? "+hardwareKey(Return)" : "")
        )
    }

    /// Unicode typing with keyboard events built like a real keyboard's (valid keyboard type and layout
    /// data). Safe for UIKit's Mac key bridge, unlike NSEvent-synthesized keys.
    static func typeWithHardwareKeys(pid: pid_t, text: String, charDelayMs: Int) {
        let source = CGEventSource(stateID: .hidSystemState)
        let gapUs = UInt32(max(8, min(charDelayMs, 250))) * 1000
        for ch in text {
            if ch == "\n" { postHardwareKey(pid: pid, keyCode: 36, flags: []); continue }
            if ch == "\t" { postHardwareKey(pid: pid, keyCode: 48, flags: []); continue }
            let utf16 = Array(String(ch).utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { continue }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            down.postToPid(pid)
            usleep(12_000)
            up.postToPid(pid)
            usleep(gapUs)
        }
    }

    /// Key event built like a real keyboard's (proper keyboard type and layout data), posted to the app.
    /// UIKit's Mac bridge can throw on NSEvent-synthesized keys, so iOS-on-Mac apps get these instead.
    static func postHardwareKey(pid: pid_t, keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        usleep(25_000)
        up.postToPid(pid)
        usleep(20_000)
    }

    public static func pressKey(window: MirrorWindowInfo, request: KeyRequest, hardwareEvents: Bool = false) throws -> ActionReceipt {
        let norm = request.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let count = max(1, min(request.repeatCount, 100))

        // Prefer 100% background AXMenuBar invocation for supported View/Edit menu shortcuts.
        if let menuTarget = axMenuShortcutMap[norm] {
            return try withGuard(
                action: "key",
                detail: "key=\(request.key) menu=\(menuTarget.menu)->\(menuTarget.item) repeat=\(count)",
                deliveryMethod: "AXMenuBar(AXPress)"
            ) {
                for i in 0..<count {
                    guard pressMenuItem(pid: window.pid, menuName: menuTarget.menu, itemName: menuTarget.item) else {
                        throw MirrorUseError.inputFailed("AXMenuBar item '\(menuTarget.menu) -> \(menuTarget.item)' failed.")
                    }
                    if i + 1 < count { usleep(80_000) }
                }
            }
        }

        let combo = try parseKeySpec(request.key)
        let mods = nsModifierFlags(from: combo.flags)
        let chars = characterString(for: combo.keyCode)

        return try withGuard(
            action: "key",
            detail: "key=\(request.key) keyCode=\(combo.keyCode) repeat=\(count)",
            deliveryMethod: hardwareEvents ? "hardwareKey+postToPid" : "NSEvent.keyEvent+postToPid"
        ) {
            if hardwareEvents {
                // UIKit only routes keys to a field that is first responder; re-assert it via Accessibility.
                if let field = AccessibilityText.focusedElement(pid: window.pid) {
                    AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    usleep(30_000)
                }
            } else {
                ensureBackgroundActivated(window: window)
            }
            for i in 0..<count {
                if hardwareEvents {
                    postHardwareKey(pid: window.pid, keyCode: combo.keyCode, flags: combo.flags)
                } else {
                    try sendNSEventKey(window: window, keyCode: combo.keyCode, characters: chars, modifiers: mods)
                }
                if i + 1 < count {
                    usleep(45_000)
                }
            }
        }
    }

    private static func sendNSEventKey(
        window: MirrorWindowInfo,
        keyCode: CGKeyCode,
        characters: String,
        modifiers: NSEvent.ModifierFlags
    ) throws {
        try requireIPhoneMirroringForSyntheticKeys(window)
        let ts = ProcessInfo.processInfo.systemUptime
        let winID = Int(window.windowID)
        guard let down = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ts,
            windowNumber: winID,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )?.cgEvent,
        let up = NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ts + 0.025,
            windowNumber: winID,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )?.cgEvent else {
            throw MirrorUseError.inputFailed("Failed to create NSEvent.keyEvent for keyCode=\(keyCode).")
        }
        down.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))
        up.setIntegerValueField(fieldTargetUnixPID, value: Int64(window.pid))
        down.postToPid(window.pid)
        usleep(25_000)
        up.postToPid(window.pid)
        usleep(20_000)
    }

    private static func nsModifierFlags(from flags: CGEventFlags) -> NSEvent.ModifierFlags {
        var out: NSEvent.ModifierFlags = []
        if flags.contains(.maskCommand) { out.insert(.command) }
        if flags.contains(.maskShift) { out.insert(.shift) }
        if flags.contains(.maskAlternate) { out.insert(.option) }
        if flags.contains(.maskControl) { out.insert(.control) }
        return out
    }

    private static func characterString(for keyCode: CGKeyCode) -> String {
        switch keyCode {
        case 36: return "\r"
        case 48: return "\t"
        case 49: return " "
        case 51: return "\u{7f}"
        case 53: return "\u{1b}"
        case 123: return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case 124: return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case 125: return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case 126: return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        default: return ""
        }
    }

    public static func parseKeySpec(_ rawSpec: String) throws -> KeyCombo {
        let normalized = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            throw MirrorUseError.invalidArgument("Key specification cannot be empty.")
        }

        switch normalized {
        case "home":
            return KeyCombo(keyCode: 18, flags: .maskCommand)
        case "app_switcher", "switcher", "recents", "appswitcher":
            return KeyCombo(keyCode: 19, flags: .maskCommand)
        case "spotlight", "search":
            return KeyCombo(keyCode: 20, flags: .maskCommand)
        default:
            break
        }

        let parts = normalized.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last, !keyName.isEmpty else {
            throw MirrorUseError.invalidArgument("Invalid key specification: \(rawSpec)")
        }

        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "meta", "super", "⌘":
                flags.insert(.maskCommand)
            case "shift", "⇧":
                flags.insert(.maskShift)
            case "alt", "opt", "option", "⌥":
                flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃":
                flags.insert(.maskControl)
            default:
                throw MirrorUseError.invalidArgument("Unknown modifier '\(mod)' in '\(rawSpec)'.")
            }
        }

        guard let code = keyCodeMap[keyName] else {
            throw MirrorUseError.invalidArgument("Unknown key '\(keyName)' in '\(rawSpec)'.")
        }
        return KeyCombo(keyCode: code, flags: flags)
    }

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40,
        "n": 45, "m": 46,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
        "=": 24, "-": 27, "]": 30, "[": 33, "'": 39, ";": 41, "\\": 42, ",": 43, "/": 44, ".": 47, "`": 50,
        "return": 36, "enter": 36,
        "tab": 48,
        "space": 49,
        "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53,
        "forward_delete": 117, "fwd_delete": 117,
        "home_key": 115, "end": 119,
        "page_up": 116, "pageup": 116,
        "page_down": 121, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]
}
