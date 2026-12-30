import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// 跟随焦点 (docs/DESKTOP.md §5): the watched window's focused text element, as the phone needs it.
public enum DesktopFocus {
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let textSubroles: Set<String> = ["AXSecureTextField", "AXSearchField"]

    /// Whether an element with this role takes typed text (fields, text areas, web inputs).
    public static func isText(role: String?, subrole: String?, editable: Bool? = nil) -> Bool {
        if let role, textRoles.contains(role) { return true }
        if let subrole, textSubroles.contains(subrole) { return true }
        return editable == true
    }

    /// `rect` (global points) inside `window` as normalized [x, y, w, h], clipped to the window,
    /// rounded to 1/10 000; nil when it is empty or outside.
    public static func normalized(_ rect: CGRect, in window: CGRect) -> [Double]? {
        guard window.width > 0, window.height > 0, rect.width > 0 || rect.height > 0 else { return nil }
        let clipped = rect.intersection(window)
        guard !clipped.isNull, clipped.width > 0 || clipped.height > 0 else { return nil }
        func r(_ v: CGFloat) -> Double { (Double(v) * 10_000).rounded() / 10_000 }
        return [r((clipped.minX - window.minX) / window.width), r((clipped.minY - window.minY) / window.height),
                r(clipped.width / window.width), r(clipped.height / window.height)]
    }

