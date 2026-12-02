import ApplicationServices
import CoreGraphics
import Foundation

/// Reads labeled controls (buttons, tabs, text fields, ...) from an iOS-on-Mac or Mac app's
/// Accessibility tree, to merge into the OCR snapshot. It finds what OCR cannot: icon-only buttons
/// ("icon re close"), faint placeholders ("搜索职位/公司"), and tab bars, and it tells the agent which
/// text is actually tappable. It runs alongside OCR, so it adds no wall time.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

public enum AccessibilitySnapshot {
    /// The window-server id of an AX window (private but long-stable SPI; nil if unavailable).
    public static func windowID(of element: AXUIElement) -> UInt32? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
    }

    /// The app's main window id (the window its menu commands act on).
    public static func mainWindowID(pid: pid_t) -> UInt32? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let main = attribute(app, kAXMainWindowAttribute), CFGetTypeID(main) == AXUIElementGetTypeID() else { return nil }
        return windowID(of: main as! AXUIElement) // swiftlint:disable:this force_cast
    }

    /// The AX element of exactly this window. Windows of one app can share a frame (Xcode projects),
    /// so match by window id; the frame is only a fallback.
    public static func windowElement(for window: MirrorWindowInfo) -> AXUIElement? {
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        if let exact = windows.first(where: { windowID(of: $0) == window.windowID }) { return exact }
        let winRect = CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height)
        return windows.first { frame($0).map { abs($0.minX - winRect.minX) < 4 && abs($0.minY - winRect.minY) < 4 } ?? false }
            ?? (windows.count == 1 ? windows.first : nil)
    }

    /// Frames (screen points) of the modal dialogs an app is showing. Matched by frame because one
    /// alert can own more than one window-server window.
    public static func modalWindowFrames(pid: pid_t) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
            .filter { (attribute($0, kAXModalAttribute) as? Bool) == true }
            .compactMap { frame($0) }
    }

    /// A modal dialog the app is showing in another window (Xcode's "file changed on disk" alert, an
    /// app-modal open panel). While it is up the app ignores commands for its other windows.
    /// Returns its window id and the first lines of its text.
    public static func blockingDialog(for window: MirrorWindowInfo) -> (windowID: UInt32, text: String)? {
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        for w in attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            guard (attribute(w, kAXModalAttribute) as? Bool) == true, let id = windowID(of: w), id != window.windowID else { continue }
            var lines: [String] = []
            var stack = [w]
            var visited = 0
            while let el = stack.popLast(), visited < 200, lines.count < 4 {
                visited += 1
                if (attribute(el, kAXRoleAttribute) as? String) == "AXStaticText",
                   let t = (attribute(el, kAXValueAttribute) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    lines.append(t)
                }
                stack.append(contentsOf: (attribute(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed())
            }
            return (id, lines.joined(separator: " ").prefix(200).description)
        }
        return nil
    }

    /// Whether an element sits in the given window (unknown counts as yes).
    public static func belongs(_ element: AXUIElement, to window: MirrorWindowInfo) -> Bool {
        guard let w = attribute(element, kAXWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID(),
              let id = windowID(of: w as! AXUIElement) else { return true } // swiftlint:disable:this force_cast
        return id == window.windowID
    }

    static let controlRoles: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXTextField", "AXTextArea", "AXSearchField",
        "AXComboBox", "AXLink", "AXPopUpButton", "AXMenuButton", "AXSlider", "AXSwitch", "AXTab", "AXSecureTextField",
    ]
    private static let roleNames: [String: String] = [
        "AXButton": "button", "AXRadioButton": "tab", "AXCheckBox": "checkbox", "AXTextField": "input",
        "AXTextArea": "input", "AXSearchField": "input", "AXComboBox": "input", "AXLink": "link",
        "AXPopUpButton": "menu", "AXMenuButton": "menu", "AXSlider": "slider", "AXSwitch": "switch", "AXTab": "tab",
        "AXSecureTextField": "password",
    ]

    /// The role shown in snapshots; password fields are `password`, so typing into them isn't logged as text.
    static func roleName(_ role: String, subrole: String?) -> String? {
        if AccessibilityText.isSecureTextField(role: role, subrole: subrole) { return "password" }
        return roleNames[role]
    }

    public struct Control: Sendable {
        public let label: String
        public let role: String
        public let box: RectDTO // window-local points
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as AnyObject?
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let p = attribute(element, kAXPositionAttribute), let s = attribute(element, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin) // swiftlint:disable:this force_cast
        AXValueGetValue(s as! AXValue, .cgSize, &size) // swiftlint:disable:this force_cast
        return CGRect(origin: origin, size: size)
    }

    private static func label(of element: AXUIElement, role: String) -> String? {
        var keys = [kAXTitleAttribute as String, kAXDescriptionAttribute as String]
        if role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" || role == "AXComboBox" {
            keys = [kAXValueAttribute as String, "AXPlaceholderValue"] + keys
        } else if role == "AXStaticText" {
            keys.append(kAXValueAttribute as String)
        }
        for key in keys {
            if let s = attribute(element, key) as? String {
                let t = s.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    /// Labeled controls inside `window`, in window-local coordinates. Bounded by `budget` seconds.
    public static func controls(in window: MirrorWindowInfo, budget: TimeInterval = 0.6) -> [Control] {
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let winRect = CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height)
        guard let root = windowElement(for: window) else { return [] }

        let deadline = Date().addingTimeInterval(budget)
        var out: [Control] = []
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while let (el, depth) = stack.popLast(), visited < 2_000, Date() < deadline {
            visited += 1
            let role = attribute(el, kAXRoleAttribute) as? String ?? ""
            var text = controlRoles.contains(role) ? label(of: el, role: role) : nil
            if text == nil, iconRoles.contains(role), let f = frame(el), (10...64).contains(f.width), (10...64).contains(f.height),
               label(of: el, role: role) == nil, hasPress(el) {
                text = iconLabel // unlabeled icon button, e.g. a Flutter app's back arrow
            }
            if let text, let f = frame(el),
               f.width >= 6, f.height >= 6, winRect.intersects(f) {
                let local = f.offsetBy(dx: -winRect.minX, dy: -winRect.minY).intersection(
                    CGRect(origin: .zero, size: winRect.size)
                )
                // Skip the title bar's own buttons (close / zoom) and degenerate boxes.
                if local.minY >= 28, local.width >= 6, local.height >= 6 {
                    out.append(Control(
                        label: text,
                        role: text == iconLabel ? "button"
                            : (roleName(role, subrole: attribute(el, kAXSubroleAttribute) as? String) ?? "control"),
                        box: RectDTO(x: Double(local.minX), y: Double(local.minY), width: Double(local.width), height: Double(local.height))
                    ))
                }
            }
            if depth < 40, let kids = attribute(el, kAXChildrenAttribute) as? [AXUIElement] {
                for k in kids.reversed() { stack.append((k, depth + 1)) }
            }
        }
        return out
    }

    private static let notPressable: Set<String> = [
        "AXApplication", "AXWindow", "AXScrollArea", "AXSheet", "AXMenuBar", "AXSplitGroup", "AXWebArea",
    ]
    private static let iconRoles: Set<String> = ["AXGenericElement", "AXImage", "AXButton"]
    /// Snapshot label for a pressable control that has no text of its own.
    public static let iconLabel = "icon"

    private static func hasPress(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let actions = names as? [String] else { return false }
        return actions.contains(kAXPressAction as String)
    }

    public struct Pressable {
        public let element: AXUIElement
        public let role: String
        public let label: String?
        public let frame: CGRect // window-local
    }

    /// Lowercased, without spaces, separators or object-replacement characters, so OCR text and an
    /// Accessibility label can be compared.
    static func normalized(_ s: String) -> String {
        let drop: Set<Character> = ["\u{FFFC}", "・", "·", "•", "｜", "|", "＞", ">", "〉", "✕", "×"]
        return String(s.lowercased().filter { !$0.isWhitespace && !drop.contains($0) })
    }

    /// Whether a control's Accessibility label is the text the agent asked to tap. A card's label holds
    /// all its lines, so a line contained in it matches; small OCR misreads are tolerated.
    public static func labelMatches(_ label: String?, expected: String) -> Bool {
        let want = normalized(expected)
        guard let label, !want.isEmpty else { return false }
        let have = normalized(label)
        guard !have.isEmpty else { return false }
        if have.contains(want) || (have.count >= 2 && want.contains(have)) { return true }
        let lines = label.split(whereSeparator: \.isNewline).map { normalized(String($0)) }.filter { !$0.isEmpty }
        return (lines + [have]).contains { MirrorEngine.textSimilarity(want, $0) >= 0.6 }
    }

    private static func isUsable(_ role: String, frame f: CGRect, window: CGRect) -> Bool {
        guard !notPressable.contains(role), f.width >= 1, f.height >= 1 else { return false }
        // Off-screen pages of a pager (Maimai keeps every page in the tree) and full-window wrappers
        // are never what a tap means.
        guard window.contains(CGPoint(x: f.midX, y: f.midY)) else { return false }
        return f.width * f.height <= 0.6 * window.width * window.height
    }

    private static func accept(_ p: Pressable, expected: String?) -> Bool {
        guard let expected, !normalized(expected).isEmpty else { return true }
        if labelMatches(p.label, expected: expected) { return true }
        // An unlabeled small control (an icon under the tapped glyph) is fine; a labeled control that
        // says something else is not: that is how a hidden ad got pressed instead of a tab.
        return p.label == nil && p.frame.width <= 100 && p.frame.height <= 100
    }

    /// The control to press for a tap at a window-local point: the hit element or one of its nearest
    /// ancestors, else the smallest on-screen pressable element containing the point (Flutter apps
    /// report an overlapping scroll area from hit-testing, while the cards themselves are pressable).
    /// With `expectedLabel` (the text the agent targeted) a control whose label says something else is
    /// never pressed. Works on any display and while other windows cover this one.
    public static func pressableElement(at local: CGPoint, in window: MirrorWindowInfo, expectedLabel: String? = nil) -> Pressable? {
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let winRect = CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height)
        let localWin = CGRect(origin: .zero, size: winRect.size)
        func toLocal(_ f: CGRect) -> CGRect { f.offsetBy(dx: -winRect.minX, dy: -winRect.minY) }

        // Hit-testing alone is not enough: a list scrolled under a pinned tab bar answers with the
        // hidden card, and Flutter answers with an overlapping scroll area. So take the smallest
        // pressable, on-screen element containing the point, with the hit element as one candidate.
        var best: Pressable?
        func consider(_ el: AXUIElement, role: String, frame f: CGRect) {
            guard isUsable(role, frame: f, window: localWin), hasPress(el) else { return }
            let p = Pressable(element: el, role: role, label: label(of: el, role: role), frame: f)
            guard accept(p, expected: expectedLabel) else { return }
            if best.map({ f.width * f.height < $0.frame.width * $0.frame.height }) ?? true { best = p }
        }
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app, Float(winRect.minX + local.x), Float(winRect.minY + local.y), &hit) == .success,
           var current = hit, belongs(current, to: window) {
            for _ in 0..<6 {
                let role = attribute(current, kAXRoleAttribute) as? String ?? ""
                if role == "AXWindow" || role == "AXApplication" { break }
                if let f = frame(current).map(toLocal) { consider(current, role: role, frame: f) }
                if best != nil { break }
                guard let parent = attribute(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                current = parent as! AXUIElement // swiftlint:disable:this force_cast
            }
        }

        guard let root = windowElement(for: window) else { return best }
        let deadline = Date().addingTimeInterval(0.8)
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while let (el, depth) = stack.popLast(), visited < 6_000, Date() < deadline {
            visited += 1
            let f = frame(el).map(toLocal)
            // Only descend into elements that contain the point; elements without a usable frame
            // (Flutter keeps off-screen nodes at 0x0) are passed through.
            if let f, f.width >= 1, f.height >= 1 {
                guard f.insetBy(dx: -4, dy: -4).contains(local) else { continue }
                consider(el, role: attribute(el, kAXRoleAttribute) as? String ?? "", frame: f)
            }
            if depth < 40, let kids = attribute(el, kAXChildrenAttribute) as? [AXUIElement] {
                for k in kids.reversed() { stack.append((k, depth + 1)) }
            }
        }
        return best
    }

    // MARK: - Reading a Mac app from Accessibility

    private static func parameterized(_ element: AXUIElement, _ name: String, _ param: AnyObject) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, param, &value) == .success else { return nil }
        return value as AnyObject?
    }

    private static func cfRange(_ value: AnyObject?) -> CFRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range : nil // swiftlint:disable:this force_cast
    }

    private static func rect(_ value: AnyObject?) -> CGRect? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(value as! AXValue, .cgRect, &r) ? r : nil // swiftlint:disable:this force_cast
    }

    /// The visible lines of a text area (Xcode's source editor, a console), each with its position,
    /// tagged `line N` (1-based). Nil when the element can't report its visible range.
    static func visibleLines(of area: AXUIElement, window winRect: CGRect, clip: CGRect, limit: Int = 120) -> [OCRItem]? {
        guard let visible = cfRange(attribute(area, kAXVisibleCharacterRangeAttribute)) else { return nil }
        guard visible.length > 0 else { return [] }
        let text = (attribute(area, kAXValueAttribute) as? String ?? "") as NSString
        func line(for index: Int) -> Int? {
            (parameterized(area, "AXLineForIndex", NSNumber(value: index)) as? NSNumber)?.intValue
        }
        guard let first = line(for: visible.location),
              let last = line(for: max(visible.location, visible.location + visible.length - 1)) else { return nil }
        var out: [OCRItem] = []
        for n in first...min(last, first + limit - 1) {
            guard let range = cfRange(parameterized(area, "AXRangeForLine", NSNumber(value: n))),
                  range.location >= 0, range.location + range.length <= text.length else { continue }
            let content = text.substring(with: NSRange(location: range.location, length: range.length))
                .trimmingCharacters(in: .newlines)
            guard !content.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            var r = range
            guard let axRange = AXValueCreate(.cfRange, &r),
                  let bounds = rect(parameterized(area, "AXBoundsForRange", axRange)),
                  bounds.intersects(clip) else { continue }
            let local = bounds.offsetBy(dx: -winRect.minX, dy: -winRect.minY)
            out.append(OCRItem(
                text: content.count > 160 ? String(content.prefix(160)) + "…" : content,
                confidence: 1,
                box: RectDTO(x: Double(local.minX), y: Double(local.minY), width: Double(local.width), height: Double(local.height)),
                center: PointDTO(x: (Double(local.midX) * 10).rounded() / 10, y: (Double(local.midY) * 10).rounded() / 10),
                role: "line \(n + 1)"
            ))
        }
        return out
    }

    /// Everything readable in a Mac app's window, straight from Accessibility: visible text, labeled
    /// controls (with their roles), unlabeled icon buttons and the visible lines of text areas. Exact
    /// text in a few dozen milliseconds, where OCR of a large window takes seconds and misreads code.
    /// Only what is on screen: subtrees outside the window or their scroll area are skipped.
    public static func readItems(in window: MirrorWindowInfo, budget: TimeInterval = 1.0) -> [OCRItem] {
        guard let root = windowElement(for: window) else { return [] }
        let winRect = CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height)
        let deadline = Date().addingTimeInterval(budget)
        var out: [OCRItem] = []
        var seen = Set<String>()
        func add(_ text: String, _ f: CGRect, role: String?) {
            let t = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            let local = f.offsetBy(dx: -winRect.minX, dy: -winRect.minY).intersection(CGRect(origin: .zero, size: winRect.size))
            guard local.width >= 2, local.height >= 2, local.minY >= 28 || role != nil else { return }
            let key = "\(t)|\(Int(local.midX / 3))|\(Int(local.midY / 3))"
            guard seen.insert(key).inserted else { return }
            let shown = t.count > 160 ? String(t.prefix(160)) + "…" : t
            out.append(OCRItem(
                text: shown, confidence: 1,
                box: RectDTO(x: Double(local.minX), y: Double(local.minY), width: Double(local.width), height: Double(local.height)),
                center: PointDTO(x: (Double(local.midX) * 10).rounded() / 10, y: (Double(local.midY) * 10).rounded() / 10),
                role: role
            ))
        }
        var stack: [(AXUIElement, CGRect, Int)] = [(root, winRect, 0)]
        var visited = 0
        while let (el, clip, depth) = stack.popLast(), visited < 6_000, Date() < deadline {
            visited += 1
            let role = attribute(el, kAXRoleAttribute) as? String ?? ""
            let f = frame(el)
            if let f, f.width > 0, f.height > 0, !f.intersects(clip) { continue }
            var childClip = clip
            if role == "AXScrollArea", let f { childClip = clip.intersection(f) }

            // The window's own close / minimize / zoom buttons: never something to tap for an agent.
            if role == "AXButton", let sub = attribute(el, kAXSubroleAttribute) as? String,
               ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"].contains(sub) { continue }
            if role == "AXTextArea", let f, let lines = visibleLines(of: el, window: winRect, clip: clip.intersection(f)) {
                if lines.isEmpty, let name = label(of: el, role: role) { add(name, f, role: "input") }
                out.append(contentsOf: lines)
                continue // the lines are the content; children are text runs
            }
            if role == "AXStaticText", let f {
                let text = (attribute(el, kAXValueAttribute) as? String) ?? label(of: el, role: role) ?? ""
                add(text, f, role: nil)
            } else if controlRoles.contains(role), let f {
                var text = label(of: el, role: role)
                if role == "AXPopUpButton" || role == "AXMenuButton" || role == "AXCheckBox" || role == "AXRadioButton",
                   let value = attribute(el, kAXValueAttribute) as? String, !value.isEmpty, value != text {
                    text = text.map { "\($0): \(value)" } ?? value
                }
                if text == nil, (6...64).contains(f.width), (6...64).contains(f.height), hasPress(el) { text = iconLabel }
                if let text { add(text, f, role: roleName(role, subrole: attribute(el, kAXSubroleAttribute) as? String) ?? "control") }
            } else if iconRoles.contains(role), let f, (10...64).contains(f.width), (10...64).contains(f.height), hasPress(el) {
                add(label(of: el, role: role) ?? iconLabel, f, role: "button")
            }
            if depth < 60, let kids = attribute(el, kAXChildrenAttribute) as? [AXUIElement] {
                for k in kids.reversed() { stack.append((k, childClip, depth + 1)) }
            }
        }
        return tidy(out)
    }

    /// Drops plain text that repeats a numbered editor line (some editors draw comments as a separate
    /// element) and collapses decorations repeated many times (a code minimap's landmarks) to one.
    static func tidy(_ items: [OCRItem]) -> [OCRItem] {
        let lines = items.filter { $0.role?.hasPrefix("line ") == true }
        var counts: [String: Int] = [:]
        for item in items where item.role == nil { counts[item.text, default: 0] += 1 }
        var keptRepeated = Set<String>()
        var result = items.filter { item in
            guard item.role == nil else { return true }
            if lines.contains(where: { line in
                (line.text.contains(item.text) || item.text.contains(line.text))
                    && CGRect(x: line.box.x, y: line.box.y, width: line.box.width, height: line.box.height)
                        .insetBy(dx: -2, dy: -2).contains(CGPoint(x: item.center.x, y: item.center.y))
            }) { return false }
            if (counts[item.text] ?? 0) > 3 { return keptRepeated.insert(item.text).inserted }
            return true
        }
        result.sort { lhs, rhs in abs(lhs.box.y - rhs.box.y) > 6 ? lhs.box.y < rhs.box.y : lhs.box.x < rhs.box.x }
        return result
    }

    /// Merges controls into OCR items: an OCR line inside a control with matching text is tagged with
    /// the control's role; controls OCR didn't read (icons, faint placeholders) are added; controls
    /// that merely wrap several OCR lines (whole cards) are left out, since their lines are tappable.
    public static func merge(ocr items: [OCRItem], controls: [Control]) -> [OCRItem] {
        var result = items
        for control in controls {
            let box = CGRect(x: control.box.x, y: control.box.y, width: control.box.width, height: control.box.height)
            let inside = result.indices.filter { box.contains(CGPoint(x: result[$0].center.x, y: result[$0].center.y)) }
            if inside.count >= 2 { continue }
            if control.label == iconLabel {
                // An unlabeled icon: tag the glyph OCR read there (e.g. "<") instead of adding a node.
                if let i = inside.first {
                    if result[i].role == nil { result[i] = result[i].with(role: control.role) }
                    continue
                }
            } else if let i = inside.first {
                let ocrText = result[i].text
                if control.label.contains(ocrText) || ocrText.contains(control.label) || control.label.count > 40 {
                    if result[i].role == nil { result[i] = result[i].with(role: control.role) }
                    continue
                }
            }
            let label = control.label.count > 60 ? String(control.label.prefix(60)) + "…" : control.label
            result.append(OCRItem(
                text: label,
                confidence: 1.0,
                box: control.box,
                center: PointDTO(x: (box.midX * 10).rounded() / 10, y: (box.midY * 10).rounded() / 10),
                role: control.role
            ))
        }
        result.sort { lhs, rhs in
            abs(lhs.box.y - rhs.box.y) > 8.0 ? lhs.box.y < rhs.box.y : lhs.box.x < rhs.box.x
        }
        return result
    }
}
