import AppKit
import ApplicationServices
import Carbon

/// What was on screen where User is about to dictate, captured the moment the
/// hotkey goes down (before focus can move). Used by the cleanup model for
/// format and continuity, and by Whisper for names visible on screen.
/// Only a bounded snippet is read; password fields and secure input are skipped.
struct DictationContext: Sendable {
    var bundleID: String?
    var appName: String?
    var title: String?
    /// Up to `beforeLimit` characters immediately before the caret.
    var before: String?
    var selected: String?

    static let beforeLimit = 600
    static let selectedLimit = 2000

    var isEmpty: Bool { [appName, title, before, selected].allSatisfy { ($0 ?? "").isEmpty } }

    /// For the polish request (only non-empty fields).
    var json: [String: String] {
        var d: [String: String] = [:]
        if let bundleID { d["bundle"] = bundleID }
        if let appName { d["appName"] = appName }
        if let title, !title.isEmpty { d["title"] = title }
        if let before, !before.isEmpty { d["before"] = before }
        if let selected, !selected.isEmpty { d["selected"] = selected }
        return d
    }

    /// Text that may contain names worth biasing Whisper toward.
    var nameSource: String { [title, before, selected].compactMap { $0 }.joined(separator: "\n") }
}

/// A capture in progress: its task (to cancel it), and what it has read so far for a caller that
/// stops waiting.
struct ContextHandle: Sendable {
    let task: Task<DictationContext, Never>
    let progress: ContextCapture.Progress

    /// The finished context, or, after `seconds`, whatever had been read by then (`complete` false).
    /// The capture itself carries on either way; only this wait is bounded. (Awaiting `task.value`
    /// cannot be given up, so the finished flag is polled instead; a finished capture returns at once.)
    func value(within seconds: TimeInterval) async -> (context: DictationContext, complete: Bool) {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !progress.finished, ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return (progress.current, progress.finished)
    }
}

enum ContextCapture {
    /// Apps never read (password managers and ourselves).
    private static let excluded: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.apple.keychainaccess", "com.apple.Passwords",
        "com.bitwarden.desktop", "org.kitestring.dictationmenu",
    ]
    /// Electron/Chromium apps expose text only after this is set on the app.
    nonisolated(unsafe) private static var manualAXEnabled = Set<pid_t>()
    private static let lock = NSLock()

    /// What `capture` has read so far (app, then title, then selection, then text before the caret),
    /// and whether it is done.
    final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var ctx: DictationContext
        private var done = false
        init(_ ctx: DictationContext) { self.ctx = ctx }
        var current: DictationContext { lock.lock(); defer { lock.unlock() }; return ctx }
        var finished: Bool { lock.lock(); defer { lock.unlock() }; return done }
        fileprivate func update(_ c: DictationContext) { lock.lock(); ctx = c; lock.unlock() }
        func finish(_ c: DictationContext) { lock.lock(); ctx = c; done = true; lock.unlock() }
    }

    /// Runs off the main thread; every AX call is bounded by a short timeout. Inside a task, the
    /// capture stops before its next AX call once cancelled (a newer press replaced it).
    static func capture(app: NSRunningApplication?, progress: Progress? = nil) -> DictationContext {
        let ctx = read(app: app, progress: progress)
        progress?.finish(ctx)
        return ctx
    }

    private static func read(app: NSRunningApplication?, progress: Progress?) -> DictationContext {
        var ctx = DictationContext(bundleID: app?.bundleIdentifier, appName: app?.localizedName)
        guard let app, let bundle = app.bundleIdentifier, !excluded.contains(bundle), AXIsProcessTrusted() else { return ctx }
        if IsSecureEventInputEnabled() || Task.isCancelled { return ctx }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.25)

        if let window: AXUIElement = attr(appEl, kAXFocusedWindowAttribute) {
            AXUIElementSetMessagingTimeout(window, 0.25)
            if Task.isCancelled { return ctx }
            ctx.title = (attr(window, kAXTitleAttribute) as String?).map { String($0.prefix(160)) }
            progress?.update(ctx)
        }

        if Task.isCancelled { return ctx }
        var focused: AXUIElement? = attr(appEl, kAXFocusedUIElementAttribute)
        if let el = focused { AXUIElementSetMessagingTimeout(el, 0.25) }
        if Task.isCancelled { return ctx }
        if focused == nil || !exposesText(focused!) {
            // Chromium/Electron build their accessibility tree on demand: without it the focused
            // element is missing or a plain window/group with no text attributes.
            if Task.isCancelled { return ctx }
            if enableManualAccessibility(appEl, pid: app.processIdentifier) {
                focused = attr(appEl, kAXFocusedUIElementAttribute)
            }
        }
        guard let el = focused, !Task.isCancelled else { return ctx }
        AXUIElementSetMessagingTimeout(el, 0.25)
        if (attr(el, kAXSubroleAttribute) as String?) == (kAXSecureTextFieldSubrole as String) { return ctx }

        if Task.isCancelled { return ctx }
        if let range: AXValue = attr(el, kAXSelectedTextRangeAttribute) {
            var selected = CFRange()
            if AXValueGetValue(range, .cfRange, &selected), selected.length > 0 {
                selected.length = min(selected.length, DictationContext.selectedLimit)
                if let bounded = AXValueCreate(.cfRange, &selected) {
                    var out: CFTypeRef?
                    if Task.isCancelled { return ctx }
                    if AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, bounded, &out) == .success { ctx.selected = out as? String }
                    progress?.update(ctx)
                }
            }
        }
        if Task.isCancelled { return ctx }
        ctx.before = textBeforeCaret(el)
        progress?.update(ctx)
        return ctx
    }

    // MARK: helpers

    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value else { return nil }
        return value as? T
    }

    /// Whether the element offers text, judged by attribute NAMES only (never reads the value,
    /// which for a terminal or long document could be huge).
    private static func exposesText(_ el: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(el, &names) == .success, let list = names as? [String] else { return false }
        return list.contains(kAXValueAttribute as String) || list.contains(kAXSelectedTextRangeAttribute as String)
    }

    private static func enableManualAccessibility(_ appEl: AXUIElement, pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if manualAXEnabled.contains(pid) { return false }
        manualAXEnabled.insert(pid)
        return AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
    }

    /// Characters right before the caret, read by range so a terminal's whole
    /// scrollback or a long document is never copied.
    private static func textBeforeCaret(_ el: AXUIElement) -> String? {
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeValue, CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var caret = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &caret) else { return nil }
        let start = max(0, caret.location - DictationContext.beforeLimit)
        var want = CFRange(location: start, length: caret.location - start)
        if want.length > 0, let axRange = AXValueCreate(.cfRange, &want) {
            var out: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, axRange, &out) == .success,
               let s = out as? String {
                return s
            }
        }
        return nil // Unsupported apps provide no caret context; never read the entire value.
    }
}