    /// Whether two normalized rects differ enough to tell the phone again.
    public static func changed(_ a: [Double]?, _ b: [Double]?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (a?, b?): return zip(a, b).contains { abs($0 - $1) > 0.002 }
        default: return true
        }
    }

    /// Review 2 B10: whether a focused element (its ancestry, nearest first) is inside `windowID`;
    /// the focus of a sibling window of the same app, even one overlapping it, is not.
    public static func inWindow(_ chain: [(id: CGWindowID?, role: String?)], _ windowID: CGWindowID) -> Bool {
        chain.contains { $0.id == windowID }
    }

    /// The focused text element's frame (global, top-left points) when it is one and it is inside
    /// `window` (by window id), else nil (AX).
    public static func focusedText(in window: DesktopWindows.Info) -> CGRect? { focusedTextProbe(in: window).rect }

    /// Build 103 (P0-1): the focused element, what it looked like (content-free) and its frame
    /// when it is text in `window`.
    public static func focusedTextProbe(in window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) {
        guard AXIsProcessTrusted() else { return (nil, nil) }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        prepare(pid: window.pid, bundleID: window.bundleID)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return (nil, nil) }
        let element = value as! AXUIElement
        var probe = DesktopFocusProbe(element, focused: true)
        probe.exposure = exposure(pid: window.pid)
        guard probe.isText, inWindow(DesktopWindows.ancestry(element), window.id) else { return (nil, probe) }
        return (DesktopWindows.frame(of: element), probe)
    }

    /// Astra r12/r14/r15: what typed text goes into, from at most six reads of the app's focused
    /// element (focused element, subrole, role, AXEditable, AXEditableAncestor, then the focused
    /// element once more), each limited to 0.1 s and to what is left until `deadline` (host µs):
    /// "secure" (subrole AXSecureTextField), "unknown" (no focused element, the subrole unreadable,
    /// not text, the deadline reached before an answer, or the focus moved to another element while
    /// it was being read), "plain" (a text role, or editable / inside an editable region, and still
    /// the focused element at the end).
    public static func typedFieldKind(pid: pid_t, deadline: UInt64) -> String {
        guard AXIsProcessTrusted() else { return "unknown" }
        /// The time a read may take now (nil: none left).
        func left() -> Float? {
            let now = desktopHostMicros()
            guard deadline > now &+ 2_000 else { return nil }
            return Float(min(0.1, Double(deadline - now) / 1_000_000))
        }
        let app = AXUIElementCreateApplication(pid)
        guard let t0 = left() else { return "unknown" }
        AXUIElementSetMessagingTimeout(app, t0)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return "unknown" }
        let element = value as! AXUIElement
        func read(_ name: String) -> (AXError, CFTypeRef?)? {
            guard let t = left() else { return nil }
            AXUIElementSetMessagingTimeout(element, t)
            var v: CFTypeRef?
            let e = AXUIElementCopyAttributeValue(element, name as CFString, &v)
            return (e, v)
        }
        guard let (subError, sub) = read(kAXSubroleAttribute),
              subError == .success || subError == .noValue || subError == .attributeUnsupported else { return "unknown" }
        let subrole = subError == .success ? sub as? String : nil
        if subrole == "AXSecureTextField" { return "secure" }
        // "plain" only for the element that still has the focus once its attributes are read.
        func answer(_ kind: String) -> String {
            guard let t = left() else { return "unknown" }
            AXUIElementSetMessagingTimeout(app, t)
            var again: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &again) == .success, let again,
                  CFEqual(again, element), desktopHostMicros() <= deadline else { return "unknown" }
            return kind
        }
        guard let (_, role) = read(kAXRoleAttribute) else { return "unknown" }
        if DesktopFocus.isText(role: role as? String, subrole: subrole) { return answer("plain") }
        guard let (editError, editable) = read("AXEditable") else { return "unknown" }
        if editError == .success, editable as? Bool == true { return answer("plain") }
        guard let (ancError, ancestor) = read("AXEditableAncestor") else { return "unknown" }
        if ancError == .success, ancestor != nil { return answer("plain") }
        return "unknown"
    }

    /// P0-5 (build 99): whether an AX element takes typed text (`DesktopFocusProbe` has the rules).
    static func isTextElement(_ element: AXUIElement) -> Bool { DesktopFocusProbe(element, focused: false).isText }

    /// P0-5: the frame of the text element at a point of the window (the click that just went
    /// there), for apps whose focused element AX does not report; nil when it is not text.
    public static func textElement(at point: CGPoint, in window: DesktopWindows.Info) -> CGRect? { textElementProbe(at: point, in: window).rect }

    public static func textElementProbe(at point: CGPoint, in window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) {
        guard AXIsProcessTrusted() else { return (nil, nil) }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success, let element else { return (nil, nil) }
        var probe = DesktopFocusProbe(element, focused: false)
        probe.exposure = exposure(pid: window.pid)
        guard probe.isText, inWindow(DesktopWindows.ancestry(element), window.id) else { return (nil, probe) }
        return (DesktopWindows.frame(of: element), probe)
    }

    // MARK: web content (build 103, P0-1)

    /// Chromium-family apps (Chrome, Edge, Brave, Electron apps, and ChatGPT for Mac, which embeds a
    /// Chromium framework of its own) build the page's accessibility tree only when an assistive
    /// app asks. Electron answers `AXManualAccessibility`; Chromium proper does not (it returns
    /// "unsupported", measured on Chrome 158) and builds the tree only for `AXEnhancedUserInterface`.
    /// That one also makes AX-driven window moves animate, so it is set only while a phone watches
    /// a window of the app (counted per process across sessions) and only when it was off, and
    /// turned off again when the last watch of the process ends. Never set for other apps.
    public enum Exposure: String, Sendable { case none, manual, enhanced, failed }
    private static let exposedLock = NSLock()
    nonisolated(unsafe) private static var exposed: [pid_t: (watchers: Int, how: Exposure)] = [:]
    nonisolated(unsafe) private static var chromiumCache: [String: Bool] = [:]

    public static func exposure(pid: pid_t) -> Exposure { exposedLock.withLock { exposed[pid]?.how } ?? .none }

    public static func isChromium(pid: pid_t, bundleID: String?) -> Bool {
        guard let path = NSRunningApplication(processIdentifier: pid)?.bundleURL?.path else { return false }
        if let hit = exposedLock.withLock({ chromiumCache[path] }) { return hit }
        let answer = DesktopApps.isChromium(bundleID: bundleID, bundlePath: path)
        exposedLock.withLock { chromiumCache[path] = answer }
        return answer
    }

    /// Codex b103 r1 #5: every exposure change (read, set, read back, record) of every session is
    /// one transition under this lock, AX calls included (each bounded by a 0.3 s timeout). Taken on
    /// the focus queues and around AX resizes, never on a session's own queue otherwise.
    private static let transition = NSLock()
    private static let cleanupQueue = DispatchQueue(label: "kitestring.desktop.exposure", qos: .utility)
    /// Processes this host turned on and whose off has not been read back yet (under `transition`).
    nonisolated(unsafe) private static var pendingOff: Set<pid_t> = []
    /// Round 3 (R3-B): the same for `AXManualAccessibility` (Electron), kept apart: a watch that
    /// takes such a process over sets the manual flag again, never the enhanced one.
    nonisolated(unsafe) private static var pendingManualOff: Set<pid_t> = []

    /// The app's `AXManualAccessibility`: nil when it did not answer (not every Electron reads it back).
    private static func readManual(_ app: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, "AXManualAccessibility" as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    /// The app's `AXEnhancedUserInterface`: nil when it did not answer.
    private static func readEnhanced(_ app: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &value) == .success else { return nil }
        // Codex b103 r2 #4: only a Boolean answer counts (anything else: unknown).
        return value as? Bool
    }

    /// Makes the page's elements of a Chromium-family app visible to AX (idempotent; no watcher
    /// counted). The focus checks call it; `watchBegan` / `watchEnded` count the watchers.
    static func prepare(pid: pid_t, bundleID: String?) { transition.withLock { prepareLocked(pid: pid, bundleID: bundleID) } }

    private static func prepareLocked(pid: pid_t, bundleID: String?) {
        guard exposedLock.withLock({ exposed[pid] == nil }) else { return }
        guard isChromium(pid: pid, bundleID: bundleID) else { exposedLock.withLock { exposed[pid] = (0, .none) }; return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var how: Exposure = .failed
        if pendingOff.remove(pid) != nil {
            // Still ours (its off did not take yet): on, and cleaned up by this watch's end.
            _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            how = .enhanced
        } else if pendingManualOff.remove(pid) != nil {
            // R3-B: the same for the manual flag (still ours): on again, cleaned up by this watch's end.
            _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            how = .manual
        } else if readManual(app) == true {
            // R3-B: already on (someone else's: an assistive app, another tool): left as it is, and
            // never turned off by this host.
            how = .none
        } else if setManual(app, pid: pid) { how = .manual }
        else {
            switch readEnhanced(app) {
            case true?: how = .none     // someone else's (VoiceOver, a window manager): left as it is
            case nil: how = .failed     // not known to be off: never set
            case false?:
                // Chromium answers "not implemented" and builds the tree all the same: read it back.
                // Only a read-back that says off means the write did not take; an unanswered one keeps
                // the cleanup (it may have taken). Build 104 (Codex review of b103 #1): recorded
                // before the write, so a host killed right after it still leaves the record behind
                // for the next start's restore. Codex b104 r1 #6: no record written (no journal,
                // no launch identity, a failed write): never set.
                guard remember(pid) else { how = .failed; break }
                _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                how = readEnhanced(app) == false ? .failed : .enhanced
                if how == .failed { forget(pid) }
            }
        }
        exposedLock.withLock { exposed[pid] = (exposed[pid]?.watchers ?? 0, how) }
    }

    /// R3-B: `AXManualAccessibility` on, recorded first (as the enhanced path) when the journal can
    /// be written, so a host killed while it is on leaves the record for the next start's restore.
    /// The flag costs the app only its accessibility tree, so a missing journal does not stop it
    /// (as before round 3). Caller holds `transition`. True when the app took it, or may have
    /// (Astra r3-2 R2: a write that timed out keeps its record and its cleanup, as the enhanced path
    /// keeps an unanswered one).
    private static func setManual(_ app: AXUIElement, pid: pid_t) -> Bool {
        let recorded = remember(pid, manual: true)
        let result = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard result == .success || result == .cannotComplete else {
            if recorded { forget(pid) }
            return false
        }
        return true
    }

    /// A write of `false` that may not have reached the app: it keeps its record and is tried again.
    private static func offInconclusive(_ result: AXError) -> Bool {
        result == .cannotComplete || result == .apiDisabled || result == .failure
    }

    // MARK: build 104 (P0-B): the on-state survives a crash or a kill of this process

    /// `<state>/desktop/enhanced.json` (DesktopHosting sets it): every process this host turned
    /// `AXEnhancedUserInterface` on for and has not read back off yet, with its launch time and
    /// bundle id (no window, title or content). A host that crashed or was killed leaves it
    /// behind; the next start turns those off (`restoreStale`), so Chrome or ChatGPT never stays in
    /// the slower mode after the App is gone.
    nonisolated(unsafe) public static var recordPath: String?
    /// `manual` (round 3, optional: older journals have none): the flag set was `AXManualAccessibility`.
    struct Record: Codable, Equatable {
        let pid: Int32; let launched: Double?; let bundle: String?; var manual: Bool? = nil
    }

    /// When the process started (the kernel's record, s since 1970, µs precision): the identity of
    /// one launch. `NSRunningApplication.launchDate` is nil for an app not started through
    /// LaunchServices (build 104: such a Chrome was never restored), so it is not used.
    public static func processStart(_ pid: pid_t) -> Double? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1e6
    }

    private static func readRecords(_ path: String) -> [Record] {
        guard let data = FileManager.default.contents(atPath: path) else { return [] }
        return (try? JSONDecoder().decode([Record].self, from: data)) ?? []
    }
    /// Atomic (a temp file renamed over it); false when it was not written.
    @discardableResult
    private static func writeRecords(_ records: [Record], _ path: String) -> Bool {
        if records.isEmpty { return unlink(path) == 0 || errno == ENOENT }
        guard let data = try? JSONEncoder().encode(records) else { return false }
        let tmp = path + ".tmp"
        guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(tmp, path) == 0 else { unlink(tmp); return false }
        return true
    }
    /// Caller holds `transition`. True only when the record (with the launch's identity) is on disk.
    private static func remember(_ pid: pid_t, manual: Bool = false) -> Bool {
        guard let path = recordPath, let launched = processStart(pid) else { return false }
        let app = NSRunningApplication(processIdentifier: pid)
        var records = readRecords(path).filter { $0.pid != pid }
        records.append(Record(pid: pid, launched: launched, bundle: app?.bundleIdentifier, manual: manual ? true : nil))
        return writeRecords(records, path)
    }

    /// Codex b104 r1 #8: one host owns the journal of a state directory (an exclusive lock held for
    /// this process's life); another instance against the same directory leaves it alone: no
    /// restore of the owner's records, and no enhancement of its own (it has no journal).
    nonisolated(unsafe) private static var ownedJournal: (path: String, fd: Int32)?
    public static func claimJournal(directory: String) -> Bool {
        transition.withLock {
            let path = directory + "/enhanced.json"
            if let owned = ownedJournal { return owned.path == path }
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(directory + "/enhanced.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return false }
            ownedJournal = (path, fd)
            recordPath = path
            return true
        }
    }
    /// Caller holds `transition`.
    private static func forget(_ pid: pid_t) {
        guard let path = recordPath else { return }
        let records = readRecords(path)
        guard records.contains(where: { $0.pid == pid }) else { return }
        writeRecords(records.filter { $0.pid != pid }, path)
    }

    /// At start: every process a previous run left on (the same launch still running) is turned
    /// off and read back. Codex b104 r1 #7: a record goes only once its off is read back or its
    /// launch is gone; one unanswered or still on stays and is tried again (as a watch's end, 1,
    /// 2, 4, then every 8 s while that launch lives). Returns how many read back off, for the log.
    @discardableResult
    public static func restoreStale() -> Int {
        guard let path = recordPath else { return 0 }
        return transition.withLock {
            // Codex b104 r2 #1: the journal stays whole on disk; each entry leaves on its own (a verified
            // off: turnOffLocked's forget), and the gone launches at the end.
            var restored = 0
            var gone: [Record] = []
            for r in readRecords(path) {
                guard let launched = r.launched, let started = processStart(r.pid), abs(started - launched) < 0.001,
                      r.bundle == nil || NSRunningApplication(processIdentifier: r.pid)?.bundleIdentifier == r.bundle else { gone.append(r); continue }
                if exposedLock.withLock({ exposed[r.pid] != nil }) { continue }
                if r.manual == true {
                    if turnOffManualLocked(pid: r.pid, attempt: 0, launched: started) { restored += 1 }
                } else if turnOffLocked(pid: r.pid, attempt: 0, launched: started) { restored += 1 }
            }
            if !gone.isEmpty { writeRecords(readRecords(path).filter { !gone.contains($0) }, path) }
            return restored
        }
    }

    /// The host stops (the App quits, the setting goes off): everything it turned on goes off
    /// now, whatever the watch count (a session that has not ended yet included).
    public static func restoreAll() {
        transition.withLock {
            let ours: [(pid_t, Exposure)] = exposedLock.withLock {
                let mine = exposed.filter { $0.value.how == .enhanced || $0.value.how == .manual }.map { ($0.key, $0.value.how) }
                for (pid, _) in mine { exposed[pid] = nil }
                return mine
            }
            for (pid, how) in ours {
                if how == .manual { turnOffManualLocked(pid: pid, attempt: 0, launched: processStart(pid)) }
                else { turnOffLocked(pid: pid, attempt: 0, launched: processStart(pid)) }
            }
        }
    }

    /// Runs `body` with `AXEnhancedUserInterface` off when this host turned it on for `pid`.
    static func withoutEnhanced<T>(pid: pid_t, _ body: () -> T) -> T {
        guard exposure(pid: pid) == .enhanced else { return body() }   // cheap; decided again under the lock
        return transition.withLock {
            guard exposure(pid: pid) == .enhanced else { return body() }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
            defer { _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
            return body()
        }
    }

    /// A phone began watching a window of `pid` (the tree is built before the first click).
    public static func watchBegan(pid: pid_t, bundleID: String?) {
        transition.withLock {
            prepareLocked(pid: pid, bundleID: bundleID)
            exposedLock.withLock { if let e = exposed[pid] { exposed[pid] = (e.watchers + 1, e.how) } }
        }
    }

    /// The watch of a window of `pid` ended: the last one turns `AXEnhancedUserInterface` off
    /// again when this host turned it on, and forgets the process (a later watch asks again). The
    /// off is read back; one that did not take is tried again (1, 2, 4, 8 s) while the process
    /// lives and no new watch took it over.
    public static func watchEnded(pid: pid_t) {
        transition.withLock {
            let undo: Exposure? = exposedLock.withLock {
                guard let e = exposed[pid] else { return nil }
                let left = max(0, e.watchers - 1)
                if left > 0 { exposed[pid] = (left, e.how); return nil }
                exposed[pid] = nil
                return e.how
            }
            // R3-B: the manual flag goes off as the enhanced one does (it stayed on until the app quit).
            if undo == .enhanced { turnOffLocked(pid: pid, attempt: 0, launched: processStart(pid)) }
            if undo == .manual { turnOffManualLocked(pid: pid, attempt: 0, launched: processStart(pid)) }
        }
    }

    /// Codex b103 r2 #4: kept until the off is read back, the process (the same launch) is gone,
    /// or a new watch took it over; tried again after 1, 2, 4, then every 8 s.
    /// True when the off was read back.
    @discardableResult
    private static func turnOffLocked(pid: pid_t, attempt: Int, launched: Double?) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        guard readEnhanced(app) != false else { pendingOff.remove(pid); forget(pid); return true }
        pendingOff.insert(pid)
        cleanupQueue.asyncAfter(deadline: .now() + .seconds(1 << min(attempt, 3))) {
            transition.withLock {
                // A new watch took it over (`prepare` moved it out of `pendingOff`), or the app is gone.
                guard pendingOff.contains(pid) else { return }
                guard let launched, processStart(pid) == launched else {
                    pendingOff.remove(pid); forget(pid); return
                }
                turnOffLocked(pid: pid, attempt: attempt + 1, launched: launched)
            }
        }
        return false
    }

    /// R3-B: as `turnOffLocked`, for `AXManualAccessibility`. Off, then read back: an app that took
    /// the write and does not answer the read counts as off (nothing more can be known); one that
    /// could not take the write (`cannotComplete`) or still says on is
    /// tried again after 1, 2, 4, then every 8 s while the same launch lives and no watch took it.
    @discardableResult
    private static func turnOffManualLocked(pid: pid_t, attempt: Int, launched: Double?) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        let set = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanFalse)
        // Astra r3-1/r3-2 R2: a write that may not have reached the app (busy, the timeout, no
        // accessibility grant right now) keeps its record and is tried again, even when its read
        // answers nothing.
        guard offInconclusive(set) || readManual(app) == true else { pendingManualOff.remove(pid); forget(pid); return true }
        pendingManualOff.insert(pid)
        cleanupQueue.asyncAfter(deadline: .now() + .seconds(1 << min(attempt, 3))) {
            transition.withLock {
                guard pendingManualOff.contains(pid) else { return }
                guard let launched, processStart(pid) == launched else {
                    pendingManualOff.remove(pid); forget(pid); return
                }
                turnOffManualLocked(pid: pid, attempt: attempt + 1, launched: launched)
            }
        }
        return false
    }

    /// Processes this host has an exposure flag on for, by kind (checks).
    public static var exposedCounts: (enhanced: Int, manual: Int) {
        exposedLock.withLock { (exposed.values.filter { $0.how == .enhanced }.count, exposed.values.filter { $0.how == .manual }.count) }
    }
}

