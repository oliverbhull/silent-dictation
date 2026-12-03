import AppKit
import ApplicationServices
import Carbon

struct EditorTarget {
    let pid: pid_t
    let window: AXUIElement
    let field: AXUIElement
    let range: CFRange

    static func capture() -> Self? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.08)
        guard let window = element(application, kAXFocusedWindowAttribute),
              let field = element(application, kAXFocusedUIElementAttribute),
              let fieldWindow = element(field, kAXWindowAttribute), CFEqual(fieldWindow, window),
              let role = attribute(field, kAXRoleAttribute) as? String,
              [kAXTextAreaRole, kAXTextFieldRole].contains(role),
              attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              let range = selection(field), isEditable(field) else { return nil }
        return Self(pid: app.processIdentifier, window: window, field: field, range: range)
    }

    func matches(_ other: Self) -> Bool {
        pid == other.pid && CFEqual(window, other.window) && CFEqual(field, other.field) &&
            range.location == other.range.location && range.length == other.range.length
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &out) == .success else { return nil }
        return out
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(parent, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func isEditable(_ field: AXUIElement) -> Bool {
        [kAXSelectedTextAttribute, kAXValueAttribute].contains { name in
            var writable = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(field, name as CFString, &writable) == .success && writable.boolValue
        }
    }

    private static func selection(_ field: AXUIElement) -> CFRange? {
        guard let value = attribute(field, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range),
              range.location >= 0, range.length >= 0 else { return nil }
        return range
    }
}

enum InsertionResult: Equatable {
    case inserted, unavailable, unverified
}

@MainActor
struct EditorInsertion {
    // Send a standard paste to the current first responder, including editors
    // that don't expose their text or selection through Accessibility.
    static func insertIntoFocusedEditor(_ text: String) -> InsertionResult {
        guard !text.isEmpty, AXIsProcessTrusted(), CGPreflightPostEventAccess(), !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false)
        else { return .unavailable }
        if app.processIdentifier == getpid() {
            let paste = #selector(NSText.paste(_:))
            guard let responder = NSApp.target(forAction: paste),
                  copy(text, to: .general),
                  NSApp.sendAction(paste, to: responder, from: nil)
            else { return .unavailable }
            return .inserted
        }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.08)
        if let field = focusedElement(application),
           EditorTarget.attribute(field, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
            return .unavailable
        }
        let keys = PhysicalKeys.read()
        guard !keys.fn, keys.modifiers == 0,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              !IsSecureEventInputEnabled()
        else { return .unavailable }
        guard copy(text, to: .general) else { return .unavailable }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
        return .inserted
    }

    private static func focusedElement(_ application: AXUIElement) -> AXUIElement? {
        guard let value = EditorTarget.attribute(application, kAXFocusedUIElementAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    static func insert(_ text: String, at target: EditorTarget?) async -> InsertionResult {
        guard !text.isEmpty, let target, let current = EditorTarget.capture(), target.matches(current) else {
            return .unavailable
        }
        var writable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(target.field, kAXSelectedTextAttribute as CFString, &writable) == .success,
           writable.boolValue {
            guard let current = EditorTarget.capture(), target.matches(current) else { return .unavailable }
            let result = AXUIElementSetAttributeValue(target.field, kAXSelectedTextAttribute as CFString, text as CFString)
            if result == .success { return .inserted }
            if result == .cannotComplete || result == .failure { return .unverified }
        }
        return await paste(text, at: target)
    }

    private static func paste(_ text: String, at target: EditorTarget) async -> InsertionResult {
        guard PhysicalKeys.read().modifiers == 0, !PhysicalKeys.read().fn,
              let original = EditorTarget.attribute(target.field, kAXValueAttribute) as? String,
              let range = Range(NSRange(location: target.range.location, length: target.range.length), in: original),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { return .unavailable }
        let expected = original.replacingCharacters(in: range, with: text)
        guard original != expected else { return .unavailable }
        let board = NSPasteboard.general
        let previousCount = board.changeCount
        guard let previous = snapshot(board), board.changeCount == previousCount,
              let current = EditorTarget.capture(), target.matches(current) else { return .unavailable }
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            restore(previous, to: board, ifOwned: board.changeCount)
            return .unavailable
        }
        let owned = board.changeCount
        guard let final = EditorTarget.capture(), target.matches(final), board.changeCount == owned else {
            restore(previous, to: board, ifOwned: owned)
            return .unavailable
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(target.pid)
        up.postToPid(target.pid)
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(35))
            if EditorTarget.attribute(target.field, kAXValueAttribute) as? String == expected {
                restore(previous, to: board, ifOwned: owned)
                return .inserted
            }
        }
        return .unverified
    }

    private static func snapshot(_ board: NSPasteboard) -> [NSPasteboardItem]? {
        var copies = [NSPasteboardItem]()
        for item in board.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else { return nil }
            }
            copies.append(copy)
        }
        return copies
    }

    private static func restore(_ items: [NSPasteboardItem], to board: NSPasteboard, ifOwned count: Int) {
        guard board.changeCount == count else { return }
        board.clearContents()
        if !items.isEmpty { board.writeObjects(items) }
    }

    static func copy(_ text: String) {
        _ = copy(text, to: .general)
    }

    private static func copy(_ text: String, to board: NSPasteboard) -> Bool {
        board.clearContents()
        return board.setString(text, forType: .string)
    }
}
