import CoreGraphics
import Foundation

/// 手机版式 (docs/DESKTOP.md §5): the size a watched window is set to so desktop apps reflow to a
/// narrow layout, from the phone's aspect ratio, kept on the window's display.
public enum DesktopPhoneLayout {
    /// The narrowest a window is asked to be (most apps refuse less; they then report their own).
    public static let minWidth: CGFloat = 320
    public static let minHeight: CGFloat = 480
    /// Never taller than this (a phone-sized window, not a whole tall display).
    public static let maxHeight: CGFloat = 1000

    /// The frame (global, top-left points) for a phone-like layout: the phone's aspect
    /// (`requested`, any scale) at the display's usable height (at most `maxHeight`), the
    /// window's top-left kept where it fits, shifted onto `visible` otherwise.
    public static func frame(requested: CGSize, original: CGRect, visible: CGRect) -> CGRect {
        guard requested.width > 0, requested.height > 0, visible.width > 0, visible.height > 0 else { return original }
        let aspect = requested.width / requested.height
        var h = min(visible.height, maxHeight, max(minHeight, requested.height))
        var w = h * aspect
        if w > visible.width { w = visible.width; h = w / aspect }
        w = max(minWidth, w.rounded()); h = max(minHeight, min(visible.height, h.rounded()))
        var x = original.minX, y = original.minY
        if x + w > visible.maxX { x = visible.maxX - w }
        if y + h > visible.maxY { y = visible.maxY - h }
        x = max(visible.minX, x); y = max(visible.minY, y)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// The original frames of windows resized for 手机版式, so they are always put back: on
/// `restore`, when the watch moves on or ends, when the stream closes (the phone left, crashed or
/// lost its link), when the service stops; and, through a journal file, the next time the service
/// starts after the Mac App itself ended without that (docs/DESKTOP.md §5). The journal holds
/// window ids, process ids and frames only.
///
/// Review 2 (B4, B7): the record is written before the window is touched (write-ahead) and removed
/// only after a restore that was verified (the window is back at its original frame) or when the
/// window no longer exists; a failed or interrupted restore keeps it, to be tried again at the next
/// chance (the session's teardown, the service's stop, the service's next start). A second fit
/// never replaces the recorded original. Each record belongs to the session that first fitted the
/// window; another session can neither fit nor restore it while that one holds it, and a record
/// whose session ended without a verified restore is an orphan, put back by the service (or adopted,
/// original kept, by the next session that fits that window). Every change to a recorded window
/// (the claim, the resize, the restore) runs under one lock, so two sessions never interleave.
public final class DesktopFrameBook: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let windowID: UInt32
        public let pid: Int32
        public let x: Double, y: Double, width: Double, height: Double
        /// Review 3 (#2): restores that found the window absent from a complete window list while
        /// its process lives on, one after the other; the record goes at `maxMisses`. Journaled
        /// (optional: journals of earlier builds have none).
        public var misses: Int?
        /// An AX resize can arrive after its readback. Once issued, always
        /// order a write of the original after it, even if CG still sees it.
        public var requiresWrite: Bool?
        public var frame: CGRect { CGRect(x: x, y: y, width: width, height: height) }
        public init(windowID: UInt32, pid: Int32, frame: CGRect) {
            self.windowID = windowID; self.pid = pid; x = frame.minX; y = frame.minY; width = frame.width; height = frame.height
        }
        /// The same record (window, process, original frame), whatever its miss count.
        func same(_ other: Entry) -> Bool { windowID == other.windowID && pid == other.pid && frame == other.frame }
    }

