import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

// 远程解锁 (docs/DESKTOP.md §4.3 `unlock`, §5「远程解锁」, §6): the owner types their Mac login
// password on their iPhone; the Mac App types it into the lock screen's password field and presses
// Return once. Everything that touches the Mac is behind `DesktopLockScreen`, so the procedure and
// its guards run in desktop-host-tests against a fake; the real one is `SystemLockScreen`.
//
// The guards, in order: only while the session reports the lock screen and is the one on the console
// (fast user switching); only with Accessibility and post-event access; the field must be
// loginwindow's secure text field, checked again right before every single event posted (each key's
// down and its up, Delete, Return; anything else: stop, nothing more posted); only a key-down carries
// a character; the field is emptied first; every character must make the field's length grow by
// exactly one; the length must equal the password's before Return; Return is pressed once and the
// field is never touched after it; failures are rate limited (3 per 5 minutes, kept across restarts)
// so the macOS account never locks itself out; one unlock at a time. The password lives in a
// `DesktopSecret` that is overwritten when the attempt ends and never logged, written or put in a
// message.

/// The posting route of a key event (measured on macOS 26.7.1, docs/DESKTOP.md §5「远程解锁」).
public enum DesktopUnlockTap: Equatable, Sendable { case hid, session }

/// A key the unlock posts besides the password's characters.
public enum DesktopUnlockKey: Equatable, Sendable {
    /// Shift (no character): brings up the password field.
    case shift
    /// An ordinary character key ("a", never a password character, never Return), only when Shift
    /// did not bring the field up: on macOS 26.7.1 the first character key did, and was swallowed
    /// (lockprobe [4]). Whatever lands in the field is cleared before typing.
    case wake
    case delete
    case returnKey
}

/// What the remote unlock needs from the Mac. Every method returns at once (no waiting inside); a
/// post method posts exactly one event.
public protocol DesktopLockScreen: AnyObject {
    /// This user's lock screen is up right now (session dictionary `CGSSessionScreenIsLocked`).
    func screenLocked() -> Bool
    /// This user's session has the console (`kCGSessionOnConsoleKey`): false while another user
    /// (fast user switching) or the login window does.
    func onConsole() -> Bool
    func displayAsleep() -> Bool
    /// Declares user activity (wakes the display); held until `finish()`.
    func wake()
    /// The number of characters in the focused element when it is loginwindow's secure text field
    /// (role AXTextField, subrole AXSecureTextField, owned by loginwindow, which is also the focused
    /// application, value readable); nil for anything else, nothing focused, or a value that cannot
    /// be read.
    func secureFieldLength() -> Int?
    /// The key-down of one character, carrying exactly these UTF-16 units, through `tap`.
    func characterDown(_ units: UnsafeBufferPointer<UInt16>, via tap: DesktopUnlockTap)
    /// The key-up of that character: no character at all.
    func characterUp(via tap: DesktopUnlockTap)
    /// The down or the up of one other key (only `.wake`'s down carries its "a").
    func key(_ key: DesktopUnlockKey, down: Bool, via tap: DesktopUnlockTap)
    /// The attempt ended (releases the wake assertion).
    func finish()
}

/// The password while one attempt runs: UTF-16 units in memory this class owns, cut into
/// characters (grapheme clusters), overwritten with zeros by `wipe()` (and at the latest on
/// deinit). It has no description: printing it shows nothing of the password.
public final class DesktopSecret: CustomStringConvertible, CustomDebugStringConvertible, @unchecked Sendable {
    /// The longest password taken, in characters (a macOS password is far shorter).
    public static let maxCharacters = 256
    /// One key event carries at most this many UTF-16 units (as `text`, docs/DESKTOP.md §6).
    static let maxEventUnits = 16
    private var units: UnsafeMutableBufferPointer<UInt16>
    /// The end offset of each character in `units`.
    private var ends: [Int]
    private let lock = NSLock()
    private var wiped = false

    /// nil: empty, longer than `maxCharacters`, or a character longer than one key event carries.
    public init?(_ password: String) {
        var ends: [Int] = []
        var total = 0
        for c in password {
            let n = c.utf16.count
            guard n <= Self.maxEventUnits else { return nil }
            total += n
            ends.append(total)
            guard ends.count <= Self.maxCharacters else { return nil }
        }
        guard total > 0 else { return nil }
        units = .allocate(capacity: total)
        var i = 0
        for u in password.utf16 { units[i] = u; i += 1 }
        self.ends = ends
    }

