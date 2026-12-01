import ApplicationServices
import CoreGraphics
import Foundation

/// Reads labeled controls (buttons, tabs, text fields, ...) from an iOS-on-Mac or Mac app's
/// Accessibility tree, to merge into the OCR snapshot. It finds what OCR cannot: icon-only buttons
/// ("icon re close"), faint placeholders ("搜索职位/公司"), and tab bars, and it tells the agent which
/// text is actually tappable. It runs alongside OCR, so it adds no wall time.
public enum AccessibilitySnapshot {
    static let controlRoles: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXTextField", "AXTextArea", "AXSearchField",
        "AXComboBox", "AXLink", "AXPopUpButton", "AXMenuButton", "AXSlider", "AXSwitch", "AXTab",
    ]
    private static let roleNames: [String: String] = [
        "AXButton": "button", "AXRadioButton": "tab", "AXCheckBox": "checkbox", "AXTextField": "input",
        "AXTextArea": "input", "AXSearchField": "input", "AXComboBox": "input", "AXLink": "link",
        "AXPopUpButton": "menu", "AXMenuButton": "menu", "AXSlider": "slider", "AXSwitch": "switch", "AXTab": "tab",
    ]

    public struct Control: Sendable {
        public let label: String
        public let role: String
        public let box: RectDTO // window-local points
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as AnyObject?
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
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
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        let root = windows.first { frame($0).map { abs($0.minX - winRect.minX) < 4 && abs($0.minY - winRect.minY) < 4 } ?? false }
            ?? windows.first
        guard let root else { return [] }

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
                        role: text == iconLabel ? "button" : (roleNames[role] ?? "control"),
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
           var current = hit {
            for _ in 0..<6 {
                let role = attribute(current, kAXRoleAttribute) as? String ?? ""
                if role == "AXWindow" || role == "AXApplication" { break }
                if let f = frame(current).map(toLocal) { consider(current, role: role, frame: f) }
                if best != nil { break }
                guard let parent = attribute(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                current = parent as! AXUIElement // swiftlint:disable:this force_cast
            }
        }

        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let root = windows.first(where: { frame($0).map { abs($0.minX - winRect.minX) < 4 && abs($0.minY - winRect.minY) < 4 } ?? false })
                ?? windows.first else { return best }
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
