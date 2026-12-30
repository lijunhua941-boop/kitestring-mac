import AppKit
import DictationMenuCore

/// Marks events DictationMenu posts itself (Cmd+V), so the tap does not count them as user input.
let syntheticEventMarker: Int64 = 0x4652_4B56 // "FRKV"

/// Session-level CGEventTap: decodes Right Option / Esc for the hotkey and notices any user input
/// (keys, clicks) so a late polish never overwrites text the user has started touching.
/// Requires Accessibility permission; `start()` returns false until it is granted.
@MainActor
final class HotkeyMonitor {
    var onEvent: ((HotkeyEvent) -> Void)?
    var onUserInput: (() -> Void)?
    /// A ⌘V typed by the user (the app's own synthetic paste is marked and never reaches here).
    var onUserPaste: (() -> Void)?
    /// Whether Esc should be swallowed (only while recording).
    var swallowEscape: () -> Bool = { false }
    /// Whether any other key pressed now is swallowed (Right Option held past the shortcut window:
    /// the user is dictating, and a key there is a stray press, not ⌥-something for the front app).
    var swallowKey: (TimeInterval) -> Bool = { _ in false }
    /// Whether the mouse is over the app's own floating card: a click there finishes the dictation
    /// (the card handles it) and is neither input to the front app nor a shortcut with Right Option.
    var clickOnOwnUI: () -> Bool = { false }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    private static let rightOptionKeyCode: Int64 = 61
    private static let escapeKeyCode: Int64 = 53
    private static let deviceRightAlt: UInt64 = 0x40 // NX_DEVICERALTKEYMASK
    private static let deviceLeftAlt: UInt64 = 0x20  // NX_DEVICELALTKEYMASK

    var isRunning: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    /// Creates the tap, or brings a dead one back: a tap the system disabled is re-enabled; one it
    /// invalidated (Accessibility revoked and granted again) is torn down and created anew.
    /// Called again every 2 s by the permission poll while `isRunning` is false.
    func start() -> Bool {
        if let tap {
            if CGEvent.tapIsEnabled(tap: tap) { return true }
            CGEvent.tapEnable(tap: tap, enable: true)
            if CGEvent.tapIsEnabled(tap: tap) {
                log("event tap re-enabled")
                return true
            }
            log("event tap invalid; rebuilding")
            CFMachPortInvalidate(tap)
            if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
            self.tap = nil
            self.source = nil
        }
        let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: hotkeyTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        return true
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            log("event tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input") (events meanwhile were lost)")
            return true
        }
        if event.getIntegerValueField(.eventSourceUserData) == syntheticEventMarker { return true }

        switch type {
        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            if keyCode == Self.rightOptionKeyCode {
                let now = ProcessInfo.processInfo.systemUptime
                if flags.rawValue & Self.deviceRightAlt != 0 {
                    let others = !flags.intersection([.maskCommand, .maskControl]).isEmpty
                        || flags.rawValue & Self.deviceLeftAlt != 0
                    onEvent?(.optionDown(at: now, otherModifiers: others, shift: flags.contains(.maskShift)))
                } else {
                    onEvent?(.optionUp(at: now))
                }
            } else if keyCode == 56 || keyCode == 60 {
                // Shift (left/right) selects translation at the start; letting go of it
                // before Right Option is normal and must not cancel the recording.
            } else {
                onEvent?(.otherInput(at: ProcessInfo.processInfo.systemUptime))
            }
            return true
        case .keyDown:
            let now = ProcessInfo.processInfo.systemUptime
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            if key != Self.escapeKeyCode, swallowKey(now) {
                // Never reaches the front app (no text typed there), and the recording goes on.
                return false
            }
            onUserInput?()
            if key == 9, event.flags.contains(.maskCommand), event.flags.intersection([.maskControl, .maskAlternate]).isEmpty {
                onUserPaste?()   // ANSI "v" with ⌘: the user pasting (the same key the app's own paste sends)
            }
            if key == Self.escapeKeyCode && swallowEscape() {
                onEvent?(.escape)
                return false
            }
            onEvent?(.otherInput(at: now))
            return true
        default: // mouse buttons
            if clickOnOwnUI() { return true }
            onUserInput?()
            onEvent?(.otherInput(at: ProcessInfo.processInfo.systemUptime))
            return true
        }
    }
}

/// Slower than this inside the callback is logged: the system delivers no keyboard or mouse event
/// to any app until it returns, and disables the tap when it takes too long.
private let slowCallbackMs: Double = 5

private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                               refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
    let t0 = ProcessInfo.processInfo.systemUptime
    let pass = MainActor.assumeIsolated { monitor.handle(type: type, event: event) }
    let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
    #if DEBUG
    if type == .flagsChanged, event.getIntegerValueField(.keyboardEventKeycode) == 61 {
        log(String(format: "tap callback right-option %.2f ms", ms))
    }
    #endif
    if ms > slowCallbackMs { log(String(format: "slow tap callback %.1f ms type=%d", ms, type.rawValue)) }
    return pass ? Unmanaged.passUnretained(event) : nil
}