/// Build 103 (P0-1): what one focus check saw, for the decision and its log line. Content-free:
/// AX role and subrole names (sanitized) and flags; never a value, title or text.
public struct DesktopFocusProbe: Equatable, Sendable {
    public var role: String?
    public var subrole: String?
    /// `AXEditable` (nil: not answered).
    public var editable: Bool?
    public var editableAncestor = false
    public var valueSettable = false
    public var selectionSettable = false
    /// A web element (it has DOM attributes): Chromium and WebKit give nearly every web element a
    /// settable value, a settable selection and a caret line, so those say nothing there.
    public var web = false
    /// The focused element answers `AXInsertionPointLineNumber` (a caret is in it).
    public var caret = false
    public var focused = false
    public var exposure: DesktopFocus.Exposure = .none
    /// Astra r5 #6: the subrole could not be read (an AX error other than "no such value"): whether
    /// this is a password field is not known.
    public var subroleUnknown = false
    /// Build 107: a password field, or text whose subrole could not be read (never told as an
    /// ordinary field: the phone shows typed text only for a field known not to be a password one).
    public var maybeSecure: Bool { subrole == "AXSecureTextField" || (subroleUnknown && rule != nil) }

    public init(role: String?, subrole: String?, editable: Bool? = nil, editableAncestor: Bool = false, valueSettable: Bool = false,
                selectionSettable: Bool = false, web: Bool = false, caret: Bool = false, focused: Bool = false) {
        self.role = role; self.subrole = subrole; self.editable = editable; self.editableAncestor = editableAncestor
        self.valueSettable = valueSettable; self.selectionSettable = selectionSettable; self.web = web; self.caret = caret; self.focused = focused
    }