    public var count: Int { lock.withLock { wiped ? 0 : ends.count } }

    /// Character `i` as UTF-16 units, for the duration of `body` only.
    func withCharacter<R>(_ i: Int, _ body: (UnsafeBufferPointer<UInt16>) -> R) -> R? {
        lock.withLock {
            guard !wiped, i >= 0, i < ends.count else { return nil }
            let start = i == 0 ? 0 : ends[i - 1]
            return body(UnsafeBufferPointer(rebasing: units[start..<ends[i]]))
        }
    }

    public var isWiped: Bool { lock.withLock { wiped } }

    public func wipe() {
        lock.withLock {
            guard !wiped else { return }
            wiped = true
            if let base = units.baseAddress { memset_s(base, units.count * 2, 0, units.count * 2) }
            units.deallocate()
            units = UnsafeMutableBufferPointer(start: nil, count: 0)
            for i in ends.indices { ends[i] = 0 }
            ends = []
        }
    }

    deinit { wipe() }
    public var description: String { "DesktopSecret(…)" }
    public var debugDescription: String { description }
}

/// The unlock procedure and its per-Mac state (one attempt at a time, the failure count).
/// Shared by every stream of a DesktopService.
public final class DesktopUnlocker: @unchecked Sendable {
    public enum Outcome: Equatable, Sendable {
        case ok, notLocked, noPermission, fieldNotFound, typingFailed, wrongPassword, busy, badRequest
        /// Another user (fast user switching) or the login window took the console during the attempt.
        case notOnConsole
        case rateLimited(retryAfter: Int)
        /// `unlock_result.reason` (nil for ok).
        public var reason: String? {
            switch self {
            case .ok: return nil
            case .notLocked: return "not_locked"
            case .noPermission: return "no_permission"
            case .fieldNotFound: return "field_not_found"
            case .typingFailed: return "typing_failed"
            case .wrongPassword: return "wrong_password"
            case .busy: return "busy"
            case .badRequest: return "bad_request"
            case .notOnConsole: return "not_on_console"
            case .rateLimited: return "rate_limited"
            }
        }
        /// Counted toward the rate limit: the attempt reached the lock screen and did not get in.
        var countsAsFailure: Bool {
            switch self {
            case .fieldNotFound, .typingFailed, .wrongPassword: return true
            default: return false
            }
        }
    }

    /// Seconds; the defaults are the contract's (docs/DESKTOP.md §5「远程解锁」). Tests shorten them.
    public struct Timing: Sendable {
        public var displayWake: Double = 3
        public var revealTotal: Double = 3
        public var revealTries = 4
        /// The first tries are Shift (HID tap, then session tap); the rest an ordinary character key
        /// (HID tap, then session tap).
        public var revealShiftTries = 2
        public var perCharacter: Double = 0.6
        public var perDelete: Double = 0.4
        public var unlock: Double = 6
        public var poll: Double = 0.05
        /// Between a key's down and its up (the guard is checked again in between).
        public var keyGap: Double = 0.005
        public init() {}
    }

    /// At most this many failed attempts within `window` seconds (a success clears them).
    public static let maxFailures = 3
    public static let window: Double = 300

    public var timing: Timing
    /// Monotonic seconds; `sleep` waits (tests advance a fake clock instead).
    private let now: () -> Double
    private let sleep: (Double) -> Void
    /// Wall-clock seconds, for the failure times (they outlive the process).
    private let wall: () -> Double
    /// The file the failure times are kept in (0600, timestamps only), so an App restart does not
    /// reset the allowance; nil: memory only.
    private let store: String?
    private let lock = NSLock()
    private var running = false
    private var failures: [Double] = []
    private var loaded = false

    public init(timing: Timing = Timing(), now: @escaping () -> Double = { Double(desktopHostMicros()) / 1e6 },
                sleep: @escaping (Double) -> Void = { usleep(UInt32(max(0, $0) * 1e6)) },
                wall: (() -> Double)? = nil, store: String? = nil) {
        self.timing = timing; self.now = now; self.sleep = sleep; self.store = store
        self.wall = wall ?? { Date().timeIntervalSince1970 }
    }

    /// Failed attempts that still count (tests).
    public var recentFailures: Int { lock.withLock { prune(); return failures.count } }
    /// An attempt is under way (build 97: the App does not restart itself meanwhile).
    public var isRunning: Bool { lock.withLock { running } }

