import Foundation

/// Build 107 (R1-B, Astra r1 #6–#8, r2 #5/#6/#8/#16): the owner's clipboard while a remote-desktop
/// client's text goes through it, one per service (the pasteboard is shared by every stream of
/// this Mac, so two phones never save each other's temporary text as "the owner's").
///
/// Ownership is proven, never assumed: the board is cleared only while its change count is the
/// one expected (the snapshot's, or this hold's last write), and a write's identity is the change
/// count the clearing itself returned (`DesktopBoardWrite.cleared`): another writer in between
/// moves the count, so it is never taken for this hold's. Every write, put-back and ⌘V happens
/// under the hold's lock (an internal change is noted before anyone can sample the board), and
/// neither a write nor a put-back comes within `rewriteGap` of a ⌘V (the recipient has had its
/// time to read the board), whichever stream posted it.
///
/// The first write saves the owner's items (taken whole beforehand, off the session queue, with
/// the change count they were read at); later writes while the board still holds the last one
/// keep that save. It is put back `restoreAfter` seconds after the last ⌘V (rescheduled by each),
/// or as soon as allowed when a stream's watch moves or ends, a run is abandoned, the phone
/// pastes or copies; only while the board still holds this hold's last write (a copy by anyone
/// since is the owner's newer clipboard and stays). A put-back the board refuses keeps the save:
/// it is tried again three times, 0.5 s apart, then at every later chance (a ⌘V, a put-back
/// asked for, a write), and no other text is written over it meanwhile.
///
/// Astra r4 #2/#3/#7: the phone's own `paste` is a transaction of the hold too (`beginOutside` →
/// `pasteOutside` or `abandonOutside`): the owner's original (its snapshot, or the save a remote
/// run still holds) is kept here until the ⌘V is posted, and a failure puts it back with the
/// same retries. While it is open nobody else writes, puts back or presses ⌘C / ⌘V. Copy and the
/// phone's ordinary ⌘C / ⌘X / ⌘V keys go through `clipboardKey` (after the last ⌘V's read; an
/// ordinary ⌘V only once the owner's original is back on the board).
public final class DesktopClipboardHold: @unchecked Sendable {
    private let lock = NSLock()
    private var saved: [[String: Data]]?
    /// The change count of this hold's last clearing of the board (valid while `saved`).
    private var written = -1
    /// Automatic put-backs were refused: the save is kept, nothing else is written.
    private var stuck = false
    private var reported = false
    private var serial = 0
    /// The automatic retries of a refused put-back (Astra r5 #3): their own token, so a later
    /// chance that is refused too never cancels them.
    private var retryToken = 0
    private var retrying = false
    /// Astra r6/r7 (P1): every write's number (a shutdown's put-back never touches a later
    /// transaction, a save reused by a later write included). Its own lock: read by the service
    /// without waiting for board I/O under `lock`.
    private let tokenLock = NSLock()
    private var transaction = 0
    public var transactionToken: Int { tokenLock.withLock { transaction } }
    /// Astra r10 (P1 #3): a remote run's write waiting for its ⌘V (its count, transaction, when).
    /// Nobody else puts the save back or writes over it meanwhile (`inFlightWait`, at most
    /// `inFlightLimit`); the run itself (its token) may.
    private var inFlight: (count: Int, token: Int, since: UInt64)?
    public static var inFlightLimit: Double = 3
    private func blockedByInFlight(_ board: DesktopPasteboard, token: Int?) -> Bool {
        guard let f = inFlight, token != f.token else { return false }
        guard desktopHostMicros() &- f.since < UInt64(Self.inFlightLimit * 1_000_000), board.changeCount == f.count else { inFlight = nil; return false }
        return true
    }
    private func nextTransaction() { tokenLock.withLock { transaction += 1 } }
    /// Astra r7 #5: how long an exact-recipient check stays valid for the key that follows it.
    public static var exactFreshness: Double = 0.1
    /// Astra r17: a writer's final live checks and count read together within this (µs).
    public static var writeFreshness: UInt64 = 30_000
    /// Astra r19: a write whose final checks were only slow is asked again (`.wait`) this soon, this often.
    public static var staleWriteRetry: Double = 0.01
    public static var staleWriteLimit = 3
    private var staleWrites = 0
    private var internalCounts: [Int] = []
    /// Host µs before which neither a write nor a put-back happens (the last ⌘V's read).
    private var quietUntil: UInt64 = 0
    /// The phone's own paste is between its write and its ⌘V (the board's count of its write).
    private var outside: Int?
    /// How long others wait while that transaction is open (it is one synchronous step).
    static let outsideWait = 0.02
    private let timers = DispatchQueue(label: "desktop.clipboard.hold", qos: DesktopQoS.control)
    public static var retryAfter: Double = 0.5
    /// After a ⌘V, the board is left alone this long (the recipient reads it).
    public static var rewriteGap: Double = 0.3
    /// A put-back that failed for good (the service logs it).
    public var onStuck: (@Sendable () -> Void)?