    /// What `claim` found: a new record (`original` = the frame now), the record already kept
    /// (its original, never replaced), or a window another session holds. `unsaved` (review 3 #2):
    /// the new record could not be written to the journal (and is not kept); the window must not
    /// be resized.
    public enum Claim: Equatable { case fresh(CGRect), existing(CGRect), inUse, unsaved }
    /// Restores that find the window absent (process alive) this many times in a row drop the record.
    public static let maxMisses = 3
    public enum Outcome: Equatable {
        /// Back at the original frame (verified); the record is gone.
        case restored(CGRect)
        /// The window (or its process) no longer exists; the record is gone.
        case gone
        /// Not put back (Accessibility refused, the app did not answer, it ended elsewhere); kept.
        case failed
        /// No record for this window.
        case none
        /// Review 3 (#6): the caller may not restore this record (another session's, or not its
        /// watched window); untouched.
        case refused
        /// Review 3 (#2): the window is not in the (complete) window list, but its process is alive:
        /// kept, and counted; dropped after `maxMisses` such checks in a row.
        case missing
    }

    public let journal: String?
    private let lock = NSLock()
    /// Held across a whole claim + resize or restore (AX included), so they never interleave.
    private let op = NSRecursiveLock()
    private var entries: [UInt32: (entry: Entry, owner: ObjectIdentifier?)] = [:]

    public init(journal: String?) { self.journal = journal }

    /// Runs `body` with every other change to recorded windows held off.
    public func serialized<T>(_ body: () throws -> T) rethrows -> T { op.lock(); defer { op.unlock() }; return try body() }

    /// Records (and journals, before anything is changed) the original frame of a window about to
    /// be resized for `owner`. An existing record keeps its original; an orphan is adopted.
    public func claim(windowID: UInt32, pid: Int32, current: CGRect, owner: ObjectIdentifier, requiresWrite: Bool = false) -> Claim {
        lock.lock(); defer { lock.unlock() }
        if let known = entries[windowID], known.entry.pid == pid {
            if known.owner == nil || known.owner == owner {
                if requiresWrite, known.entry.requiresWrite != true {
                    entries[windowID]?.entry.requiresWrite = true
                    guard save() else { entries[windowID] = known; return .unsaved }
                }
                entries[windowID]?.owner = owner
                return .existing(known.entry.frame)
            }
            return .inUse
        }
        // New, or a record of a process that no longer owns this id: the frame now is the original.
        // Only once it is durably in the journal (review 3 #2): otherwise nothing is recorded and
        // the caller does not resize the window.
        let previous = entries[windowID]
        var entry = Entry(windowID: windowID, pid: pid, frame: current)
        if requiresWrite { entry.requiresWrite = true }
        entries[windowID] = (entry, owner)
        guard save() else { entries[windowID] = previous; return .unsaved }
        return .fresh(current)
    }

    public func original(_ windowID: UInt32) -> CGRect? { lock.withLock { entries[windowID]?.entry.frame } }
    /// A hint for the stream. The actual restore revalidates ownership under the operation lock.
    func restorable(_ id: UInt32, pid: Int32, by viewer: ObjectIdentifier) -> Bool {
        lock.withLock {
            guard let record = entries[id], record.entry.pid == pid else { return false }
            return record.owner == viewer || record.owner == nil
        }
    }
    /// nil: no record; .some(nil): an orphan.
    public func owner(of windowID: UInt32) -> ObjectIdentifier?? {
        lock.withLock { entries[windowID].map { $0.owner } }
    }
    /// The records of `owner` (nil: all of them), by window id.
    public func entries(owner: ObjectIdentifier?) -> [Entry] {
        lock.withLock { entries.values.filter { owner == nil || $0.owner == owner }.map(\.entry).sorted { $0.windowID < $1.windowID } }
    }
    /// The session ended: what it could not put back stays recorded, ownerless.
    public func release(owner: ObjectIdentifier) {
        lock.withLock { for (id, e) in entries where e.owner == owner { entries[id]?.owner = nil } }
    }
    public var count: Int { lock.withLock { entries.count } }

