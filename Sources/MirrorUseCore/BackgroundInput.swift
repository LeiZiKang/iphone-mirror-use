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

        // Make the window main/focused only when the app has just this one window (iPhone Mirroring,
        // iOS apps). With several (Xcode projects) that would switch the main window under whoever
        // is using another one.
        let windowCount = (AccessibilitySnapshot.attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0
        if windowCount <= 1, let axWin = AccessibilitySnapshot.windowElement(for: window) {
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

    // MARK: - Menu commands for Mac apps (any depth, aimed at one window)

    private static func axAttr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v as AnyObject? : nil
    }

    static func normalizedMenuTitle(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while t.hasSuffix("…") || t.hasSuffix(".") { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Items one level below a menu bar, menu bar item or menu item (through its submenu).
    private static func menuChildren(_ element: AXUIElement) -> [AXUIElement] {
        let role = axAttr(element, kAXRoleAttribute) as? String ?? ""
        let kids = axAttr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        if role == "AXMenuBar" || role == "AXMenu" { return kids }
        return kids.first.map { axAttr($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] } ?? []
    }

    /// Finds a menu item by path ("Product > Build", "Editor > Canvas > Refresh Canvas").
    static func menuItem(pid: pid_t, path: String) throws -> (item: AXUIElement, titles: [String]) {
        let parts = path.split(separator: ">").map { String($0) }.filter { !normalizedMenuTitle($0).isEmpty }
        guard parts.count >= 2 else {
            throw MirrorUseError.invalidArgument("A menu path needs a menu and an item, e.g. \"Product > Build\".")
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let barRef = axAttr(app, kAXMenuBarAttribute), CFGetTypeID(barRef) == AXUIElementGetTypeID() else {
            throw MirrorUseError.inputFailed("This app has no menu bar Accessibility can read.")
        }
        var current = barRef as! AXUIElement // swiftlint:disable:this force_cast
        var titles: [String] = []
        for part in parts {
            let items = menuChildren(current)
            let want = normalizedMenuTitle(part)
            guard let hit = items.first(where: { normalizedMenuTitle(axAttr($0, kAXTitleAttribute) as? String ?? "") == want }) else {
                let names = items.compactMap { axAttr($0, kAXTitleAttribute) as? String }.filter { !$0.isEmpty }
                let place = titles.isEmpty ? "" : " under \"\(titles.joined(separator: " > "))\""
                throw MirrorUseError.invalidArgument(
                    "No menu item \"\(part.trimmingCharacters(in: .whitespaces))\"\(place). " + (names.isEmpty
                        ? "That menu is empty from the background: the app fills it only when it is opened on screen. Use a button in the window instead."
                        : "Available: " + names.prefix(40).joined(separator: ", "))
                )
            }
            current = hit
            titles.append(axAttr(hit, kAXTitleAttribute) as? String ?? part)
        }
        return (current, titles)
    }

    /// The menu item whose keyboard shortcut is `combo` (e.g. Cmd+B -> Product > Build), if any.
    static func menuItem(pid: pid_t, shortcut combo: KeyCombo) -> (item: AXUIElement, titles: [String])? {
        guard combo.flags.contains(.maskCommand) || combo.flags.contains(.maskControl),
              let char = keyCharacter(for: combo.keyCode)?.uppercased() else { return nil }
        var wantMods = 0
        if combo.flags.contains(.maskShift) { wantMods |= 1 }
        if combo.flags.contains(.maskAlternate) { wantMods |= 2 }
        if combo.flags.contains(.maskControl) { wantMods |= 4 }
        if !combo.flags.contains(.maskCommand) { wantMods |= 8 }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let barRef = axAttr(app, kAXMenuBarAttribute), CFGetTypeID(barRef) == AXUIElementGetTypeID() else { return nil }
        var stack: [(AXUIElement, [String], Int)] = [(barRef as! AXUIElement, [], 0)] // swiftlint:disable:this force_cast
        let deadline = Date().addingTimeInterval(1.0)
        while let (el, path, depth) = stack.popLast(), Date() < deadline {
            for child in menuChildren(el) {
                let title = axAttr(child, kAXTitleAttribute) as? String ?? ""
                if depth > 0, let c = axAttr(child, "AXMenuItemCmdChar") as? String, c.uppercased() == char,
                   ((axAttr(child, "AXMenuItemCmdModifiers") as? NSNumber)?.intValue ?? 0) == wantMods {
                    return (child, path + [title])
                }
                if depth < 3, !title.isEmpty { stack.append((child, path + [title], depth + 1)) }
            }
        }
        return nil
    }

    private static func keyCharacter(for keyCode: CGKeyCode) -> String? {
        keyCodeMap.first { $0.value == keyCode && $0.key.count == 1 }?.key
    }

    /// Presses a menu item on behalf of one window. Menu commands act on the app's main window, so
    /// when the app has several (Xcode projects) and another one is main, this window is made main for
    /// the press and the previous one restored afterwards; the app stays in the background. Refused
    /// while the person is using the app in front, since that would switch the window they are in.
    /// Presses a menu item by path ("Product > Build") for `window`. The app is made to treat the
    /// window as its active one first: menus read while it is inactive validate (and cache) items as
    /// disabled, so the lookup happens only afterwards.
    public static func pressMenu(window: MirrorWindowInfo, path: String) throws -> ActionReceipt {
        try withMainWindow(window) {
            usleep(60_000)
            let found = try menuItem(pid: window.pid, path: path)
            return try pressFoundMenuItem(found.item, titles: found.titles, window: window, via: "")
        }
    }

    /// A key for a Mac app: a shortcut that belongs to a menu item (Cmd+B -> Product > Build) presses
    /// that item for `window`; any other key is posted while `window` is the app's active window.
    public static func pressKeyInMacApp(window: MirrorWindowInfo, request: KeyRequest) throws -> ActionReceipt {
        try withMainWindow(window) {
            usleep(60_000)
            if let combo = try? parseKeySpec(request.key), let found = menuItem(pid: window.pid, shortcut: combo) {
                return try pressFoundMenuItem(found.item, titles: found.titles, window: window, via: "shortcut \(request.key)")
            }
            return try pressKey(window: window, request: request, hardwareEvents: true)
        }
    }

    private static func pressFoundMenuItem(_ item: AXUIElement, titles: [String], window: MirrorWindowInfo, via: String) throws -> ActionReceipt {
        if ProcessInfo.processInfo.environment["MIRROR_USE_MENU_DEBUG"] != nil {
            fputs("[menu] main=\(AccessibilitySnapshot.mainWindowID(pid: window.pid).map(String.init) ?? "nil") target=\(window.windowID) "
                  + "enabled=\(String(describing: axAttr(item, kAXEnabledAttribute)))\n", stderr)
        }
        if let enabled = axAttr(item, kAXEnabledAttribute) as? Bool, !enabled {
            throw MirrorUseError.inputFailed("Menu item \"\(titles.joined(separator: " > "))\" is disabled for this window right now.")
        }
        return try withGuard(
            action: "menu",
            detail: "\(titles.joined(separator: " > ")) window=\"\(window.title)\"" + (via.isEmpty ? "" : " (\(via))"),
            deliveryMethod: "AXMenu(AXPress)"
        ) {
            guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
                throw MirrorUseError.inputFailed("Pressing \"\(titles.joined(separator: " > "))\" failed.")
            }
        }
    }

    /// Fails when another window of the app shows a modal dialog: the app would swallow the command.
    static func refuseIfBlockedByDialog(_ window: MirrorWindowInfo) throws {
        if let dialog = AccessibilitySnapshot.blockingDialog(for: window) {
            throw MirrorUseError.inputFailed(
                "\(window.appName) is showing a dialog that blocks commands in its other windows (window \(dialog.windowID)): \"\(dialog.text)\". "
                    + "It may belong to someone else's work: ask the person before answering it."
            )
        }
    }

    /// Whether the person is working in this app right now: it is frontmost, or one of its helper
    /// processes is (Xcode's open/save panels run as "Xcode Service").
    static func appIsInUse(_ window: MirrorWindowInfo) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        if front.processIdentifier == window.pid { return true }
        let name = front.localizedName ?? ""
        return !window.appName.isEmpty && name.range(of: window.appName, options: .caseInsensitive) != nil
    }

    /// Tells a background app it was activated or deactivated (its own AppKit state only; the window
    /// server and the frontmost app are untouched), so it has a key window for menu commands and keys.
    static func postAppKitActivation(pid: pid_t, activated: Bool) {
        let subtype = activated ? NSEvent.EventSubtype.applicationActivated : NSEvent.EventSubtype.applicationDeactivated
        guard let event = NSEvent.otherEvent(
            with: .appKitDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, subtype: Int16(subtype.rawValue), data1: 0, data2: 0
        )?.cgEvent else { return }
        event.setIntegerValueField(fieldTargetUnixPID, value: Int64(pid))
        event.postToPid(pid)
        usleep(50_000)
    }

    /// Really brings the app forward with this window as its active one for `body` (some commands,
    /// like Xcode's Build and Run, only run while the app is in front), then gives the previous app
    /// and the app's previous main window back. Waits for a pause in the person's typing and mouse
    /// first; the takeover lasts a few hundred milliseconds. Returns whether focus went back.
    public static func withForegroundWindow<T>(_ window: MirrorWindowInfo, _ body: () throws -> T) throws -> (value: T, restored: Bool) {
        let app = AXUIElementCreateApplication(window.pid)
        try refuseIfBlockedByDialog(window)
        let windowCount = (axAttr(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0
        let otherIsMain = windowCount > 1 && AccessibilitySnapshot.mainWindowID(pid: window.pid) != window.windowID
        if appIsInUse(window) {
            if otherIsMain {
                throw MirrorUseError.inputFailed(
                    "\(window.appName) is in front and another of its windows is active; bringing this one forward would switch "
                        + "the window the person is using. Ask the person."
                )
            }
            return (try body(), true) // already in front with this window
        }
        guard let target = AccessibilitySnapshot.windowElement(for: window) else {
            throw MirrorUseError.inputFailed("Could not find this window through Accessibility.")
        }
        waitForHumanInputLull()
        let prevApp = NSWorkspace.shared.frontmostApplication
        var previousMain: AXUIElement?
        if otherIsMain, let main = axAttr(app, kAXMainWindowAttribute), CFGetTypeID(main) == AXUIElementGetTypeID() {
            previousMain = (main as! AXUIElement) // swiftlint:disable:this force_cast
        }
        func isFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid }
        func giveBack() -> Bool {
            if let previousMain {
                AXUIElementSetAttributeValue(previousMain, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            guard let prev = prevApp, prev.processIdentifier != window.pid else { return true }
            func prevFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == prev.processIdentifier }
            prev.activate(options: [])
            var waited = 0
            while !prevFront() && waited < 10 { usleep(15_000); waited += 1 }
            if !prevFront() {
                AXUIElementSetAttributeValue(AXUIElementCreateApplication(prev.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                waited = 0
                while !prevFront() && waited < 20 { usleep(15_000); waited += 1 }
            }
            return prevFront()
        }

        AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: window.pid)?.activate(options: [])
        var waited = 0
        while !isFront() && waited < 12 { usleep(15_000); waited += 1 }
        if !isFront() {
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            waited = 0
            while !isFront() && waited < 20 { usleep(15_000); waited += 1 }
        }
        AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        usleep(80_000)
        guard isFront(), AccessibilitySnapshot.mainWindowID(pid: window.pid) == window.windowID || windowCount <= 1 else {
            let restored = giveBack()
            throw MirrorUseError.inputFailed(
                "Could not bring \(window.appName) forward with this window (another app kept focus)" + (restored ? "." : "; focus may not be back where it was.")
            )
        }
        let value: T
        do {
            value = try body()
        } catch {
            usleep(150_000)
            _ = giveBack()
            throw error
        }
        usleep(250_000) // let the command start before handing focus back
        return (value, giveBack())
    }

    private static func foregroundReceipt(_ r: ActionReceipt, restored: Bool) -> ActionReceipt {
        let base = ActionReceipt(
            ok: r.ok, action: r.action, detail: r.detail, focusStolen: !restored, cursorMoved: r.cursorMoved,
            frontmostAppBefore: r.frontmostAppBefore, frontmostAppAfter: WindowLocator.frontmostAppName(),
            deliveryMethod: r.deliveryMethod + "+briefForeground", matchedItem: r.matchedItem
        )
        return restored ? base : base.with(warning: "Focus did not go back to the person's app after the brief takeover.")
    }

    /// `pressMenu` / `pressKeyInMacApp` with the app briefly in front.
    public static func pressMenuInForeground(window: MirrorWindowInfo, path: String) throws -> ActionReceipt {
        let (r, restored) = try withForegroundWindow(window) {
            usleep(60_000)
            let found = try menuItem(pid: window.pid, path: path)
            return try pressFoundMenuItem(found.item, titles: found.titles, window: window, via: "")
        }
        return foregroundReceipt(r, restored: restored)
    }

    public static func pressKeyInMacAppForeground(window: MirrorWindowInfo, request: KeyRequest) throws -> ActionReceipt {
        let (r, restored) = try withForegroundWindow(window) {
            usleep(60_000)
            if let combo = try? parseKeySpec(request.key), let found = menuItem(pid: window.pid, shortcut: combo) {
                return try pressFoundMenuItem(found.item, titles: found.titles, window: window, via: "shortcut \(request.key)")
            }
            return try pressKey(window: window, request: request, hardwareEvents: true)
        }
        return foregroundReceipt(r, restored: restored)
    }

    public static func inForeground(window: MirrorWindowInfo, _ body: () throws -> ActionReceipt) throws -> ActionReceipt {
        let (r, restored) = try withForegroundWindow(window, body)
        return foregroundReceipt(r, restored: restored)
    }

    /// Menu commands and keys go to an app's key / main window. For a background app this window is
    /// made its active one for `body` (an AppKit activation event plus AXMain / AXFocused), and the
    /// previous main window and inactive state are restored afterwards; the frontmost app never
    /// changes. Refused while the person is using the app in front with another of its windows,
    /// since that would switch the window they are in.
    public static func withMainWindow<T>(
        _ window: MirrorWindowInfo,
        refuseWhileInUse: Bool = true,
        restoreDelayUs: UInt32 = 400_000,
        _ body: () throws -> T
    ) throws -> T {
        let app = AXUIElementCreateApplication(window.pid)
        try refuseIfBlockedByDialog(window)
        let windowCount = (axAttr(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0
        let otherIsMain = windowCount > 1 && AccessibilitySnapshot.mainWindowID(pid: window.pid) != window.windowID
        if appIsInUse(window) {
            // The app is really active (the person is in it): it processes the action as it is.
            if otherIsMain, refuseWhileInUse {
                throw MirrorUseError.inputFailed(
                    "\(window.appName) is in front and another of its windows is active; a menu command or key now would act on "
                        + "the window the person is using. Use a button in this window, or ask the person."
                )
            }
            return try body() // already the app's active window
        }
        guard let target = AccessibilitySnapshot.windowElement(for: window) else {
            throw MirrorUseError.inputFailed("Could not find this window through Accessibility.")
        }
        var previousMain: AXUIElement?
        if otherIsMain, let main = axAttr(app, kAXMainWindowAttribute), CFGetTypeID(main) == AXUIElementGetTypeID() {
            previousMain = (main as! AXUIElement) // swiftlint:disable:this force_cast
        }
        postAppKitActivation(pid: window.pid, activated: true)
        AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        defer {
            usleep(restoreDelayUs) // let the command pick up this window before handing things back
            if let previousMain {
                AXUIElementSetAttributeValue(previousMain, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(previousMain, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            postAppKitActivation(pid: window.pid, activated: false)
        }
        if windowCount > 1 {
            var waited = 0
            while AccessibilitySnapshot.mainWindowID(pid: window.pid) != window.windowID && waited < 20 {
                usleep(15_000); waited += 1
            }
            guard AccessibilitySnapshot.mainWindowID(pid: window.pid) == window.windowID else {
                throw MirrorUseError.inputFailed("Could not make \"\(window.title)\" the active window.")
            }
        }
        // Edit commands (Select All, Copy, Undo) need a focused text view in the window; give it the
        // window's own text field or editor when nothing in it has focus.
        let focusedHere = AccessibilityText.focusedElement(pid: window.pid).map { AccessibilitySnapshot.belongs($0, to: window) } ?? false
        if !focusedHere, let field = AccessibilityText.typingTarget(in: window) {
            AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            usleep(30_000)
        }
        return try body()
    }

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
        let field = element ?? AccessibilityText.typingTarget(in: window)
        guard let field else {
            throw MirrorUseError.inputFailed(
                "No focused text field found in this \(window.appName) window. Use fill with a target (@ref, text=..., or x/y) on the input box."
            )
        }
        // Hardware-style keys (the fallback, and Return) go to the app's active window; with several
        // windows they must not land in another one.
        let app = AXUIElementCreateApplication(window.pid)
        let otherWindowActive = ((axAttr(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0) > 1
            && AccessibilitySnapshot.mainWindowID(pid: window.pid) != window.windowID
        var method = "AXValue"
        let receipt = try withGuard(
            action: "type",
            detail: "len=\(text.count) clearFirst=\(request.clearFirst) pressEnter=\(pressEnter)",
            deliveryMethod: "AXValue|hardwareKeys"
        ) {
            do {
                try AccessibilityText.write(text, to: field, replace: request.clearFirst)
            } catch {
                if otherWindowActive {
                    throw MirrorUseError.inputFailed(
                        "\(window.appName) did not accept the text through Accessibility, and typing keys would reach its other, active window. \(error.localizedDescription)"
                    )
                }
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
                if otherWindowActive {
                    try withMainWindow(window) { postHardwareKey(pid: window.pid, keyCode: 36, flags: []) }
                } else {
                    postHardwareKey(pid: window.pid, keyCode: 36, flags: [])
                }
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