    public init() {}

    public enum Write: Equatable {
        /// On the board; the change count is this write's identity.
        case written(Int)
        /// Not yet: a ⌘V's read is still due; ask again after this many seconds.
        case wait(Double)
        /// No save was given (or it was not of the board as it is now).
        case unsaved
        /// The board is not the one expected (the owner copied meanwhile): nothing written.
        case changed
        /// The board refused it, or an earlier put-back is still outstanding.
        case refused
        /// Not written, and the board was cleared: the owner's original is not back (yet; a put-back
        /// the board refused is kept and tried again). Only from `beginOutside`.
        case lost
    }

    /// Whether a save is held and the board still holds the last write (that save is reused,
    /// no snapshot needed). A board changed since: the save is dropped (the change is the owner's).
    public func holds(_ board: DesktopPasteboard) -> Bool {
        lock.withLock {
            // The phone's paste under way: its save is not a run's to reuse (a snapshot is taken).
            if outside != nil { return false }
            if saved != nil, board.changeCount != written { drop() }
            return saved != nil
        }
    }

    /// Writes `string`. With nothing held (or the board changed since the last write), `snapshot`
    /// becomes the save: its count must still be the board's, checked right before clearing.
    /// Astra r7 #3: `check()` (the stream open, the Mac unlocked as it is now) right before the
    /// board is touched, after any wait for the lock; false: nothing written (`.refused`).
    /// Astra r15 (P1 #1): `save` — a run that borrowed that save reuses only it (another save held:
    /// `.changed`); `fresh` — a run retaking its own snapshot never adopts a save held meanwhile.
    public func write(_ string: String, to board: DesktopPasteboard, snapshot: (items: [[String: Data]], count: Int)?,
                      save: Int? = nil, fresh: Bool = false,
                      check: () -> Bool = { true }, quick: () -> Bool = { true }, onToken: (Int) -> Void = { _ in }) -> Write {
        lock.withLock { () -> Write in
            let now = desktopHostMicros()
            if now < quietUntil { return .wait(Double(quietUntil - now) / 1_000_000) }
            if outside != nil { return .wait(Self.outsideWait) }
            if blockedByInFlight(board, token: nil) { return .wait(Self.outsideWait) }
            if stuck {
                restoreLocked(board, attempt: 3)
                if saved != nil { return .refused }
                // Put back just now: the snapshot (if any) was of the temporary text, not the owner's.
                return .changed
            }
            let expected: Int
            var freshItems: [[String: Data]]?
            if saved != nil, board.changeCount == written {
                if fresh { return .changed }
                if let save, save != saveID { return .changed }
                expected = written
            } else {
                if saved != nil { drop() }
                guard let snapshot else { return .unsaved }
                guard board.changeCount == snapshot.count else { return .changed }
                freshItems = snapshot.items
                expected = snapshot.count
            }
            // Astra r7/r8 #3: checked last, right before the board is touched.
            guard check() else { return .refused }
            // Astra r9 #3: and once more inside the writer, after its own last count read. Astra r10
            // (P1 #4): the save, the timers and the transaction change only once it passes (right
            // before the clear); refused there, nothing of the hold's state has moved.
            var refusedByCheck = false, changedInCheck = false, staleInCheck = false
            let w = board.writeString(string, ifCount: expected, check: {
                let started = desktopHostMicros()
                guard check() else { refusedByCheck = true; return false }
                // Astra r16 (P0 #2): the count once more after the (possibly slow) live checks, right
                // before the hold's state moves and the board is cleared. Astra r17: those checks and
                // that read within `writeFreshness`, then the caller's cheap conditions (no system query).
                guard board.changeCount == expected else { changedInCheck = true; return false }
                guard desktopHostMicros() &- started <= Self.writeFreshness else { staleInCheck = true; return false }
                guard quick() else { refusedByCheck = true; return false }
                if let freshItems { saved = freshItems; saveID += 1 }
                serial += 1   // a put-back still due waits for this write's ⌘V
                nextTransaction()
                return true
            })
            if refusedByCheck { staleWrites = 0; return .refused }
            // Astra r19 (P1 #4): checks that only took too long (a busy Mac): nothing changed, asked
            // again shortly, at most `staleWriteLimit` times in a row, then refused.
            if staleInCheck { staleWrites += 1; if staleWrites > Self.staleWriteLimit { staleWrites = 0; return .refused }; return .wait(Self.staleWriteRetry) }
            staleWrites = 0
            if changedInCheck { return .changed }
            if let c = w.cleared { written = c; note(c) }
            if w.ok, let c = w.cleared {
                inFlight = (c, transactionToken, desktopHostMicros())
                onToken(transactionToken); return .written(c)
            }
            // Not written. Cleared by this hold and still its own: the owner's put back at once.
            if w.cleared != nil, board.changeCount == written { restoreLocked(board, attempt: 0); return .refused }
            // Untouched and still this hold's last write: the save stays. Otherwise the board is
            // the owner's (or another writer's): the save is dropped, their content stays.
            if board.changeCount != written { drop() }
            return w.cleared == nil && board.changeCount != expected ? .changed : .refused
        }
    }