    /// Puts the window back at its recorded frame. The record goes only when the window is
    /// verifiably there afterwards, or verifiably no longer exists (`Outcome`).
    ///
    /// Review 3: `allow` is asked with the record's owner inside the serialized section, so no fit
    /// can claim the window between that check and the restore (#6). The window's presence is
    /// asked of the environment, which tells "gone" from "cannot tell" (#2): a lookup that is
    /// unavailable keeps the record (`failed`); a window absent from a complete list while its
    /// process lives is counted (`missing`) and dropped after `maxMisses` such checks in a row; a
    /// process that no longer exists drops it at once.
    public func restore(_ windowID: UInt32, in env: DesktopEnvironment, allow: ((ObjectIdentifier?) -> Bool)? = nil) -> Outcome {
        serialized {
            guard let (entry, owner) = lock.withLock({ entries[windowID].map { ($0.entry, $0.owner) } }) else { return .none }
            if let allow, !allow(owner) { return .refused }
            let info: DesktopWindows.Info
            switch env.windowPresence(windowID, pid: entry.pid) {
            case .unknown: return .failed
            case .absent(let processGone):
                if processGone { forget(windowID, entry); return .gone }
                return missed(windowID, entry) ? .gone : .missing
            case .present(let found): info = found
            }
            if entry.misses != nil { lock.withLock { if entries[windowID]?.entry.same(entry) == true { entries[windowID]?.entry.misses = nil; _ = save() } } }
            if entry.requiresWrite != true, DesktopWindows.near(info.frame, entry.frame) { forget(windowID, entry); return .restored(info.frame) }
            guard let actual = env.setFrame(info, to: entry.frame), DesktopWindows.near(actual, entry.frame) else { return .failed }
            forget(windowID, entry)
            return .restored(actual)
        }
    }

    /// One more check that found the window absent; true when that was the last allowed (the
    /// record is gone).
    private func missed(_ windowID: UInt32, _ entry: Entry) -> Bool {
        lock.withLock {
            guard let known = entries[windowID]?.entry, known.same(entry) else { return true }
            let n = (known.misses ?? 0) + 1
            if n >= Self.maxMisses { entries[windowID] = nil; _ = save(); return true }
            entries[windowID]?.entry.misses = n
            _ = save()
            return false
        }
    }

    /// Records a previous run left in the journal (the App ended while windows were resized), as
    /// orphans next to this run's own; the journal itself stays until each is put back.
    @discardableResult
    public func loadJournal() -> [Entry] {
        guard let journal, let data = FileManager.default.contents(atPath: journal),
              let left = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        lock.withLock { for e in left where entries[e.windowID] == nil { entries[e.windowID] = (e, nil) } }
        return left
    }

    private func forget(_ windowID: UInt32, _ entry: Entry) {
        lock.withLock {
            guard entries[windowID]?.entry.same(entry) == true else { return }
            entries[windowID] = nil
            // A journal that cannot be rewritten keeps a record already put back.
            // The next start retries it.
            _ = save()
        }
    }

    /// Caller holds `lock`. Writes the journal durably (a temporary file written, flushed and
    /// renamed over it, then read back); false when any step failed (review 3 #2). No journal
    /// (tests): true.
    private func save() -> Bool {
        guard let journal else { return true }
        let list = entries.values.map(\.entry).sorted { $0.windowID < $1.windowID }
        if list.isEmpty { return unlink(journal) == 0 || errno == ENOENT }
        guard let data = try? JSONEncoder().encode(list) else { return false }
        let tmp = journal + ".tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let written = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; return false }
                offset += n
            }
            return true
        }
        let flushed = written && fchmod(fd, 0o600) == 0 && fsync(fd) == 0
        close(fd)
        guard flushed, rename(tmp, journal) == 0 else { unlink(tmp); return false }
        let dir = open((journal as NSString).deletingLastPathComponent, O_RDONLY | O_CLOEXEC)
        if dir >= 0 { _ = fsync(dir); close(dir) }
        return FileManager.default.contents(atPath: journal) == data
    }
}