    init(_ element: AXUIElement, focused: Bool) {
        AXUIElementSetMessagingTimeout(element, 0.2)
        func copy(_ attribute: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &v) == .success ? v : nil
        }
        func settable(_ attribute: String) -> Bool {
            var ok = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, attribute as CFString, &ok) == .success && ok.boolValue
        }
        var names: CFArray?
        AXUIElementCopyAttributeNames(element, &names)
        let list = (names as? [String]) ?? []
        var sub: CFTypeRef?
        let subError = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &sub)
        self.init(role: copy(kAXRoleAttribute) as? String, subrole: subError == .success ? sub as? String : nil, editable: copy("AXEditable") as? Bool,
                  editableAncestor: copy("AXEditableAncestor") != nil, valueSettable: settable(kAXValueAttribute),
                  selectionSettable: settable(kAXSelectedTextRangeAttribute),
                  web: list.contains("AXDOMIdentifier") || list.contains("AXDOMClassList"),
                  caret: focused && copy("AXInsertionPointLineNumber") is NSNumber, focused: focused)
        subroleUnknown = !(subError == .success || subError == .noValue || subError == .attributeUnsupported)
    }

    /// Which rule calls it text (nil: not text): a text role or subrole; `AXEditable`; inside an
    /// editable region (contenteditable); outside web content only: value and selection both
    /// settable (a custom text view), or the focused element has a caret.
    public var rule: String? {
        if DesktopFocus.isText(role: role, subrole: subrole) { return "role" }
        if editable == true { return "editable" }
        if editableAncestor { return "ancestor" }
        if !web, valueSettable, selectionSettable { return "settable" }
        if !web, focused, caret { return "caret" }
        return nil
    }
    public var isText: Bool { rule != nil }

    /// `role=AXTextArea sub=- ed=- anc=0 val=1 sel=1 web=1 caret=0 rule=role exposed=enhanced`.
    public var line: String {
        func name(_ s: String?) -> String {
            guard let s else { return "-" }
            let c = String(s.prefix(32).filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
            return c.isEmpty ? "?" : c
        }
        func flag(_ b: Bool) -> String { b ? "1" : "0" }
        return "role=\(name(role)) sub=\(name(subrole)) ed=\(editable.map(flag) ?? "-") anc=\(flag(editableAncestor)) val=\(flag(valueSettable)) "
            + "sel=\(flag(selectionSettable)) web=\(flag(web)) caret=\(flag(caret)) rule=\(rule ?? "none") exposed=\(exposure.rawValue)"
    }
}