    /// ⌘V for the write `count`, with nothing else touching the board in between: the save is
    /// held, the board holds exactly that write, and `check()` (cheap: the recipient still in
    /// front, the stream open) says nil; then `send()` (false: nothing could be posted). On
    /// success the board is left alone `rewriteGap` and the put-back is due `restoreAfter`
    /// from now. nil when posted, else the reason.
    public func paste(_ board: DesktopPasteboard, written count: Int, restoreAfter: Double, checkedAt: UInt64? = nil,
                      check: () -> String?, send: () -> Bool) -> String? {
        lock.withLock { () -> String? in
            // The board first; the stream and recipient last, right before the key (Astra r3 #4).
            guard saved != nil, !stuck, written == count, board.changeCount == count else { return "clipboard_changed" }
            // Astra r7 #5: the exact recipient was checked too long ago (the lock or the board was slow).
            if let checkedAt, desktopHostMicros() &- checkedAt > UInt64(Self.exactFreshness * 1_000_000) { return Self.staleCheck }
            if let why = check() { return why }
            // Astra r17 (P0 #3): the board still exactly that write after the (slow) final checks.
            guard board.changeCount == count else { return "clipboard_changed" }
            // Astra r8 #4: still fresh after the final checks (they query the system too).
            if let checkedAt, desktopHostMicros() &- checkedAt > UInt64(Self.exactFreshness * 1_000_000) { return Self.staleCheck }
            guard send() else { return "post_failed" }
            quietUntil = desktopHostMicros() + UInt64(Self.rewriteGap * 1_000_000)
            if inFlight?.count == count { inFlight = nil }   // pasted: the quiet gap takes over
            scheduleLocked(board, after: restoreAfter)
            return nil
        }
    }

    /// The exact-recipient check is too old for the key: checked again, then asked again.
    public static let staleCheck = "stale_check"

    /// Whether the board still holds exactly the write `count` (tests and the settle check).
    public func owns(_ board: DesktopPasteboard, written count: Int) -> Bool {
        lock.withLock { saved != nil && !stuck && written == count && board.changeCount == count }
    }

