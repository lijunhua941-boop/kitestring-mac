import Darwin
import Foundation

/// The phone decides the window size of the session it is on (2026-10-02).
///
/// `window-size smallest` keeps a Mac window from taking the size back on a mere focus change,
/// but any client smaller than the phone then pins the window: a `vibeterm show` window left open
/// at 48 columns gave the phone a border column in portrait and dots over the right half in
/// landscape. A phone client left behind by a dead connection (no keepalive on the Mac's sshd)
/// pins it the same way, at the old orientation.
///
/// So each session with a phone client has one size owner: the phone client attached most
/// recently over its device's newest connection. Every other client of that session — Mac
/// windows, phone clients of older connections — carries tmux's `ignore-size` flag. Sessions
/// without a phone client carry no flags and are sized by their Mac windows as before.
/// tmux applies `ignore-size` server-wide (a flagged client is ignored while any unflagged client
/// exists anywhere, resize.c), so a fixed flag on Mac windows would freeze a Mac-only session
/// whenever the phone is on another one: the flags are recomputed per session on every attach,
/// detach and session switch (tmux hooks), and tmux is then asked to recompute sizes, which a
/// flag change alone does not do. Without the hooks (a path tmux cannot quote) none of this runs:
/// plain `smallest`, as before.
struct WindowSizing {
    let paths: Paths; let tmux: Tmux

    struct PhoneClient: Codable {
        var pid: Int32; var start: UInt64; var micro: UInt64
        var session: String; var at: Double
        /// SSH_CONNECTION's "address port", and when that connection was opened (its sshd
        /// process; the attach time without one).
        var connection: String?; var opened: Double
    }
    struct Client { let pid: Int32; let tty: String; let session: String; let ignoring: Bool }

    private var directory: String { paths.state + "/size" }
    private static let hookEvents = ["client-attached", "client-detached", "client-session-changed"]
    /// A registered phone process not attached yet is about to (attach-id execs tmux right after).
    private static let pendingSeconds = 3.0

    /// attach-id, just before this process becomes the phone's tmux client: record it, then flag
    /// the session's other clients now, so the attach itself sizes the window by the phone (no
    /// first frame at a Mac window's size).
    func phoneAttaching(session: String) {
        guard enabled, register(session: session) else { return }
        withLock(wait: 0.5) { sync(recalc: false) }
    }

    /// What attach-id's pre-attach work came to (0.16.1, E-14).
    enum PhoneAttach {
        /// Listed under the lock: the session's live pane (nil: gone) and whether `copy-mode -q`
        /// already ran for its panes, in the same command list as the size flags.
        case listed(pane: Pane?, leftHistory: Bool)
        /// Registered, but the lock was busy: the caller lists and leaves history itself, no sync
        /// (what a busy lock meant before too: the sync holding the lock sees the record).
        case busy
        /// Sizing is off here: the caller takes the separate steps, as before.
        case off
    }
    /// attach-id (E-14): the phone's whole pre-attach work in two tmux clients instead of four —
    /// one listing of panes, hooks and clients, then `copy-mode -q` for the session's panes in
    /// front of the size flags in the one command list `sync` runs. The record is written first
    /// and without the lock, as `phoneAttaching(session:)` does: a sync already holding the lock
    /// then flags the session's clients (and schedules the delayed check) for this phone even
    /// when its own sync cannot run. `livePane` checks the session against the listing (as
    /// attach did with its own `list-panes`); a session that is gone takes its record back.
    /// Throws as `Tmux.panes` does when tmux fails.
    /// How long attach-id waits for the lock before taking the separate steps (build 60, after
    /// the stress harness's helper timing): the lock is held by a sync a hook just started (the
    /// previous detach, typically 10–20 ms of two tmux clients). Waiting through it, as the 0.5 s
    /// of the hooks' own syncs did, made attach-id's p95 10–15 ms worse than 0.16.0's in a
    /// back-to-back attach/detach loop although its fast path is 3–5 ms quicker; that sync flags
    /// this phone's clients from the record written above, so there is nothing to wait for, and
    /// the separate steps cost about the two clients saved.
    private static let attachLockWait: TimeInterval = 0.005
    func phoneAttaching(_ session: String, livePane: ([String: Pane]) -> Pane?) throws -> PhoneAttach {
        guard enabled, let me = Reaper.identity(getpid()), register(session: session) else { return .off }
        let listed = try withLock(wait: Self.attachLockWait) { () throws -> PhoneAttach in
            let (panes, clients) = try listPanesAndClients()
            guard let pane = livePane(panes) else {
                unlink(directory + "/phones/\(me.pid).json")
                return .listed(pane: nil, leftHistory: false)
            }
            guard let clients else { return .listed(pane: pane, leftHistory: false) }
            let synced = syncQueue(recalc: false, prefix: Tmux.leaveHistoryCommands(pane), listed: clients)
            return .listed(pane: pane, leftHistory: synced.prefixRan)
        }
        return listed ?? .busy
    }