/// A window that asks for the user (docs/DESKTOP.md §5 系统弹窗自动浮出): a system agent's dialog,
/// or a sheet / dialog of the watched app.
public struct DesktopDialog: Equatable, Sendable {
    public enum Kind: String, Sendable { case system, sheet }
    public let id: CGWindowID
    public let pid: pid_t
    public let app: String
    public let bundleID: String?
    public let kind: Kind
    public let frame: CGRect
    public init(id: CGWindowID, pid: pid_t, app: String, bundleID: String?, kind: Kind, frame: CGRect) {
        self.id = id; self.pid = pid; self.app = app; self.bundleID = bundleID; self.kind = kind; self.frame = frame
    }
}

public enum DesktopDialogs {
    /// Processes whose windows are system prompts: authorization and password (SecurityAgent),
    /// alerts (UserNotificationCenter), "downloaded from the internet" and similar
    /// (CoreServicesUIAgent), the privacy prompts (universalAccessAuthWarn, TCC's).
    public static let systemBundles: Set<String> = [
        "com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.CoreServicesUIAgent",
        "com.apple.coreservices.uiagent", "com.apple.accessibility.universalAccessAuthWarn", "com.apple.UniversalAccessAuthWarn",
        "com.apple.tccd", "com.apple.TCC.TCCPrompt",
    ]
    public static let systemNames: Set<String> = ["SecurityAgent", "UserNotificationCenter", "CoreServicesUIAgent", "universalAccessAuthWarn"]
    /// AX subroles of a watched app's windows that are dialogs (a sheet has role AXSheet).
    public static let dialogSubroles: Set<String> = ["AXDialog", "AXSystemDialog", "AXFloatingWindow"]