    /// The save put back `after` seconds from now unless another write comes first.
    /// Astra r7 (P1): never waits for the lock on the caller's thread (it may be held across board
    /// I/O): the request goes to the hold's own queue.
    /// Astra r8 (P1): only for the transaction current when it was asked for (`transactionToken`
    /// then): a later write, a reused save included, is never undone by it.
    public func scheduleRestore(_ board: DesktopPasteboard, after: Double, token: Int? = nil) {
        let token = token ?? transactionToken
        timers.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { if self.transactionToken == token { self.scheduleLocked(board, after: after) } }
        }
    }

    /// The save put back as soon as allowed (now, or once the last ⌘V's read is over). true when
    /// nothing is held afterwards.
    @discardableResult
    public func restoreNow(_ board: DesktopPasteboard, token: Int? = nil) -> Bool {
        lock.withLock { () -> Bool in
            guard saved != nil else { return true }
            // Astra r10 (P1 #3): another run's write still waiting for its ⌘V is left alone.
            if blockedByInFlight(board, token: token) { return false }
            // Astra r11 (P1 #3): a run's own put-back only for its own, still current transaction.
            if let token, token != transactionToken { return false }
            let now = desktopHostMicros()
            if now < quietUntil { scheduleLocked(board, after: Double(quietUntil - now) / 1_000_000); return false }
            if outside != nil { return false }
            restoreLocked(board, attempt: stuck ? 3 : 0)
            return saved == nil
        }
    }

    /// Host µs before which the board is left alone (0: not now).
    public var quietDeadline: UInt64 { lock.withLock { quietUntil } }

    /// Whether a save is held (tests).
    public var holding: Bool { lock.withLock { saved != nil } }

    /// A change count this process made (a write or a put-back), not the owner's.
    public func isInternal(_ count: Int) -> Bool { lock.withLock { internalCounts.contains(count) } }

    /// The board's change count and whether this process made it, read together under the lock
    /// (an internal write is noted before its count can be seen here).
    public func sample(_ board: DesktopPasteboard) -> (count: Int, internal: Bool) {
        lock.withLock { let c = board.changeCount; return (c, internalCounts.contains(c)) }
    }

    /// The phone's own `paste` written (Astra r4 #3): the owner's original kept in the hold until
    /// its ⌘V — the save a remote run still holds while the board holds that run's write (the
    /// owner's, never the run's text), else `snapshot` while it is still the board's. Never
    /// within `rewriteGap` of a ⌘V, nor during another stream's transaction (`.wait`); a save the
    /// board keeps refusing to take back is never written over (`.refused`). A write the board
    /// refuses after clearing puts the original back (with the usual retries).
    /// Astra r18: `observed`, the board's count when the snapshot was asked for (with or without
    /// one): changed since, nothing is cleared (`.changed`, the caller takes another snapshot).
    public func beginOutside(_ string: String, to board: DesktopPasteboard, snapshot: (items: [[String: Data]], count: Int)?,
                             observed: Int? = nil, check: () -> Bool = { true }, quick: () -> Bool = { true }) -> Write {
        lock.withLock { () -> Write in
            let now = desktopHostMicros()
            if now < quietUntil { return .wait(Double(quietUntil - now) / 1_000_000) }
            if outside != nil { return .wait(Self.outsideWait) }
            if blockedByInFlight(board, token: nil) { return .wait(Self.outsideWait) }
            var expected: Int?
            var adopted = false
            if saved != nil {
                if stuck {
                    // Astra r5 #3: a save the board keeps refusing is never written over: one more
                    // try now; still refused, nothing is written.
                    restoreLocked(board, attempt: 3)
                    if saved != nil { return .refused }
                    // Astra r6 #4: put back just now: the owner's original is the board's again,
                    // and nobody holds it; nothing is cleared (the caller snapshots it first).
                    return .changed
                } else if board.changeCount == written {
                    expected = written; adopted = true
                } else {
                    drop()
                }
            }
            if !adopted, let snapshot {
                // Astra r5 #2: a snapshot of a board that changed since (the owner copied, a
                // put-back) is not the owner's clipboard: nothing is cleared (the caller takes
                // another). With no snapshot at all, the paste goes on without one (the contract).
                guard board.changeCount == snapshot.count else { return .changed }
                expected = snapshot.count
            } else if !adopted, let observed {
                // Astra r18 (P0 #2): no snapshot, but the board seen then: still that board, or nothing.
                guard board.changeCount == observed else { return .changed }
                expected = observed
            }
            // Astra r17 (P0 #2): the count the checks begin from (with no snapshot too), read before them.
            let seen = expected ?? board.changeCount
            // Astra r7/r8 #3: the stream open, the Mac unlocked and the target current, checked
            // last (after any wait for the lock and the board's count reads), right before the board
            // is touched; refused, nothing is kept or written.
            guard check() else { return .refused }
            // Astra r9 #3 / r10 (P1 #4): once more inside the writer; the hold's state changes only
            // once it passes, right before the clear.
            var refusedByCheck = false, changedInCheck = false, staleInCheck = false
            // Astra r16/r17 (P0 #2): that count is the board's still when the checks end, right before
            // the hold's state moves and the board is cleared; the checks and that read within
            // `writeFreshness`, then the caller's cheap conditions.
            let w = board.writeString(string, ifCount: expected, check: {
                let started = desktopHostMicros()
                guard check() else { refusedByCheck = true; return false }
                guard board.changeCount == seen else { changedInCheck = true; return false }
                guard desktopHostMicros() &- started <= Self.writeFreshness else { staleInCheck = true; return false }
                guard quick() else { refusedByCheck = true; return false }
                if !adopted, let snapshot { saved = snapshot.items; saveID += 1 }
                serial += 1   // no put-back while this paste is under way
                nextTransaction()
                return true
            })
            if refusedByCheck { staleWrites = 0; return .refused }
            // Astra r19 (P1 #4): checks that only took too long (a busy Mac): nothing changed, asked
            // again shortly, at most `staleWriteLimit` times in a row, then refused.
            if staleInCheck { staleWrites += 1; if staleWrites > Self.staleWriteLimit { staleWrites = 0; return .refused }; return .wait(Self.staleWriteRetry) }
            staleWrites = 0
            if changedInCheck { return .changed }
            if let c = w.cleared { note(c); if saved != nil { written = c } }
            if w.ok, let c = w.cleared { outside = c; return .written(c) }
            if saved != nil {
                if w.cleared != nil, board.changeCount == written {
                    restoreLocked(board, attempt: 0)
                    return saved == nil ? .refused : .lost
                }
                if board.changeCount != written { drop() }   // someone else's content: it stays
                else { scheduleLocked(board, after: 0) }      // untouched: the held save as before
            } else if w.cleared != nil, board.changeCount == w.cleared {
                return .lost   // cleared, nothing to put back
            }
            return w.cleared == nil ? .changed : .refused
        }
    }

    /// The phone's own `paste` ⌘V for its write `count`: the board still holds it, `check()` nil
    /// right before the key, then `send()`. Posted: the board is left alone `rewriteGap`, and the
    /// pasted text stays on the clipboard (as the phone's paste always has; the save is let go).
    /// Not posted: the transaction stays open for `abandonOutside`. nil when posted, else the reason.
    public func pasteOutside(_ board: DesktopPasteboard, written count: Int, checkedAt: UInt64? = nil, check: () -> String?, send: () -> Bool) -> String? {
        lock.withLock { () -> String? in
            guard outside == count, board.changeCount == count else { return "clipboard_changed" }
            if let checkedAt, desktopHostMicros() &- checkedAt > UInt64(Self.exactFreshness * 1_000_000) { return Self.staleCheck }
            if let why = check() { return why }
            // Astra r17 (P0 #3): the board still exactly the paste's write after the (slow) final checks.
            guard board.changeCount == count else { return "clipboard_changed" }
            // Astra r8 #4: still fresh after the final checks (they query the system too).
            if let checkedAt, desktopHostMicros() &- checkedAt > UInt64(Self.exactFreshness * 1_000_000) { return Self.staleCheck }
            guard send() else { return "post_failed" }
            quietUntil = desktopHostMicros() + UInt64(Self.rewriteGap * 1_000_000)
            outside = nil
            if saved != nil { drop() }
            return nil
        }
    }

    /// The phone's own `paste` not posted: the owner's original back while the board still holds
    /// its write `count` (a refused put-back is kept and tried again). true when the owner's
    /// clipboard is as it was (or someone else's newer content is there), false when the pasted
    /// text is still on it.
    @discardableResult
    public func abandonOutside(_ board: DesktopPasteboard, written count: Int) -> Bool {
        lock.withLock { () -> Bool in
            if outside == count { outside = nil }
            guard saved != nil else { return board.changeCount != count }
            guard board.changeCount == written else { drop(); return true }
            restoreLocked(board, attempt: 0)
            return saved == nil
        }
    }

    public enum KeyResult: Equatable {
        /// Posted; the board's change count right before the key.
        case posted(Int)
        /// Not yet: a ⌘V's read or the phone's paste is under way; ask again after this many seconds.
        case wait(Double)
        /// Not posted: the reason.
        case refused(String)
    }

    /// Astra r4 #2: a ⌘C / ⌘X (`paste` false) or ⌘V (`paste` true) by the phone (its `copy`, or the
    /// ordinary key) posted under the hold's lock: never within `rewriteGap` of any stream's ⌘V
    /// nor during the phone's paste. A save still held is put back first; for ⌘V it must be (the
    /// owner's own clipboard is what an ordinary ⌘V pastes), else `clipboard_busy`. `check()` nil
    /// right before the key, then `send()`.
    /// Astra r6 #6: `prepare()` (the exact recipient, an AX check) runs after the clipboard work
    /// and outside the lock; the board is then checked again (anything written meanwhile: `.wait`).
    public func clipboardKey(_ board: DesktopPasteboard, paste: Bool, prepare: () -> String? = { nil },
                             check: () -> String?, send: () -> Bool) -> KeyResult {
        // Astra r18 (P1 #2): the lock only tried (the caller holds the focus lock): taken, `.wait`
        // and the caller waits its turn again within its own deadline.
        guard lock.try() else { return .wait(Self.contendedWait) }
        let first: KeyResult? = { () -> KeyResult? in
            defer { lock.unlock() }
            let now = desktopHostMicros()
            if now < quietUntil { return .wait(Double(quietUntil - now) / 1_000_000) }
            if outside != nil { return .wait(Self.outsideWait) }
            if blockedByInFlight(board, token: nil) { return .wait(Self.outsideWait) }
            if saved != nil { restoreLocked(board, attempt: stuck ? 3 : 0) }
            if paste, saved != nil { return .refused("clipboard_busy") }
            return nil
        }()
        if let first { return first }
        if let why = prepare() { return .refused(why) }
        let preparedAt = desktopHostMicros()
        guard lock.try() else { return .wait(Self.contendedWait) }
        defer { lock.unlock() }
        return { () -> KeyResult in
            let now = desktopHostMicros()
            if now < quietUntil { return .wait(Double(quietUntil - now) / 1_000_000) }
            if outside != nil || saved != nil { return .wait(Self.outsideWait) }
            // Astra r7 #5: the lock or the board read was slow: the exact recipient is checked again.
            if desktopHostMicros() &- preparedAt > UInt64(Self.exactFreshness * 1_000_000) { return .wait(0) }
            if let why = check() { return .refused(why) }
            // Astra r17 (P0 #3): the count a copy is compared with read after the (slow) final checks,
            // right before the key (an owner copy during them is not taken for the key's).
            let before = board.changeCount
            // Astra r8 #4: and once more after the final checks (they query the system too).
            if desktopHostMicros() &- preparedAt > UInt64(Self.exactFreshness * 1_000_000) { return .wait(0) }
            guard send() else { return .refused("post_failed") }
            if paste { quietUntil = desktopHostMicros() + UInt64(Self.rewriteGap * 1_000_000) }
            return .posted(before)
        }()
    }
    /// Astra r18: how soon a clipboard key that found the hold busy asks again.
    public static var contendedWait: Double = 0.01

    /// Astra r4 #7: the service stops (the App quits; the streams are closed, no new ⌘V comes).
    /// The owner's original goes back here, synchronously, within `seconds`: after a ⌘V already
    /// posted has had its read, retried while the board refuses it. false (logged by the service)
    /// when it could not be put back in time.
    @discardableResult
    /// `token`: `transactionToken` when the service stopped (Astra r7: taken by the caller before
    /// this runs; any later write, a reused save included, is not this drain's).
    public func finish(_ board: DesktopPasteboard, within seconds: Double = 2.5, token: Int? = nil) -> Bool {
        let end = desktopHostMicros() + UInt64(seconds * 1_000_000)
        let generation = token ?? transactionToken
        while true {
            let wait: UInt64? = lock.withLock {
                // Astra r6/r7 (P1): only the transaction held when the service stopped (a service
                // started again meanwhile has its own).
                guard saved != nil, transactionToken == generation else { return nil }
                let now = desktopHostMicros()
                if now < quietUntil { return quietUntil - now }
                if outside != nil { return UInt64(Self.outsideWait * 1_000_000) }
                serial += 1; retryToken += 1; retrying = false   // the timers stand down: this loop retries
                if restoreOnce(board) { return nil }
                stuck = true
                return UInt64(Self.retryAfter * 1_000_000)
            }
            guard let wait else { return true }
            if desktopHostMicros() + wait > end {
                lock.withLock { if saved != nil, transactionToken == generation, !reported { reported = true; onStuck?() } }
                return false
            }
            usleep(UInt32(min(wait, 1_000_000)))
        }
    }

    private func note(_ count: Int) {
        internalCounts.append(count)
        if internalCounts.count > 32 { internalCounts.removeFirst(internalCounts.count - 32) }
    }

    /// Astra r12 (P1 #4): the board's count right after this hold's own put-back (nil: none since,
    /// or someone else wrote first).
    private var restoredAt: (count: Int, save: Int)?
    /// Astra r14 (P1 #1): each save's own number (a borrower names the save it wrote over).
    private var saveID = 0
    /// The board is still exactly what this hold put back (nobody wrote since).
    public func showsOwnRestore(_ board: DesktopPasteboard) -> Bool { lock.withLock { restoredAt.map { board.changeCount == $0.count } ?? false } }
    /// Astra r13/r14 (P1): the count of this hold's put-back of save `save` while the board still
    /// shows it (nil: another save's, someone wrote since, or none).
    public func ownRestoreCount(_ board: DesktopPasteboard, save: Int) -> Int? {
        lock.withLock { () -> Int? in
            guard let r = restoredAt, r.save == save, board.changeCount == r.count else { return nil }
            return r.count
        }
    }
    /// The save `holds(board)` would reuse, by number (nil: none held, or not reusable).
    public func heldSave(_ board: DesktopPasteboard) -> Int? {
        lock.withLock { () -> Int? in
            if outside != nil { return nil }
            if saved != nil, board.changeCount != written { drop() }
            return saved != nil ? saveID : nil
        }
    }

    private func drop() { saved = nil; stuck = false; reported = false; serial += 1; retryToken += 1; retrying = false }

    private func scheduleLocked(_ board: DesktopPasteboard, after: Double) {
        serial += 1
        let s = serial
        timers.asyncAfter(deadline: .now() + max(0, after)) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard self.serial == s, self.saved != nil else { return }
                let now = desktopHostMicros()
                if now < self.quietUntil { self.scheduleLocked(board, after: Double(self.quietUntil - now) / 1_000_000); return }
                if self.outside != nil { self.scheduleLocked(board, after: Self.outsideWait); return }
                self.restoreLocked(board, attempt: self.stuck ? 3 : 0)
            }
        }
    }

    /// One put-back: true when nothing is held afterwards (put back, or the board is someone
    /// else's now), false when the save is kept (the board refused it and is still this hold's).
    private func restoreOnce(_ board: DesktopPasteboard) -> Bool {
        guard let items = saved else { return true }
        // Changed since by someone else: their content stays, the save is dropped.
        guard board.changeCount == written else { drop(); restoredAt = nil; return true }
        let r = board.restore(items, ifCount: written)
        if let c = r.cleared { note(c) }
        if r.ok { let id = saveID; drop(); restoredAt = r.cleared.map { ($0, id) }; return true }   // Astra r13/r14: the put-back's own count, of which save
        if let c = r.cleared, board.changeCount == c {
            written = c   // cleared by this hold just now, still its own: the save is kept
            return false
        }
        if board.changeCount != written { drop(); return true }   // another writer took the board meanwhile
        return false
    }

    /// `attempt` 0: a put-back that, refused, starts the automatic retries (`retryAfter` apart,
    /// attempts 1…3); 3: a later chance (a ⌘V, a put-back asked for, a write) or the last retry.
    /// A later chance that is refused leaves retries still under way as they are (Astra r5 #3);
    /// the failure is reported once, when no retry is left.
    private func restoreLocked(_ board: DesktopPasteboard, attempt: Int) {
        guard saved != nil else { return }
        if attempt == 0 { serial += 1 }   // a put-back now: the one scheduled after a ⌘V stands down
        if restoreOnce(board) { return }
        stuck = true
        guard attempt < 3 else {
            if !retrying, !reported { reported = true; onStuck?() }
            return
        }
        armRetry(board, attempt: attempt + 1)
    }

    private func armRetry(_ board: DesktopPasteboard, attempt: Int) {
        retrying = true
        retryToken += 1
        let t = retryToken
        timers.asyncAfter(deadline: .now() + Self.retryAfter) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard self.retryToken == t, self.saved != nil else { return }
                if self.outside != nil { self.armRetry(board, attempt: attempt); return }
                self.retrying = false
                self.restoreLocked(board, attempt: attempt)
            }
        }
    }
}