    /// The phone's record, and its connection's: it alone makes this client a phone to every
    /// later sync, even if this one cannot run.
    @discardableResult
    func register(session: String) -> Bool {
        guard enabled, let me = Reaper.identity(getpid()) else { return false }
        let connection = Self.connection(ProcessInfo.processInfo.environment["SSH_CONNECTION"])
        let at = Date().timeIntervalSince1970
        let record = PhoneClient(pid: me.pid, start: me.start, micro: me.micro, session: session,
                                 at: at, connection: connection, opened: Self.connectionOpened()
                                    ?? ProcessInfo.processInfo.environment["VIBETERM_TEST_CONNECTION_OPENED"].flatMap(Double.init) ?? at)
        guard (try? makeDir(directory + "/phones")) != nil, let data = try? encoder().encode(record) else { return false }
        write(data, to: directory + "/phones/\(me.pid).json")
        // Connections are ordered by when they were opened, not by when their attach ran. One
        // file per connection: creating it needs no lock and never moves the newest back.
        if let connection, let device = Self.device(connection),
           (try? makeDir(directory + "/connections/" + device)) != nil {
            write(Data(), to: directory + "/connections/\(device)/\(record.opened)")
        }
        return true
    }

    /// A Mac window about to attach: it ignores size while a phone owns the session's size.
    func macAttaching(session: String, installHooks: Bool) -> Bool {
        guard enabled else { return false }
        return withLock(wait: 0.5) {
            guard enabled, let clients = listClients(installHooks: installHooks) else { return false }
            return plan(clients).owners[session] != nil
        } ?? false
    }

    /// tmux hook: a client attached, detached or switched session.
    @discardableResult
    func hookSync(reportUnregistered: Bool = false) -> Bool {
        guard enabled else { return !reportUnregistered }
        return withLock(wait: 2) {
            guard sync(recalc: true) else { return false }
            if reportUnregistered {
                guard let clients = listClients(installHooks: false) else { return false }
                let phones = phoneClients()
                if clients.contains(where: { phones[$0.pid] == nil }) {
                    // The installer asks for a code (0.13.0): the App words it from its own catalog.
                    let codes = ProcessInfo.processInfo.environment[InstallNotice.formatVariable] == "code"
                    stderr(codes ? InstallNotice.sizeClientsUnregisteredCode : HostText.notice(.sizeClientsUnregistered, .current))
                }
            }
            return true
        } ?? false
    }

    /// Hooks can be installed, and uninstall has not turned sizing off.
    private var enabled: Bool { Self.hookCommand() != nil && access(directory + "/disabled", F_OK) != 0 }