    /// Whether a window of this owner is a system prompt (any layer; tiny windows are not).
    public static func isSystem(bundleID: String?, ownerName: String?, frame: CGRect) -> Bool {
        guard frame.width >= 100, frame.height >= 50 else { return false }
        if let bundleID, systemBundles.contains(bundleID) { return true }
        if let ownerName, systemNames.contains(ownerName) { return true }
        return false
    }

    /// Whether a window of the watched app with this AX role / subrole is a sheet or a dialog.
    public static func isSheet(role: String?, subrole: String?) -> Bool {
        role == "AXSheet" || (subrole.map { dialogSubroles.contains($0) } ?? false)
    }

    /// What appeared and what went since the last list.
    public static func diff(known: [CGWindowID: DesktopDialog], now: [DesktopDialog]) -> (appeared: [DesktopDialog], gone: [CGWindowID]) {
        let ids = Set(now.map(\.id))
        return (now.filter { known[$0.id] == nil }, known.keys.filter { !ids.contains($0) }.sorted())
    }

    /// On-screen system prompts, and the watched app's sheets and dialogs (other than the watched
    /// window itself).
    public static func list(watching: DesktopWindows.Info?) -> [DesktopDialog] {
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var out: [DesktopDialog] = []
        var apps: [pid_t: NSRunningApplication?] = [:]
        var sheets: Set<CGWindowID>?
        for w in all {
            guard let number = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }
            if apps[pid] == nil { apps[pid] = NSRunningApplication(processIdentifier: pid) }
            let app = apps[pid] ?? nil
            let owner = w[kCGWindowOwnerName as String] as? String
            if isSystem(bundleID: app?.bundleIdentifier, ownerName: owner, frame: bounds) {
                out.append(DesktopDialog(id: number, pid: pid, app: app?.localizedName ?? owner ?? "", bundleID: app?.bundleIdentifier, kind: .system, frame: bounds))
                continue
            }
            guard let watching, pid == watching.pid, number != watching.id, bounds.width >= 100, bounds.height >= 50 else { continue }
            if sheets == nil { sheets = sheetIDs(pid) }
            if sheets!.contains(number) {
                out.append(DesktopDialog(id: number, pid: pid, app: app?.localizedName ?? owner ?? "", bundleID: app?.bundleIdentifier, kind: .sheet, frame: bounds))
            }
        }
        return out
    }

    /// Window ids of an app's sheets and dialog windows (AX; by id, never by frame).
    static func sheetIDs(_ pid: pid_t) -> Set<CGWindowID> {
        guard AXIsProcessTrusted() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return [] }
        var out = Set<CGWindowID>()
        func string(_ e: AXUIElement, _ a: String) -> String? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v as? String : nil }
        for window in windows {
            if isSheet(role: string(window, kAXRoleAttribute), subrole: string(window, kAXSubroleAttribute)), let id = DesktopWindows.windowID(of: window) { out.insert(id) }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &children) == .success, let kids = children as? [AXUIElement] {
                for kid in kids where string(kid, kAXRoleAttribute) == "AXSheet" { if let id = DesktopWindows.windowID(of: kid) { out.insert(id) } }
            }
        }
        return out
    }
}