    /// Under `lock`: loads the kept times once, drops the expired ones (and any far in the future:
    /// the clock was set back).
    private func prune() {
        if !loaded {
            loaded = true
            if let store, let data = FileManager.default.contents(atPath: store),
               let times = try? JSONSerialization.jsonObject(with: data) as? [Double] {
                failures = Array(times.prefix(Self.maxFailures * 4))
            }
        }
        let t = wall()
        let before = failures.count
        failures.removeAll { t - $0 >= Self.window || $0 - t > Self.window }
        if failures.count != before { save() }
    }

    /// Under `lock`: writes the times (0600, replaced atomically) when the directory exists.
    private func save() {
        guard let store else { return }
        let dir = (store as NSString).deletingLastPathComponent
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return }
        if failures.isEmpty { unlink(store); return }
        guard let data = try? JSONSerialization.data(withJSONObject: failures) else { return }
        let temp = store + ".tmp"
        unlink(temp)
        guard FileManager.default.createFile(atPath: temp, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        chmod(temp, 0o600)
        if rename(temp, store) != 0 { unlink(temp) }
    }

    /// Claims the one slot, or says why not (no permission, busy, rate limited). Asked on the
    /// stream's queue, so a second phone hears `busy` at once rather than waiting.
    public func claim(permissions: DesktopPermissions, screen: DesktopLockScreen?) -> Outcome? {
        guard screen != nil, permissions.accessibility, permissions.postEvents else { return .noPermission }
        return lock.withLock {
            if running { return .busy }
            prune()
            if failures.count >= Self.maxFailures, let oldest = failures.min() {
                return .rateLimited(retryAfter: min(Int(Self.window), max(1, Int((oldest + Self.window - wall()).rounded(.up)))))
            }
            running = true
            return nil
        }
    }

    /// Runs one claimed attempt (blocking: a background queue). `secret` is wiped before this
    /// returns, whatever the outcome. `wakeOnly`: the session saw the display asleep, not the lock
    /// screen; once woken, a Mac that is not locked is an `ok` without typing anything.
    /// `cancelled`: the stream went away or was revoked; checked before every key.
    public func run(_ secret: DesktopSecret, screen: DesktopLockScreen, wakeOnly: Bool = false,
                    cancelled: @escaping () -> Bool = { false }) -> Outcome {
        defer {
            secret.wipe()
            screen.finish()
        }
        let outcome = attempt(secret, screen: screen, wakeOnly: wakeOnly, cancelled: cancelled)
        lock.withLock {
            running = false
            prune()
            if outcome == .ok {
                if !failures.isEmpty { failures = []; save() }
            } else if outcome.countsAsFailure {
                failures.append(wall()); save()
            }
        }
        return outcome
    }