    /// Uninstall (sessions kept): no hooks left calling a removed helper, no flags left behind,
    /// and no sync still in flight putting them back (install removes the marker).
    func reset() -> Bool {
        guard (try? makeDir(directory)) != nil,
              write(Data(), to: directory + "/disabled") else { return false }
        return withLock(wait: 3) { resetNow() } ?? false
    }
    private func resetNow() -> Bool {
        var info = stat()
        if lstat(paths.socket, &info) != 0, errno == ENOENT { return true }
        guard let removed = try? tmux.run(["-N"] + Array(Self.hookEvents.flatMap {
            ["set-hook", "-gu", $0 + "[80]", ";"]
        }.dropLast()), timeout: 2) else { return false }
        if Tmux.serverAbsent(removed) { return true }
        guard removed.code == 0 else { return false }
        var changed = false
        // A tty/session may vanish mid-batch. Relist instead of leaving later clients flagged;
        // a partially successful batch still needs one size recalculation on its next attempt.
        for _ in 0..<3 {
            guard let clients = listClients(installHooks: false) else { return false }
            let flagged = clients.filter(\.ignoring)
            changed = changed || !flagged.isEmpty
            guard changed, let any = clients.first else { return true }
            let args = flagged.flatMap { ["refresh-client", "-t", $0.tty, "-f", "!ignore-size", ";"] }
                + ["select-window", "-t", "=" + any.session + ":"]
            guard let result = try? tmux.run(args, timeout: 2) else { return false }
            if result.code == 0 || Tmux.serverAbsent(result) { return true }
        }
        return false
    }

    // MARK: -

    private struct Plan {
        /// Session name → pid of the phone client that sizes it (attached or about to attach).
        var owners: [String: Int32] = [:]
        var pendingSessions: Set<String> = []
        var stale: Set<Int32> = []
    }

    private func plan(_ clients: [Client]) -> Plan {
        let phones = phoneClients(), now = Date().timeIntervalSince1970
        var newest = newestConnections()
        for p in phones.values {
            if let device = p.connection.flatMap(Self.device) { newest[device] = max(newest[device] ?? 0, p.opened) }
        }
        // A phone client of a connection its device has since replaced: the app only opens a
        // new connection once the old one is gone, so that client's size is stale.
        func superseded(_ p: PhoneClient) -> Bool {
            guard let device = p.connection.flatMap(Self.device), let latest = newest[device] else { return false }
            return latest > p.opened
        }
        var result = Plan(), best: [String: PhoneClient] = [:]
        let attached = Set(clients.map(\.pid))
        for p in phones.values {
            if superseded(p) { result.stale.insert(p.pid); continue }
            let session: String
            if attached.contains(p.pid) { session = clients.first { $0.pid == p.pid }!.session }
            else if now - p.at < Self.pendingSeconds { session = p.session }
            else { continue }
            if let current = best[session], current.at >= p.at { continue }
            best[session] = p
        }
        result.owners = best.mapValues(\.pid)
        result.pendingSessions = Set(best.filter { !attached.contains($0.value.pid) }.keys)
        return result
    }

    @discardableResult
    private func sync(recalc: Bool) -> Bool { syncQueue(recalc: recalc).ok }

    /// `prefix` (E-14): commands run in front of the flags, in the same tmux client (attach-id's
    /// `copy-mode -q`); `prefixRan` says whether they did. `listed`: clients already listed under
    /// this lock, used for the first attempt instead of listing again.
    private func syncQueue(recalc: Bool, prefix: [String] = [], listed: [Client]? = nil) -> (ok: Bool, prefixRan: Bool) {
        guard enabled else { return (false, false) }
        var changed = false, listed = listed, prefix = prefix
        // A client can leave between the listing and the change (its tty then fails the whole
        // command list): start over from a fresh listing. The prefix is tried once: it names
        // panes listed with the clients, and a failed list is not told apart by cause, so the
        // retries carry the flags alone and the caller runs the prefix's work itself.
        for _ in 0..<3 {
            guard let clients = listed ?? listClients(installHooks: true) else { return (false, false) }
            listed = nil
            let plan = plan(clients)
            var commands = prefix
            for c in clients {
                let ignore = plan.stale.contains(c.pid) || plan.owners[c.session].map { $0 != c.pid } ?? false
                guard ignore != c.ignoring else { continue }
                commands += ["refresh-client", "-t", c.tty, "-f", ignore ? "ignore-size" : "!ignore-size", ";"]
            }
            if commands.count > prefix.count { changed = true }
            // Clients flagged for a phone that has not attached yet (set now or by an earlier
            // sync): if its attach fails, no hook fires, so check again once it must have attached.
            let forPending = clients.contains { plan.pendingSessions.contains($0.session) }
            if forPending, let delayed = Self.shellCommand(delay: Int(Self.pendingSeconds) + 1) {
                commands += ["run-shell", "-b", delayed, ";"]
            }
            // recalculate_sizes() is server-wide; selecting a session's current window is a no-op
            // that runs it (an attach runs it anyway).
            if recalc && changed, let any = clients.first {
                commands += ["select-window", "-t", "=" + any.session + ":"]
            } else if !commands.isEmpty {
                commands.removeLast()
            }
            if commands.isEmpty { return (true, prefix.isEmpty) }
            if let r = try? tmux.run(commands, timeout: 2), r.code == 0 { return (true, !prefix.isEmpty) }
            prefix = []
        }
        return (false, false)
    }