/// The Mac's pasteboard, or a private named one in tests (never the user's clipboard there).
public protocol DesktopPasteboard: AnyObject {
    var changeCount: Int { get }
    func setString(_ string: String)
    func string() -> String?
    /// Review 3 (#3), review 4 (#5): the board's items as they are, held in memory only, to be put
    /// back when a `paste` is abandoned after the board was written (the recipient changed before
    /// ⌘V). All or nothing: nil when any representation cannot be read, there are more than
    /// `maxTypes` representations or `maxBytes` bytes in all, or `deadline` (host µs) passes.
    /// Called off the session queue (a slow provider never holds it up).
    func saveItems(maxBytes: Int, maxTypes: Int, deadline: UInt64) -> [[String: Data]]?
    func restoreItems(_ items: [[String: Data]])
    /// Build 107 (Astra r1 #8, r2 #5): `setString` / `restoreItems` that clear the board only while
    /// its change count is `expected` (nil: whatever it is), and say what happened: `cleared` is the
    /// change count of this clearing (provably this process's), nil when the board was not
    /// cleared; `ok` when the content was taken and nobody cleared the board since.
    /// Astra r9 #3: `check()` right before the clear, after the writer's own last count read;
    /// false: nothing cleared (`cleared` nil).
    func writeString(_ string: String, ifCount expected: Int?, check: () -> Bool) -> DesktopBoardWrite
    func restore(_ items: [[String: Data]], ifCount expected: Int?) -> DesktopBoardWrite
}

