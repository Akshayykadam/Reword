import AppKit
import ApplicationServices
import Carbon.HIToolbox

@MainActor
enum Accessibility {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if !AXIsProcessTrustedWithOptions([key: true] as CFDictionary),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct TextEdit {
    let before: String
    let range: NSRange
    let replacement: String

    static func matches(_ actual: String?, _ expected: String) -> Bool {
        actual?.utf16.elementsEqual(expected.utf16) == true
    }

    var original: String? {
        let value = before as NSString
        guard range.location >= 0, range.location <= value.length,
              range.length >= 0, range.length <= value.length - range.location else { return nil }
        func isScalarBoundary(_ offset: Int) -> Bool {
            offset == value.length || !CFStringIsSurrogateLowCharacter(value.character(at: offset))
        }
        guard isScalarBoundary(range.location), isScalarBoundary(range.location + range.length) else { return nil }
        return value.substring(with: range)
    }

    var after: String? {
        guard original != nil else { return nil }
        return (before as NSString).replacingCharacters(in: range, with: replacement)
    }

    func matchesSelection(value: String?, primaryRange: NSRange?, rangeCount: Int) -> Bool {
        rangeCount <= 1 && primaryRange == range && Self.matches(value, before)
    }

    var insertedRange: NSRange { NSRange(location: range.location, length: replacement.utf16.count) }
}

@MainActor
final class Selection {
    let text: String
    let anchor: CGRect?
    private let target: Target?
    private let browserReplace: ((String) async throws -> UndoEdit)?

    var canReplace: Bool { target != nil || browserReplace != nil }

    struct Target {
        let app: NSRunningApplication
        let element: AXUIElement
        let range: NSRange
        let value: String
    }

    enum Match {
        case selection
        case undo
    }

    init(text: String, anchor: CGRect? = nil, target: Target? = nil,
         browserReplace: ((String) async throws -> UndoEdit)? = nil) {
        self.text = text
        self.anchor = anchor
        self.target = target
        self.browserReplace = browserReplace
    }

