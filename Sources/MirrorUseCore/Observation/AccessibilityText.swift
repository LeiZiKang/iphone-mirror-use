import ApplicationServices
import CoreGraphics
import Foundation

/// Text input for iOS-on-Mac and Mac apps through Accessibility instead of key events.
///
/// Why: iOS apps running on the Mac route keys through UIKit's Mac bridge (`UINSInputView`), which
/// (1) ignores synthetic key events while the app is in the background, and (2) can raise an uncaught
/// `-[NSEvent _charactersApplyingModifiers:]` exception on synthetic key-ups, killing the app
/// (reproduced: BOSS直聘 crashed on a `fill`). Setting `AXValue` on the text field works in the
/// background, fires UIKit's editing-changed callbacks like real typing, and never touches the
/// clipboard, focus, or cursor.
public enum AccessibilityText {
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as AnyObject?
    }

    static func isEditableText(_ element: AXUIElement) -> Bool {
        guard let role = attribute(element, kAXRoleAttribute) as? String, textRoles.contains(role) else { return false }
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        return settable.boolValue
    }

    /// The editable text element under a window-local point, if any.
    public static func element(at local: CGPoint, in window: MirrorWindowInfo) -> AXUIElement? {
        let app = AXUIElementCreateApplication(window.pid)
        var hit: AXUIElement?
        let x = Float(window.frame.x + Double(local.x))
        let y = Float(window.frame.y + Double(local.y))
        guard AXUIElementCopyElementAtPosition(app, x, y, &hit) == .success, var current = hit,
              AccessibilitySnapshot.belongs(current, to: window) else { return nil }
        // The hit can be a child (e.g. a clear button or text run); walk up a few levels.
        for _ in 0..<4 {
            if isEditableText(current) { return current }
            guard let parent = attribute(current, kAXParentAttribute) else { break }
            current = parent as! AXUIElement // swiftlint:disable:this force_cast
        }
        return nil
    }

    /// The text field to type into for `window` when no target was given: the app's focused field if
    /// it is in this window (another window's focused field belongs to someone else's work), else the
    /// window's largest editable text area (a document or source editor).
    public static func typingTarget(in window: MirrorWindowInfo) -> AXUIElement? {
        if let focused = focusedElement(pid: window.pid), AccessibilitySnapshot.belongs(focused, to: window) {
            return focused
        }
        guard let root = AccessibilitySnapshot.windowElement(for: window) else { return nil }
        var best: (AXUIElement, CGFloat)?
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while let (el, depth) = stack.popLast(), visited < 3_000 {
            visited += 1
            if (attribute(el, kAXRoleAttribute) as? String) == "AXTextArea", isEditableText(el),
               let f = AccessibilitySnapshot.frame(el), f.width * f.height > (best?.1 ?? 0) {
                best = (el, f.width * f.height)
            }
            if depth < 40, let kids = attribute(el, kAXChildrenAttribute) as? [AXUIElement] {
                for k in kids { stack.append((k, depth + 1)) }
            }
        }
        return best?.0
    }

    /// The app's focused editable text element, if any.
    public static func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        if let focused = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let el = focused as! AXUIElement // swiftlint:disable:this force_cast
            if isEditableText(el) { return el }
        }
        return nil
    }

    /// A password field (`NSSecureTextField` and similar): role or subrole `AXSecureTextField`.
    public static func isSecureTextField(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// Whether the app's focused element is a password field.
    static func secureElement(_ field: AXUIElement?) -> Bool {
        guard let field else { return false }
        return isSecureTextField(role: attribute(field, kAXRoleAttribute) as? String,
                                 subrole: attribute(field, kAXSubroleAttribute) as? String)
    }

    public static func focusedIsSecure(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let focused = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let el = focused as! AXUIElement // swiftlint:disable:this force_cast
        return isSecureTextField(role: attribute(el, kAXRoleAttribute) as? String,
                                 subrole: attribute(el, kAXSubroleAttribute) as? String)
    }

    /// Selects the whole content (used before deleting when the value itself can't be written).
    static func selectAll(in element: AXUIElement) {
        let length = (value(of: element) as NSString).length
        var range = CFRange(location: 0, length: length)
        if let axRange = AXValueCreate(.cfRange, &range) {
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange)
        }
    }

    /// Waits up to `timeout` for the app to focus an editable field (e.g. while a search screen opens).
    public static func waitForFocusedElement(pid: pid_t, timeout: TimeInterval) -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let el = focusedElement(pid: pid) { return el }
            usleep(60_000)
        } while Date() < deadline
        return nil
    }

    public static func value(of element: AXUIElement) -> String {
        attribute(element, kAXValueAttribute) as? String ?? ""
    }

    /// Appends `text` (or replaces the content when `replace` is true) and verifies the field took it.
    @discardableResult
    public static func write(_ text: String, to element: AXUIElement, replace: Bool) throws -> String {
        // A multi-line editor (Xcode's source editor, notes) gets the text at its caret, like typing;
        // writing its whole value would rewrite the document and always append at the end.
        if !replace, (attribute(element, kAXRoleAttribute) as? String) == "AXTextArea" {
            var settable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
            if settable.boolValue {
                let before = value(of: element)
                let err = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
                guard err == .success else {
                    throw MirrorUseError.inputFailed("Inserting text at the caret through Accessibility failed (AXError \(err.rawValue)).")
                }
                var after = value(of: element)
                for _ in 0..<5 where after == before && !text.isEmpty {
                    usleep(30_000)
                    after = value(of: element)
                }
                if !text.isEmpty && after == before {
                    throw MirrorUseError.inputFailed("The editor did not accept the text.")
                }
                return after
            }
        }
        let before = replace ? "" : value(of: element)
        let target = before + text
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, target as CFString)
        guard err == .success else {
            throw MirrorUseError.inputFailed("Setting the text field value through Accessibility failed (AXError \(err.rawValue)).")
        }
        // Some apps reformat input (e.g. phone numbers); only fail when nothing of ours landed.
        var after = value(of: element)
        for _ in 0..<5 where after != target && !text.isEmpty && !after.contains(text) {
            usleep(30_000)
            after = value(of: element)
        }
        if !text.isEmpty && !after.contains(text) && after != target {
            throw MirrorUseError.inputFailed("The text field did not accept the text (value is now \"\(after.prefix(40))\").")
        }
        return after
    }
}