    /// Polls `condition` every `timing.poll` seconds for up to `seconds`.
    private func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = now() + seconds
        while true {
            if condition() { return true }
            if now() >= deadline { return false }
            sleep(timing.poll)
        }
    }

    private func attempt(_ secret: DesktopSecret, screen: DesktopLockScreen, wakeOnly: Bool, cancelled: () -> Bool) -> Outcome {
        guard secret.count > 0 else { return .badRequest }
        // 1. Wake the display (bounded).
        screen.wake()
        if screen.displayAsleep() { _ = wait(timing.displayWake) { !screen.displayAsleep() } }
        guard screen.onConsole() else { return .notOnConsole }
        guard screen.screenLocked() else { return wakeOnly ? .ok : .notLocked }
        guard !cancelled() else { return .typingFailed }

        /// Our session has the console, its lock screen is up, the stream is still there.
        func ours() -> Bool { !cancelled() && screen.onConsole() && screen.screenLocked() }
        /// A key that brings up the field: its down only while the field is not up yet, its up while
        /// the lock screen is still ours (the field may have come up with the down). Shift is always
        /// released (a modifier left down would follow the owner's own typing).
        func reveal(_ key: DesktopUnlockKey, via tap: DesktopUnlockTap) -> Bool {
            guard ours(), screen.secureFieldLength() == nil else { return false }
            screen.key(key, down: true, via: tap)
            sleep(timing.keyGap)
            guard key == .shift || ours() else { return false }
            screen.key(key, down: false, via: tap)
            return true
        }

        // 2. The password field: Shift first; when it does not come up, one ordinary character key
        //    (measured: the first character key brings it up). Never Return here.
        if screen.secureFieldLength() == nil {
            let each = timing.revealTotal / Double(max(1, timing.revealTries))
            var found = false
            for attempt in 0..<max(1, timing.revealTries) {
                let key: DesktopUnlockKey = attempt < timing.revealShiftTries ? .shift : .wake
                let n = key == .shift ? attempt : attempt - timing.revealShiftTries
                guard reveal(key, via: n % 2 == 0 ? .hid : .session) else { found = ours() && screen.secureFieldLength() != nil; break }
                if wait(each, { screen.secureFieldLength() != nil }) { found = true; break }
            }
            // Nothing of the password was typed: report without touching a field that may have come up
            // just now (it may hold what the owner is typing at the Mac).
            guard found else {
                guard screen.onConsole() else { return .notOnConsole }
                guard screen.screenLocked() else { return wakeOnly ? .ok : .notLocked }
                return .fieldNotFound
            }
        }

        // 3. Empty it first (someone may have typed at the Mac, or the waking key landed).
        guard !cancelled(), clear(screen) else { return abandon(screen) }

        // 4. Type, one character at a time, only into the lock screen's secure field: its down only
        //    while the field holds exactly what was typed so far, its up (no character) only while
        //    the field still has the focus.
        var tap = DesktopUnlockTap.hid
        var tapConfirmed = false
        let total = secret.count
        func typeCharacter(_ i: Int) -> Bool {
            guard ours(), screen.secureFieldLength() == i else { return false }
            guard secret.withCharacter(i, { screen.characterDown($0, via: tap) }) != nil else { return false }
            sleep(timing.keyGap)
            guard ours(), screen.secureFieldLength() != nil else { return false }
            screen.characterUp(via: tap)
            return true
        }
        for i in 0..<total {
            guard typeCharacter(i) else { return abandon(screen) }
            if wait(timing.perCharacter, { screen.secureFieldLength() == i + 1 }) { tapConfirmed = true; continue }
            // The first character did not land: the other measured route, once, under the same guard.
            guard !tapConfirmed else { return abandon(screen) }
            tap = tap == .hid ? .session : .hid
            guard typeCharacter(i), wait(timing.perCharacter, { screen.secureFieldLength() == i + 1 }) else { return abandon(screen) }
            tapConfirmed = true
        }

        // 5. Exactly the password's length in the field, still ours, then Return once (its up only
        //    while the field is still there: once the Mac unlocks, nothing more is posted).
        guard ours(), screen.secureFieldLength() == total else { return abandon(screen) }
        screen.key(.returnKey, down: true, via: .session)
        sleep(timing.keyGap)
        if ours(), screen.secureFieldLength() != nil { screen.key(.returnKey, down: false, via: .session) }

        // 6. Unlocked within the bound: in. The field is never touched after Return (it may hold
        //    what the owner types at the Mac by then); the stream going away ends the wait.
        _ = wait(timing.unlock) { !screen.screenLocked() || !screen.onConsole() || cancelled() }
        if !screen.onConsole() { return .notOnConsole }
        if !screen.screenLocked() { return .ok }
        return cancelled() ? .typingFailed : .wrongPassword
    }

    /// Stops: what was typed is cleared when the focus is still the secure field of our session's
    /// lock screen (never a key anywhere else); no Return. Off the console: no key at all.
    private func abandon(_ screen: DesktopLockScreen, _ outcome: Outcome = .typingFailed, unlocked: Outcome = .typingFailed) -> Outcome {
        guard screen.onConsole() else { return .notOnConsole }
        guard screen.screenLocked() else { return unlocked }
        if screen.secureFieldLength() != nil { _ = clear(screen) }
        return outcome
    }

    /// Deletes until the secure field is empty (bounded). Each Delete's down and up only while our
    /// session has the console, its lock screen is up and the field has the focus (also once the
    /// stream went away: emptying what was typed). True: focused and empty.
    private func clear(_ screen: DesktopLockScreen) -> Bool {
        func ready() -> Bool { screen.onConsole() && screen.screenLocked() && screen.secureFieldLength() != nil }
        guard var n = screen.secureFieldLength() else { return false }
        var budget = n + 4
        while n > 0, budget > 0 {
            guard ready() else { return false }
            screen.key(.delete, down: true, via: .session)
            sleep(timing.keyGap)
            guard ready() else { return false }
            screen.key(.delete, down: false, via: .session)
            budget -= 1
            let before = n
            _ = wait(timing.perDelete) { (screen.secureFieldLength() ?? -1) < before }
            guard let after = screen.secureFieldLength() else { return false }
            n = after
        }
        return n == 0
    }
}

