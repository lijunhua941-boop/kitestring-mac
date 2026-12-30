import AppKit
import ApplicationServices
import DictationMenuCore

/// Thin wrappers around the Accessibility API for the focused text element.
enum AX {
    static let systemWide: AXUIElement = {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, 1.0)
        return el
    }()

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func promptForTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func focusedElement() -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let el = value as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 1.0)
        return el
    }

    static func isSecure(_ el: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &value) == .success else { return false }
        return (value as? String) == (kAXSecureTextFieldSubrole as String)
    }
    static func value(_ el: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// Length of the element's text without copying it (nil when the app does not report it).
    static func characterCount(_ el: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }

    static func selectedRange(_ el: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    @discardableResult
    static func setSelectedRange(_ el: AXUIElement, _ range: CFRange) -> Bool {
        var range = range
        guard let value = AXValueCreate(.cfRange, &range) else { return false }
        return AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    static func setSelectedText(_ el: AXUIElement, _ text: String) -> Bool {
        AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    static func isFocused(_ el: AXUIElement) -> Bool {
        guard let focused = focusedElement() else { return false }
        return CFEqual(focused, el)
    }
}

/// A dictation that was inserted where Accessibility can see it: used for polish replacement and feedback.
struct TrackedInsertion {
    let element: AXUIElement
    let appBundleID: String?
    let session: Int
    let dictationID: String?
    var text: String
    var snapshot: InsertionSnapshot
    let insertedAt: TimeInterval // systemUptime
}

/// Inserts text at the cursor of the frontmost app via the pasteboard + Cmd+V.
@MainActor
final class TextInserter {
    private let swapper = PasteboardSwapper(.general)
    private var restoreGeneration = 0
    /// True from a ⌘V until the pasteboard has been restored: nothing else may be put on the
    /// pasteboard meanwhile, or the target app could paste that instead.
    private(set) var pasteInFlight = false
    /// Called once the paste in flight has completed and the pasteboard was restored.
    var onPasteFinished: (() -> Void)?

    /// Pastes `text`; the user's pasteboard is restored ~600 ms later.
    func paste(_ text: String) {
        swapper.write(text)
        postCommandV()
        pasteInFlight = true
        restoreGeneration += 1
        let generation = restoreGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, generation == self.restoreGeneration else { return }
            self.swapper.restore()
            self.pasteInFlight = false
            self.onPasteFinished?()
        }
    }

    /// Leaves the text on the pasteboard for a manual ⌘V (no Accessibility, input moved, or a superseded dictation).
    func copyOnly(_ text: String) {
        swapper.write(text)
        swapper.keep()
    }

    private func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: down) else { continue }
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            event.post(tap: .cghidEventTap)
        }
    }

    /// Elements whose text is longer than this are not read back: a terminal exposes its whole
    /// scrollback as the value, and eight copies of megabytes would stall the main thread, only to
    /// fail the check anyway (the prompt changes). Not tracked, as today for such apps.
    static let maxVerifiedCharacters = 200_000

    /// Pastes `text` and, if the focused element exposes its value and caret, returns where the text landed.
    func insert(_ text: String, session: Int, dictationID: String?, app: String?) async -> TrackedInsertion? {
        let element = AX.focusedElement()
        let insertedAt = ProcessInfo.processInfo.systemUptime // before the paste: any later user input counts
        paste(text)
        guard let element else { return nil }
        if let count = AX.characterCount(element), count > Self.maxVerifiedCharacters {
            log("insertion not verified: field reports \(count) characters")
            return nil
        }
        let n = UTF16Text.length(text)
        for _ in 0..<8 {
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let value = AX.value(element), let range = AX.selectedRange(element) else { return nil }
            let caret = range.location
            if range.length == 0, caret >= n, UTF16Text.slice(value, caret - n, n) == text,
               let snapshot = InsertionSnapshot(value: value, start: caret - n, length: n) {
                return TrackedInsertion(element: element, appBundleID: app, session: session, dictationID: dictationID,
                                        text: text, snapshot: snapshot, insertedAt: insertedAt)
            }
        }
        return nil
    }

    enum ReplaceResult { case replaced(TrackedInsertion), notApplicable }

    /// Replaces the tracked raw insertion with `replacement`, only if the text right before the caret is still
    /// exactly the raw insertion. Never selects blindly.
    func replace(_ tracked: TrackedInsertion, with replacement: String, isCurrent: () -> Bool) async -> ReplaceResult {
        let el = tracked.element
        guard isCurrent(), AX.isFocused(el), !AX.isSecure(el) else { return .notApplicable }
        let n = UTF16Text.length(tracked.text)
        guard let value = AX.value(el), let range = AX.selectedRange(el), range.length == 0,
              range.location == tracked.snapshot.start + n,
              UTF16Text.slice(value, range.location - n, n) == tracked.text else { return .notApplicable }
        let start = range.location - n
        let target = CFRange(location: start, length: n)
        guard AX.setSelectedRange(el, target), let sel = AX.selectedRange(el),
              sel.location == target.location, sel.length == target.length else { return .notApplicable }

        let expectedLength = UTF16Text.length(value) - n + UTF16Text.length(replacement)
        func verify() -> TrackedInsertion? {
            guard let now = AX.value(el), UTF16Text.length(now) == expectedLength,
                  UTF16Text.slice(now, start, UTF16Text.length(replacement)) == replacement,
                  let snapshot = InsertionSnapshot(value: now, start: start, length: UTF16Text.length(replacement))
            else { return nil }
            var updated = tracked
            updated.text = replacement
            updated.snapshot = snapshot
            return updated
        }

        if AX.setSelectedText(el, replacement) {
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard isCurrent(), AX.isFocused(el) else { return .notApplicable }
            if let ok = verify() { return .replaced(ok) }
        }
        // AXSelectedText unsupported or ignored: the raw text is still selected, so paste over the selection.
        if isCurrent(), AX.isFocused(el), let sel = AX.selectedRange(el), sel.location == target.location, sel.length == target.length,
           let current = AX.value(el), UTF16Text.slice(current, start, n) == tracked.text {
            paste(replacement)
            for _ in 0..<8 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                if let ok = verify() { return .replaced(ok) }
            }
        }
        // Put the caret back after the untouched raw text.
        if isCurrent(), AX.isFocused(el), let current = AX.value(el), UTF16Text.slice(current, start, n) == tracked.text {
            AX.setSelectedRange(el, CFRange(location: start + n, length: 0))
        }
        return .notApplicable
    }
}
