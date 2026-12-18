import ApplicationServices
import Foundation

struct TextSelection: @unchecked Sendable {
    let text: String

    fileprivate let pid: pid_t
    fileprivate let element: AXUIElement
    fileprivate let window: AXUIElement
    fileprivate let range: CFRange
}

enum SelectionWrite: Sendable {
    case succeeded
    case changed
    case unavailable
    case unknown
}

actor SelectionService {
    private lazy var system: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, 0.18)
        return element
    }()

    enum Capture: Sendable {
        case empty
        case selected(TextSelection)
        case unknown
    }

    func capture(pid: pid_t) -> Capture {
        guard !Task.isCancelled, AXIsProcessTrusted(), activePID() == pid else { return .unknown }
        let app = AXUIElementCreateApplication(pid)
        guard let focused = elementAttribute(app, kAXFocusedUIElementAttribute)
                ?? elementAttribute(system, kAXFocusedUIElementAttribute) else { return .unknown }
        guard !isSecure(focused) else { return .empty }
        var owner: pid_t = 0
        guard AXUIElementGetPid(focused, &owner) == .success, owner == pid,
              hasSingleSelection(focused), let range = selectedRange(focused) else { return .unknown }
        // Editors can copy the current line even when the caret has no selection.
        guard range.length > 0 else {
            return canSetSelectedText(focused) ? .empty : .unknown
        }
        guard canSetSelectedText(focused), let window = elementAttribute(app, kAXFocusedWindowAttribute),
              case .text(let text) = TextInput(selectedText(focused, range: range)) else { return .unknown }
        return .selected(TextSelection(text: text, pid: pid, element: focused, window: window, range: range))
    }

    func replace(_ selection: TextSelection, with text: String) -> SelectionWrite {
        guard AXIsProcessTrusted() else { return .unavailable }
        guard !Task.isCancelled, activePID() == selection.pid else { return .changed }

        let app = AXUIElementCreateApplication(selection.pid)
        guard same(selection.window, elementAttribute(app, kAXFocusedWindowAttribute)),
              let focus = elementAttribute(app, kAXFocusedUIElementAttribute),
              same(selection.element, focus), !isSecure(focus),
              let currentRange = selectedRange(focus),
              currentRange.location == selection.range.location, currentRange.length == selection.range.length,
              let currentText = selectedText(focus, range: currentRange),
              currentText.utf16.elementsEqual(selection.text.utf16),
              hasSingleSelection(focus),
              canSetSelectedText(focus) else { return .changed }
        guard !Task.isCancelled, activePID() == selection.pid else { return .changed }

        switch AXUIElementSetAttributeValue(focus, kAXSelectedTextAttribute as CFString, text as CFString) {
        case .success: return .succeeded
        case .cannotComplete: return .unknown
        default: return .unavailable
        }
    }

    private func selectedRange(_ element: AXUIElement) -> CFRange? {
        guard let value = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0, range.location <= Int.max - range.length else { return nil }
        return range
    }

    private func selectedText(_ element: AXUIElement, range: CFRange) -> String? {
        if let text = attribute(element, kAXSelectedTextAttribute) as? String, !text.isEmpty {
            return text
        }
        if let text = parameterized(element, kAXStringForRangeParameterizedAttribute, range: range) as? String {
            return text
        }
        return (parameterized(element, kAXAttributedStringForRangeParameterizedAttribute, range: range)
                as? NSAttributedString)?.string
    }

    private func hasSingleSelection(_ element: AXUIElement) -> Bool {
        guard let ranges = attribute(element, kAXSelectedTextRangesAttribute) as? [Any] else { return true }
        return ranges.count == 1
    }

    private func canSetSelectedText(_ element: AXUIElement) -> Bool {
        guard let role = attribute(element, kAXRoleAttribute) as? String,
              role == kAXTextAreaRole || role == kAXTextFieldRole else { return false }
        var settable = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
        return result == .success && settable.boolValue
    }

    private func activePID() -> pid_t? {
        guard let app = elementAttribute(system, kAXFocusedApplicationAttribute) else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(app, &pid) == .success else { return nil }
        return pid
    }

    private func isSecure(_ element: AXUIElement) -> Bool {
        (attribute(element, kAXSubroleAttribute) as? String) == kAXSecureTextFieldSubrole
    }

    private func same(_ element: AXUIElement, _ other: AXUIElement?) -> Bool {
        other.map { CFEqual(element, $0) } ?? false
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func parameterized(_ element: AXUIElement, _ name: String, range: CFRange) -> CFTypeRef? {
        var range = range
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &value) == .success else {
            return nil
        }
        return value
    }
}
