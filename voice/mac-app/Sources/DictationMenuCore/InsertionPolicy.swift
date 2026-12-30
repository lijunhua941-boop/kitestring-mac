import Foundation

/// Where a finished dictation goes. Mirrors production: paste whenever the dictation is still the
/// current one and the user is still in the app where they started. Focus/selection/typing are
/// deliberately NOT checked for the first insertion (hands-free users click and type while talking);
/// they only gate replacing the inserted text with the polished version.
public enum InsertionPolicy {
    public enum Decision: Equatable, Sendable { case paste, copyToClipboard }

    public static func initial(sessionCurrent: Bool, sameApp: Bool) -> Decision {
        sessionCurrent && sameApp ? .paste : .copyToClipboard
    }

    /// Seconds after insertion during which the raw text may still be swapped for the polish.
    public static func replaceWindow(chars: Int) -> TimeInterval { 25 + Double(chars) * 0.04 }

    /// Replacing the inserted raw text keeps production's strict checks (the AX element/caret checks
    /// happen in TextInserter.replace on top of this).
    public static func mayReplace(sessionCurrent: Bool, sameApp: Bool, userInputSinceInsertion: Bool,
                                  elapsed: TimeInterval, chars: Int) -> Bool {
        sessionCurrent && sameApp && !userInputSinceInsertion && elapsed <= replaceWindow(chars: chars)
    }
}

/// Text of dictations that were superseded (or could not be pasted) waits here until no paste
/// is in flight, so it never lands on the pasteboard while another dictation's ⌘V is pending.
/// Several texts are joined in order so none is overwritten: a text stays part of what goes on
/// the clipboard until the user has had it there (`claimed()`), so two dictations finishing one
/// after the other land as "A\nB", not as B over A.
public struct DeferredClipboard: Sendable {
    public private(set) var queued: [String] = []
    /// Texts already put on the clipboard but not yet claimed by the user.
    public private(set) var unclaimed: [String] = []
    /// What was last handed to the clipboard, and when (uptime seconds).
    public private(set) var handedOff: String?
    private var handedOffAt: TimeInterval = 0
    /// Unclaimed text older than this is not kept in front of a newer hand-off: by then it was
    /// either pasted or abandoned, and repeating it would be the worse surprise.
    public static let keepUnclaimed: TimeInterval = 10 * 60
    public init() {}

    /// Returns the text to put on the clipboard now, or nil if it has to wait for the paste in flight.
    public mutating func offer(_ text: String, pasteInFlight: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        queued.append(text)
        return pasteInFlight ? nil : flush(now: now)
    }

    /// Call when the paste in flight has completed.
    public mutating func pasteFinished(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? { flush(now: now) }

    /// The user took the clipboard: what was on it no longer needs preserving.
    public mutating func claimed() { unclaimed = []; handedOff = nil }

    /// A ⌘V typed by the user (not the app's own synthetic paste) while the hand-off is on the
    /// clipboard: that is the claim.
    public mutating func userPasted(clipboard current: String?) {
        if let handedOff, current == handedOff { claimed() }
    }

    /// The clipboard as seen now. Outside the app's own paste window (which puts the pasted text
    /// there briefly and restores the clipboard after), something else on it means the user
    /// moved on and the hand-off is no longer pending.
    public mutating func noteClipboard(current: String?, pasteInFlight: Bool) {
        guard !pasteInFlight, let handedOff, current != handedOff else { return }
        claimed()
    }

    private mutating func flush(now: TimeInterval) -> String? {
        guard !queued.isEmpty else { return nil }
        if now - handedOffAt > Self.keepUnclaimed { unclaimed = [] }
        unclaimed += queued
        queued = []
        let text = unclaimed.joined(separator: "\n")
        handedOff = text; handedOffAt = now
        return text
    }
}