    private static let hooksMarker = "vibeterm-hooks-end"
    private static let panesMarker = "vibeterm-panes-end"
    private static let clientFormat = "#{client_pid}\t#{client_tty}\t#{session_name}\t#{client_flags}"
    /// The hooks (when they are to be installed) and the clients, as one command list.
    private func clientListing(installHooks: Bool) -> [String] {
        var args: [String] = []
        if installHooks, Self.hookCommand() != nil { args += ["show-hooks", "-g", ";", "display-message", "-p", Self.hooksMarker, ";"] }
        return args + ["list-clients", "-F", Self.clientFormat]
    }

    private func listClients(installHooks: Bool) -> [Client]? {
        guard let r = try? tmux.run(clientListing(installHooks: installHooks), timeout: 2), r.code == 0 else { return nil }
        return clients(from: r.out.split(separator: "\n").map(String.init), installHooks: installHooks)
    }

    /// One tmux client for everything attach-id reads before it attaches (E-14): every session's
    /// panes (`Tmux.paneFormat`), then the hooks and the clients, a marker after each part. tmux
    /// drops the rest of the list when `list-panes` fails (no sessions, no server): then the
    /// panes are read as `Tmux.panes` reads them (empty, or `tmux_failed`) and `clients` is nil,
    /// which skips the sync as a failed `listClients` does.
    private func listPanesAndClients() throws -> (panes: [String: Pane], clients: [Client]?) {
        let r = try tmux.run(["list-panes", "-a", "-F", Tmux.paneFormat, ";", "display-message", "-p", Self.panesMarker, ";"]
                             + clientListing(installHooks: true), timeout: 5)
        let lines = r.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let end = lines.firstIndex(of: Self.panesMarker) else {
            guard let out = try Tmux.paneOutput(r) else { return ([:], nil) }
            return (try Tmux.parsePanes(out), nil)
        }
        let panes = try Tmux.parsePanes(lines[..<end].joined(separator: "\n"))
        guard r.code == 0 else { return (panes, nil) }
        return (panes, clients(from: Array(lines[(end + 1)...]), installHooks: true))
    }

    /// The clients in a listing's lines; with `installHooks` the hooks part comes first, and
    /// VibeTerm's own slot in each hook array is set when missing or different.
    private func clients(from listed: [String], installHooks: Bool) -> [Client]? {
        let command = installHooks ? Self.hookCommand() : nil
        let marker = Self.hooksMarker
        var lines = listed
        if let command {
            guard let end = lines.firstIndex(of: marker) else { return nil }
            // VibeTerm's own slot in each hook array, set only when missing or different (a new
            // install path; a server started before this version): every set-hook makes tmux
            // redraw all clients, the phone included.
            let present = Set(lines[..<end])
            let missing = Self.hookEvents.filter { !present.contains("\($0)[80] \(command)") }
            if !missing.isEmpty {
                guard let installed = try? tmux.run(Array(missing.flatMap { ["set-hook", "-g", $0 + "[80]", command, ";"] }.dropLast()), timeout: 2),
                      installed.code == 0 else { return nil }
            }
            lines = Array(lines[(end + 1)...])
        }
        return lines.compactMap { line in
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count == 4, let pid = Int32(c[0]), c[1].hasPrefix("/dev/"), !c[2].isEmpty else { return nil }
            return Client(pid: pid, tty: c[1], session: c[2], ignoring: c[3].split(separator: ",").contains("ignore-size"))
        }
    }

