import Foundation

/// Inputs to the hotkey state machine, already decoded from raw key events.
public enum HotkeyEvent: Equatable, Sendable {
    /// Right Option went down. `otherModifiers` is true if Cmd/Ctrl/left Option were already held;
    /// `shift` is true if Shift was held (translation mode).
    case optionDown(at: TimeInterval, otherModifiers: Bool, shift: Bool = false)
    case optionUp(at: TimeInterval)
    /// Any other key, modifier change or mouse button press (makes Right Option part of a shortcut).
    case otherInput(at: TimeInterval)
    case escape
}

public enum HotkeyAction: Equatable, Sendable {
    case none
    case start
    /// Shift + Right Option: record, then insert a translation instead of the polished Chinese.
    case startTranslate
    case stop
    /// `silent`: Right Option turned out to be part of a shortcut, so discard without any UI noise.
    case cancel(silent: Bool)
}

/// Right Option: hold >= threshold = push-to-talk, quick tap = toggle, Esc = cancel.
/// Recording starts immediately on key-down so the first syllable is not lost; if another key or a click
/// joins within `shortcutWindow` (1 s) while Right Option is still held, the recording is silently
/// discarded and the key acts as a modifier. After that, other input no longer cancels the dictation.
/// Review of build 37 (second pass, should-fix 1): while Right Option is held every key carries ⌥, so
/// past the window a key is a stray press while dictating: the monitor swallows it (`swallowsKey(at:)`,
/// the front app never gets ⌥-something) and the recording goes on until release. Clicks pass through
/// and keep recording (fix D).
public struct HotkeyStateMachine: Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case pressed(since: TimeInterval)           // recording, key held, mode not decided yet
        case toggled                                // recording hands-free after a quick tap
        case toggledPressed(interrupted: Bool)      // in toggle mode, key held again
    }

    public private(set) var state: State = .idle
    public let holdThreshold: TimeInterval
    public let shortcutWindow: TimeInterval

    public init(holdThreshold: TimeInterval = 0.3, shortcutWindow: TimeInterval = 1.0) {
        self.holdThreshold = holdThreshold
        self.shortcutWindow = shortcutWindow
    }

    public var isRecording: Bool { state != .idle }

    /// Whether a key pressed at `at` is kept from the front app: Right Option held for push-to-talk
    /// for at least `shortcutWindow`, i.e. dictating rather than a shortcut. Within the window the key
    /// passes as ⌥-something and `handle(.otherInput)` drops the clip. Hands-free mode never swallows:
    /// holding Right Option again there is a modifier.
    public func swallowsKey(at: TimeInterval) -> Bool {
        if case let .pressed(since) = state { return at - since >= shortcutWindow }
        return false
    }

    /// Called when recording ended for a reason outside the hotkey (max duration, error).
    public mutating func reset() { state = .idle }

    public mutating func handle(_ event: HotkeyEvent) -> HotkeyAction {
        switch (state, event) {
        case let (.idle, .optionDown(at, otherModifiers, shift)):
            guard !otherModifiers else { return .none }
            state = .pressed(since: at)
            return shift ? .startTranslate : .start
        case (.idle, _):
            return .none

        case let (.pressed(since), .otherInput(at)):
            // A shortcut presses its key together with Right Option, so input within the first
            // `shortcutWindow` means Right Option is a modifier: drop that short clip silently.
            // Later input is a stray click or key while dictating: never throw the dictation away;
            // keep recording, and releasing Right Option stops and recognises it as usual.
            guard at - since < shortcutWindow else { return .none }
            state = .idle
            return .cancel(silent: true)
        case (.pressed, .escape), (.toggled, .escape), (.toggledPressed, .escape):
            state = .idle
            return .cancel(silent: false)
        case let (.pressed(since), .optionUp(at)):
            if at - since >= holdThreshold {
                state = .idle
                return .stop
            }
            state = .toggled
            return .none
        case (.pressed, .optionDown):
            return .none // auto-repeat / duplicate

        case let (.toggled, .optionDown(_, otherModifiers, _)):
            state = .toggledPressed(interrupted: otherModifiers)
            return .none
        case (.toggled, _):
            return .none

        case (.toggledPressed, .otherInput):
            state = .toggledPressed(interrupted: true)
            return .none
        case let (.toggledPressed(interrupted), .optionUp):
            if interrupted {
                state = .toggled
                return .none
            }
            state = .idle
            return .stop
        case (.toggledPressed, .optionDown):
            return .none
        }
    }
}