    static func capture(in app: NSRunningApplication) -> Selection? {
        guard Accessibility.isTrusted, let element = focusedElement(in: app),
              attribute(element, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              let text = attribute(element, kAXSelectedTextAttribute) as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let range = selectedRange(in: element)
        let anchor = range.flatMap { bounds(for: $0, in: element) }
        if selectionCount(in: element) <= 1, let range, let value = attribute(element, kAXValueAttribute) as? String,
           TextEdit.matches(TextEdit(before: value, range: range, replacement: "").original, text),
           isEditable(element) {
            return Selection(text: text, anchor: anchor, target: .init(app: app, element: element, range: range, value: value))
        }
        return Selection(text: text, anchor: anchor)
    }

    func replace(with replacement: String) async throws -> UndoEdit {
        if let browserReplace { return try await browserReplace(replacement) }
        guard let target else { throw WritingIssue("This selection can be copied from Reword.") }
        let edit = TextEdit(before: target.value, range: target.range, replacement: replacement)
        try await Self.apply(edit, to: target, matching: .selection, expectedSelection: text)
        return UndoEdit {
            guard let after = edit.after else { return }
            let undo = TextEdit(before: after, range: edit.insertedRange, replacement: self.text)
            try await Self.apply(undo, to: target, matching: .undo, expectedSelection: edit.replacement)
        }
    }

    struct UndoEdit {
        let undo: @MainActor () async throws -> Void
    }

    private static func apply(_ edit: TextEdit, to target: Target, matching: Match, expectedSelection: String) async throws {
        let app = target.app
        let element = target.element
        let stale = WritingIssue(matching == .undo
            ? "The original text field has changed. Undo is no longer available."
            : "The original selection has changed. Select the text again to replace it.")

        guard let expectedValue = edit.after,
              let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier == app.processIdentifier ||
                frontmost.processIdentifier == ProcessInfo.processInfo.processIdentifier else { throw stale }

        if frontmost.processIdentifier != app.processIdentifier {
            app.activate(options: [])
            for _ in 0..<10 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { break }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let focused = focusedElement(in: app), CFEqual(focused, element) else { throw stale }

        var previousRange: NSRange?
        if matching == .undo {
            guard selectionCount(in: element) <= 1,
                  TextEdit.matches(attribute(element, kAXValueAttribute) as? String, edit.before),
                  let range = selectedRange(in: element),
                  setRange(edit.range, in: element) else { throw stale }
            previousRange = range
        }

        var editVerified = false
        defer {
            if !editVerified, let previousRange,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
               let focused = focusedElement(in: app), CFEqual(focused, element),
               matchesSelection(edit, in: element, text: expectedSelection) {
                _ = setRange(previousRange, in: element)
            }
        }
        guard matchesSelection(edit, in: element, text: expectedSelection) else { throw stale }

        // Some web editors expose the selection as read-only through AX but accept Paste.
        var restoreClipboard: (() -> Void)?
        defer { restoreClipboard?() }
        let wroteUsingAccessibility = setSelectedText(edit.replacement, in: element)
        if !wroteUsingAccessibility {
            restoreClipboard = postPaste(edit, to: target, expectedSelection: expectedSelection)
        }
        guard restoreClipboard != nil || wroteUsingAccessibility else {
            throw WritingIssue("This editor couldn’t replace the selection. You can copy the rewrite.")
        }

        for _ in 0..<30 {
            if TextEdit.matches(attribute(element, kAXValueAttribute) as? String, expectedValue) {
                editVerified = true
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw WritingIssue("Reword couldn’t verify the edit. Check the source application.")
    }

    private static func postPaste(_ edit: TextEdit, to target: Target, expectedSelection: String) -> (() -> Void)? {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return nil }
        let clipboard = NSPasteboard.general
        let snapshotChangeCount = clipboard.changeCount
        let previous: [NSPasteboardItem] = (clipboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        let app = target.app
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let focused = focusedElement(in: app), CFEqual(focused, target.element),
              matchesSelection(edit, in: focused, text: expectedSelection),
              clipboard.changeCount == snapshotChangeCount else { return nil }

        let temporary = NSPasteboardItem()
        temporary.setString(edit.replacement, forType: .string)
        temporary.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        clipboard.clearContents()
        guard clipboard.writeObjects([temporary]) else {
            if !previous.isEmpty { _ = clipboard.writeObjects(previous) }
            return nil
        }
        let changeCount = clipboard.changeCount
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
        return {
            guard clipboard.changeCount == changeCount else { return }
            clipboard.clearContents()
            if !previous.isEmpty { _ = clipboard.writeObjects(previous) }
        }
    }

    private static func focusedElement(in app: NSRunningApplication) -> AXUIElement? {
        let value = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute)
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func isEditable(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
           settable.boolValue { return true }
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue { return true }
        return attribute(element, "AXEditable") as? Bool == true
    }

    private static func setSelectedText(_ text: String, in element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    private static func matchesSelection(_ edit: TextEdit, in element: AXUIElement, text: String) -> Bool {
        edit.matchesSelection(value: attribute(element, kAXValueAttribute) as? String,
                              primaryRange: selectedRange(in: element),
                              rangeCount: selectionCount(in: element)) &&
            TextEdit.matches(attribute(element, kAXSelectedTextAttribute) as? String, text)
    }

    private static func selectionCount(in element: AXUIElement) -> Int {
        (attribute(element, kAXSelectedTextRangesAttribute) as? NSArray)?.count ?? 0
    }

    private static func selectedRange(in element: AXUIElement) -> NSRange? {
        guard let raw = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(raw, to: AXValue.self), .cfRange, &range),
              range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private static func setRange(_ range: NSRange, in element: AXUIElement) -> Bool {
        var range = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    private static func bounds(for selection: NSRange, in element: AXUIElement) -> CGRect? {
        var range = CFRange(location: selection.location, length: selection.length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        var raw: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                        parameter, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeDowncast(raw, to: AXValue.self), .cgRect, &rect),
              !rect.isEmpty, !rect.isInfinite, !rect.isNull else { return nil }
        return rect
    }
}