    /// Records of live phone processes; records of ended processes (or a reused pid) are removed.
    private func phoneClients() -> [Int32: PhoneClient] {
        let dir = directory + "/phones"
        var found: [Int32: PhoneClient] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".json") {
            let path = dir + "/" + name
            guard let data = FileManager.default.contents(atPath: path),
                  let p = try? decoder().decode(PhoneClient.self, from: data),
                  let identity = Reaper.identity(p.pid), identity.start == p.start, identity.micro == p.micro else {
                unlink(path); continue
            }
            found[p.pid] = p
        }
        return found
    }

    /// Device → when its newest connection was opened. Older entries are removed (under the lock).
    private func newestConnections() -> [String: Double] {
        let dir = directory + "/connections"
        var found: [String: Double] = [:]
        for device in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            let entries = ((try? FileManager.default.contentsOfDirectory(atPath: dir + "/" + device)) ?? [])
                .compactMap { name in Double(name).map { (name, $0) } }
            guard let newest = entries.max(by: { $0.1 < $1.1 }) else { continue }
            found[device] = newest.1
            for (name, opened) in entries where opened < newest.1 { unlink(dir + "/" + device + "/" + name) }
        }
        return found
    }

    @discardableResult
    private func write(_ data: Data, to path: String) -> Bool {
        let temporary = path + ".tmp-\(getpid())"
        guard FileManager.default.createFile(atPath: temporary, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        if rename(temporary, path) != 0 { unlink(temporary); return false }
        return true
    }

    /// Serializes listing and flagging across processes (hooks fire in quick succession); a sync
    /// that cannot get the lock in time is skipped — the attach goes ahead, the next event fixes it.
    @discardableResult
    private func withLock<T>(wait: TimeInterval, _ body: () throws -> T) rethrows -> T? {
        guard (try? makeDir(directory)) != nil else { return nil }
        let fd = open(directory + "/lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let deadline = ProcessInfo.processInfo.systemUptime + wait
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            usleep(2_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// "address port" of SSH_CONNECTION ("client-address client-port server-address server-port").
    static func connection(_ value: String?) -> String? {
        let parts = value?.split(separator: " ") ?? []
        guard parts.count == 4 else { return nil }
        return parts[0] + " " + parts[1]
    }
    /// The device part of a connection, as a file name.
    static func device(_ connection: String) -> String? {
        guard let address = connection.split(separator: " ").first, !address.isEmpty else { return nil }
        return String(address.map { $0.isLetter || $0.isNumber || $0 == "." ? $0 : "_" })
    }
    /// Start time of the nearest sshd ancestor: launchd starts one sshd per connection.
    static func connectionOpened() -> Double? {
        var pid = getppid()
        for _ in 0..<8 where pid > 1 {
            var name = [CChar](repeating: 0, count: 256)
            if proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name).hasPrefix("sshd"),
               let identity = Reaper.identity(pid) {
                return Double(identity.start) + Double(identity.micro) / 1_000_000
            }
            guard let parent = Reaper.parent(pid) else { return nil }
            pid = parent
        }
        return nil
    }

    /// The hook: tmux command text.
    static func hookCommand() -> String? { shellCommand().map { "run-shell -b \"\($0)\"" } }
    /// `run-shell -b` shows any output or a non-zero exit in the pane (view mode), so the command
    /// discards both. nil when this binary's path cannot be quoted for tmux (double quotes,
    /// formats) and sh (single quotes).
    static func shellCommand(delay: Int? = nil) -> String? {
        guard let executable = Bundle.main.executablePath.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }),
              executable.hasPrefix("/"),
              !executable.unicodeScalars.contains(where: { "'\"\\$#`".unicodeScalars.contains($0) || $0.value < 0x20 || $0.value == 0x7f })
        else { return nil }
        let wait = delay.map { "sleep \($0); " } ?? ""
        return "\(wait)exec >/dev/null 2>&1; '\(executable)' size-sync; exit 0"
    }
}
