import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Guarded clipboard-paste delivery for `BackgroundInput`.
///
/// Uses `ManagedPasteboard.pasteTransaction` so the general pasteboard is only borrowed for a brief
/// serialized window, checked for external writes (`changeCount`), undone/retried on conflict, and
/// restored afterwards. Menu lookup matches by shortcut (`Cmd+V` / `Cmd+Z`) first so it works on any
/// macOS UI language (English, Chinese, Japanese, ...).
extension BackgroundInput {
    static let iPhonePasteSettleMs = 280
    static let macPasteSettleMs = 100

    public static func pasteText(
        window: MirrorWindowInfo,
        target: AppTargetConfig,
        request: TypeRequest,
        element: AXUIElement? = nil,
        pasteboard: ManagedPasteboard = .shared
    ) throws -> ActionReceipt {
        var text = request.text
        var pressEnter = request.pressEnter
        if text.hasSuffix("\n") && !text.dropLast().contains("\n") && target.kind != .iphoneMirroring {
            text.removeLast()
            pressEnter = true
        }

        let isIPhone = target.kind == .iphoneMirroring
        let settleMs = isIPhone ? iPhonePasteSettleMs : macPasteSettleMs
        var txResult: PasteTransactionResult?
        var pasteChannel = "AXMenuBar"

        let receipt = try withGuard(
            action: "paste",
            detail: "len=\(text.count) clearFirst=\(request.clearFirst) pressEnter=\(pressEnter)",
            deliveryMethod: "managedPaste"
        ) {
            if isIPhone {
                ensureBackgroundActivated(window: window)
                if request.clearFirst {
                    try clearIPhoneField(window: window, clearLength: request.clearLength)
                }
                txResult = try pasteboard.pasteTransaction(
                    text: text,
                    settleMs: settleMs,
                    triggerPaste: {
                        pasteChannel = try triggerIPhonePaste(window: window)
                    },
                    triggerUndo: {
                        triggerIPhoneUndo(window: window)
                    }
                )
                if pressEnter {
                    usleep(45_000)
                    try sendNSEventKey(window: window, keyCode: 36, characters: "\r", modifiers: [])
                }
            } else {
                try withMainWindow(window) {
                    if let field = element ?? AccessibilityText.focusedElement(pid: window.pid) {
                        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        usleep(25_000)
                        if request.clearFirst {
                            AccessibilityText.selectAll(in: field)
                            postHardwareKey(pid: window.pid, keyCode: 51, flags: [])
                            usleep(35_000)
                        }
                    } else if request.clearFirst {
                        _ = pressShortcutMenuItem(pid: window.pid, keyCode: 0, flags: .maskCommand)
                        usleep(30_000)
                        postHardwareKey(pid: window.pid, keyCode: 51, flags: [])
                        usleep(35_000)
                    }
                    txResult = try pasteboard.pasteTransaction(
                        text: text,
                        settleMs: settleMs,
                        triggerPaste: {
                            pasteChannel = triggerMacPaste(window: window)
                        },
                        triggerUndo: {
                            triggerMacUndo(window: window)
                        }
                    )
                    if pressEnter {
                        usleep(60_000)
                        postHardwareKey(pid: window.pid, keyCode: 36, flags: [])
                    }
                }
            }
        }

        let enterSuffix = pressEnter ? (isIPhone ? "+Return" : "+hardwareKey(Return)") : ""
        let attemptNote = (txResult?.attempts ?? 1) > 1 ? "(attempt \(txResult!.attempts))" : ""
        let out = ActionReceipt(
            ok: receipt.ok,
            action: receipt.action,
            detail: receipt.detail,
            focusStolen: receipt.focusStolen,
            cursorMoved: receipt.cursorMoved,
            frontmostAppBefore: receipt.frontmostAppBefore,
            frontmostAppAfter: receipt.frontmostAppAfter,
            deliveryMethod: "managedPaste(\(pasteChannel))\(attemptNote)\(enterSuffix)",
            warning: txResult?.warning
        )
        return out
    }

    private static func pressShortcutMenuItem(pid: pid_t, keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        let combo = KeyCombo(keyCode: keyCode, flags: flags)
        guard let found = menuItem(pid: pid, shortcut: combo) else { return false }
        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(found.item, kAXEnabledAttribute as CFString, &enabledRef) == .success,
           let enabled = enabledRef as? Bool, !enabled {
            return false
        }
        return AXUIElementPerformAction(found.item, kAXPressAction as CFString) == .success
    }

    private static func triggerIPhonePaste(window: MirrorWindowInfo) throws -> String {
        if pressShortcutMenuItem(pid: window.pid, keyCode: 9, flags: .maskCommand) {
            return "AXMenuBar"
        }
        if pressMenuItem(pid: window.pid, menuName: "Edit", itemName: "Paste") {
            return "AXMenuBar"
        }
        try sendNSEventKey(window: window, keyCode: 9, characters: "v", modifiers: [.command])
        return "NSEvent(Cmd+V)"
    }

    private static func triggerIPhoneUndo(window: MirrorWindowInfo) {
        if pressShortcutMenuItem(pid: window.pid, keyCode: 6, flags: .maskCommand) { return }
        if pressMenuItem(pid: window.pid, menuName: "Edit", itemName: "Undo") { return }
        _ = try? sendNSEventKey(window: window, keyCode: 6, characters: "z", modifiers: [.command])
    }

    private static func triggerMacPaste(window: MirrorWindowInfo) -> String {
        if pressShortcutMenuItem(pid: window.pid, keyCode: 9, flags: .maskCommand) {
            return "AXMenuBar"
        }
        if pressMenuItem(pid: window.pid, menuName: "Edit", itemName: "Paste") {
            return "AXMenuBar"
        }
        postHardwareKey(pid: window.pid, keyCode: 9, flags: .maskCommand)
        return "hardwareKey(Cmd+V)"
    }

    private static func triggerMacUndo(window: MirrorWindowInfo) {
        if pressShortcutMenuItem(pid: window.pid, keyCode: 6, flags: .maskCommand) { return }
        if pressMenuItem(pid: window.pid, menuName: "Edit", itemName: "Undo") { return }
        postHardwareKey(pid: window.pid, keyCode: 6, flags: .maskCommand)
    }
}