/// The real lock screen (docs/DESKTOP.md §5「远程解锁」). Key events come from the HID system state
/// source, like the probe that measured them: a character as a key event carrying its Unicode
/// string (HID tap first, the session tap if the first character does not land); Delete and Return
/// as their virtual keys at the session tap (Delete measured both ways; Return judged by the lock
/// state afterwards).
public final class SystemLockScreen: DesktopLockScreen {
    private var assertion: IOPMAssertionID = 0
    private var holding = false
    private static let loginWindow = "com.apple.loginwindow"
    public init() {}

    public func screenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
    }

    public func onConsole() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session[kCGSessionOnConsoleKey as String] as? NSNumber)?.boolValue == true
    }

    public func displayAsleep() -> Bool { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }

    public func wake() {
        guard !holding else { return }
        var id: IOPMAssertionID = 0
        if IOPMAssertionDeclareUserActivity("Kitestring: remote unlock" as CFString, kIOPMUserActiveLocal, &id) == kIOReturnSuccess {
            assertion = id; holding = true
        }
    }

    public func finish() {
        if holding { IOPMAssertionRelease(assertion); holding = false }
    }

    public func secureFieldLength() -> Int? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let el = ref, CFGetTypeID(el) == AXUIElementGetTypeID() else { return nil }
        let element = el as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.5)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, Self.isLoginWindow(pid) else { return nil }
        // When the system reports a focused application, it must be that same loginwindow process.
        // Not required: the probe only measured the focused element's pid while locked, and a
        // missing attribute must not turn every attempt into field_not_found.
        var app: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &app) == .success,
           let a = app, CFGetTypeID(a) == AXUIElementGetTypeID() {
            var appPID: pid_t = 0
            if AXUIElementGetPid(a as! AXUIElement, &appPID) == .success, appPID != pid { return nil }
        }
        func string(_ attribute: String) -> String? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &v) == .success ? v as? String : nil
        }
        guard string(kAXRoleAttribute) == kAXTextFieldRole as String, string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole as String else { return nil }
        // The value of a secure field is its bullets: only their number is used.
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success, let bullets = value as? String else { return nil }
        // The queries above can block (0.5 s each): the system focus is read again last and must
        // still be this same element, so a caller posts right after a fresh focus check.
        var again: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &again) == .success,
              let now = again, CFEqual(now, element) else { return nil }
        return bullets.count
    }

    static func isLoginWindow(_ pid: pid_t) -> Bool {
        if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == loginWindow { return true }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return String(cString: buffer) == "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
    }

    private static let shift: CGKeyCode = 56, delete: CGKeyCode = 51, returnKey: CGKeyCode = 36, a: CGKeyCode = 0

    /// One keyboard event: `units` is its whole character (empty: none, also for a key-up).
    private func post(_ code: CGKeyCode, down: Bool, units: UnsafeBufferPointer<UInt16>?, flags: CGEventFlags, tap: DesktopUnlockTap) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        if let units, let base = units.baseAddress, units.count > 0 {
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
        } else {
            var none: UniChar = 0
            event.keyboardSetUnicodeString(stringLength: 0, unicodeString: &none)
        }
        event.post(tap: tap == .hid ? .cghidEventTap : .cgSessionEventTap)
    }

    public func characterDown(_ units: UnsafeBufferPointer<UInt16>, via tap: DesktopUnlockTap) {
        guard units.count > 0 else { return }
        post(Self.a, down: true, units: units, flags: [], tap: tap)
    }

    public func characterUp(via tap: DesktopUnlockTap) { post(Self.a, down: false, units: nil, flags: [], tap: tap) }

    public func key(_ key: DesktopUnlockKey, down: Bool, via tap: DesktopUnlockTap) {
        switch key {
        case .shift: post(Self.shift, down: down, units: nil, flags: down ? .maskShift : [], tap: tap)
        case .delete: post(Self.delete, down: down, units: nil, flags: [], tap: tap)
        case .returnKey: post(Self.returnKey, down: down, units: nil, flags: [], tap: tap)
        case .wake:
            if down {
                let letter: [UInt16] = Array("a".utf16)
                letter.withUnsafeBufferPointer { post(Self.a, down: true, units: $0, flags: [], tap: tap) }
            } else {
                post(Self.a, down: false, units: nil, flags: [], tap: tap)
            }
        }
    }
}