public struct DesktopBoardWrite: Equatable, Sendable {
    public var ok: Bool
    public var cleared: Int?
    public init(ok: Bool, cleared: Int?) { self.ok = ok; self.cleared = cleared }
}

public extension DesktopPasteboard {
    func saveItems(maxBytes: Int, maxTypes: Int, deadline: UInt64) -> [[String: Data]]? { nil }
    func restoreItems(_ items: [[String: Data]]) {}
    func writeString(_ text: String, ifCount expected: Int?) -> DesktopBoardWrite { writeString(text, ifCount: expected, check: { true }) }
    func writeString(_ text: String, ifCount expected: Int?, check: () -> Bool) -> DesktopBoardWrite {
        if let expected, changeCount != expected { return DesktopBoardWrite(ok: false, cleared: nil) }
        guard check() else { return DesktopBoardWrite(ok: false, cleared: nil) }
        setString(text)
        return DesktopBoardWrite(ok: string() == text, cleared: changeCount)
    }
    func restore(_ items: [[String: Data]], ifCount expected: Int?) -> DesktopBoardWrite {
        if let expected, changeCount != expected { return DesktopBoardWrite(ok: false, cleared: nil) }
        restoreItems(items)
        return DesktopBoardWrite(ok: true, cleared: changeCount)
    }
}

public final class SystemPasteboard: DesktopPasteboard {
    let board: NSPasteboard
    public init(_ board: NSPasteboard = .general) { self.board = board }
    public var changeCount: Int { board.changeCount }
    public func setString(_ string: String) { board.clearContents(); board.setString(string, forType: .string) }
    public func string() -> String? { board.string(forType: .string) }
    public func saveItems(maxBytes: Int, maxTypes: Int, deadline: UInt64) -> [[String: Data]]? {
        let before = board.changeCount
        // Build 107 (Astra r1 #8): nil is a failed read (an empty board is an empty list), never
        // an empty snapshot that would clear the owner's clipboard when put back.
        guard let items = board.pasteboardItems else { return nil }
        // Counted before anything is read: too many representations is known without loading any.
        guard items.reduce(0, { $0 + $1.types.count }) <= maxTypes else { return nil }
        var total = 0
        var out: [[String: Data]] = []
        for item in items {
            var types: [String: Data] = [:]
            for type in item.types {
                guard desktopHostMicros() < deadline, let data = item.data(forType: type) else { return nil }
                total += data.count
                guard total <= maxBytes else { return nil }
                types[type.rawValue] = data
            }
            out.append(types)
        }
        // Changed while it was read: not one consistent snapshot.
        guard board.changeCount == before else { return nil }
        return out
    }
    public func restoreItems(_ items: [[String: Data]]) { _ = restore(items, ifCount: nil) }
    /// The change count only moves when the board is cleared (`clearContents` returns the new
    /// one), so the count it returns is this write's own.
    public func writeString(_ string: String, ifCount expected: Int?, check: () -> Bool) -> DesktopBoardWrite {
        if let expected, board.changeCount != expected { return DesktopBoardWrite(ok: false, cleared: nil) }
        guard check() else { return DesktopBoardWrite(ok: false, cleared: nil) }
        let c = board.clearContents()
        let ok = board.setString(string, forType: .string)
        return DesktopBoardWrite(ok: ok && board.changeCount == c, cleared: c)
    }
    /// The items built whole before the board is cleared (one that cannot be built: the board is
    /// never cleared); then written.
    public func restore(_ items: [[String: Data]], ifCount expected: Int?) -> DesktopBoardWrite {
        var restored: [NSPasteboardItem] = []
        for types in items {
            let item = NSPasteboardItem()
            for (type, data) in types { guard item.setData(data, forType: NSPasteboard.PasteboardType(type)) else { return DesktopBoardWrite(ok: false, cleared: nil) } }
            restored.append(item)
        }
        if let expected, board.changeCount != expected { return DesktopBoardWrite(ok: false, cleared: nil) }
        let c = board.clearContents()
        let ok = restored.isEmpty || board.writeObjects(restored)
        return DesktopBoardWrite(ok: ok && board.changeCount == c, cleared: c)
    }
}
