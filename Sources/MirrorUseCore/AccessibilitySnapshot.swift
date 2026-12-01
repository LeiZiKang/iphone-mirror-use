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
            if controlRoles.contains(role), let text = label(of: el, role: role), let f = frame(el),
               f.width >= 6, f.height >= 6, winRect.intersects(f) {
                let local = f.offsetBy(dx: -winRect.minX, dy: -winRect.minY).intersection(
                    CGRect(origin: .zero, size: winRect.size)
                )
                // Skip the title bar's own buttons (close / zoom) and degenerate boxes.
                if local.minY >= 28, local.width >= 6, local.height >= 6 {
                    out.append(Control(
                        label: text,
                        role: roleNames[role] ?? "control",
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

    /// Merges controls into OCR items: an OCR line inside a control with matching text is tagged with
    /// the control's role; controls OCR didn't read (icons, faint placeholders) are added; controls
    /// that merely wrap several OCR lines (whole cards) are left out, since their lines are tappable.
    public static func merge(ocr items: [OCRItem], controls: [Control]) -> [OCRItem] {
        var result = items
        for control in controls {
            let box = CGRect(x: control.box.x, y: control.box.y, width: control.box.width, height: control.box.height)
            let inside = result.indices.filter { box.contains(CGPoint(x: result[$0].center.x, y: result[$0].center.y)) }
            if inside.count >= 2 { continue }
            if let i = inside.first {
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
