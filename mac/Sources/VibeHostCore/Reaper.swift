import Darwin
import Foundation

/// Ending a session must end every process it started. `tmux kill-session` closes the pane's
/// terminal and sends SIGHUP; anything that ignores it (`nohup`, a server with `trap '' HUP`,
/// an MCP helper, a backgrounded build) would otherwise outlive the session as an orphan under
/// launchd, holding memory with nothing on record to end it. Before the kill, the session's
/// processes are collected — the pane's whole descendant tree plus every process of this user that
/// carries this session's `VIBETERM_SESSION_ID` (tmux sets it on the pane; children inherit it, so
/// double-forked daemons are found too) — and after it, whatever is left gets SIGTERM, then SIGKILL.
enum Reaper {
    struct Target: Equatable { let pid: Int32; let start: UInt64; let micro: UInt64 }

    static func identity(_ pid: Int32) -> Target? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Target(pid: pid, start: info.pbi_start_tvsec, micro: info.pbi_start_tvusec)
    }
    static func parent(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }
    static func descendants(of root: Int32, limit: Int = 4096) -> [Int32] {
        var out: [Int32] = [], queue = [root], index = 0
        while index < queue.count, out.count < limit {
            let pid = queue[index]; index += 1
            guard !out.contains(pid) else { continue }
            out.append(pid)
            var children = [Int32](repeating: 0, count: 1024)
            let count = children.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
            if count > 0 { queue += children.prefix(Int(count)).filter { $0 > 0 } }
        }
        return out
    }
    /// This process and its ancestors: a `vibeterm close` run inside the session being closed must
    /// not end itself (or the shell waiting for it) half-way.
    static func selfAndAncestors() -> Set<Int32> {
        var out: Set<Int32> = [], pid = getpid()
        while pid > 1, out.insert(pid).inserted, let next = parent(pid) { pid = next }
        return out
    }
    /// Environment of one of this user's processes (KERN_PROCARGS2: argc, exec path, argv, envp).
    /// Only the environment strings are returned, so a command line that merely mentions the tag
    /// never matches.
    static func environment(_ pid: Int32) -> [String]? { strings(pid)?.environment }
    static func arguments(_ pid: Int32) -> [String]? { strings(pid)?.arguments }
    private static func strings(_ pid: Int32) -> (arguments: [String], environment: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size, buffer[i] != 0 { i += 1 }          // exec path
        while i < size, buffer[i] == 0 { i += 1 }          // padding
        var strings = 0
        var arguments: [String] = []
        while i < size, strings < argc {                   // argv
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            arguments.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1; strings += 1
        }
        var env: [String] = []
        while i < size, buffer[i] != 0 {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            env.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return (arguments, env)
    }
    static func userPIDs() -> [Int32] {
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), UInt32(getuid()), nil, 0)
        guard bytes > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(bytes) / MemoryLayout<Int32>.size + 64)
        let got = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), UInt32(getuid()), $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        return pids.prefix(Int(got) / MemoryLayout<Int32>.size).filter { $0 > 1 }
    }
    /// Processes of the session, found three ways (one alone misses real cases):
    /// - the terminal session id: tmux makes the pane's process a session leader; background jobs,
    ///   `nohup` and processes already adopted by launchd keep that SID — Apple's own binaries too;
    /// - the environment tag: daemons that called setsid() carry it, but macOS hides the
    ///   environment of Apple platform binaries, so this finds node/python/… servers, not /bin/sleep.
    /// (The descendant tree is added by `collect` while it is still intact.)
    ///
    /// Then the SID closure: every process sharing a terminal session with one already found.
    /// Claude Code runs each command in a session of its own; `nohup x &` there leaves `x` in that
    /// session, adopted by launchd once the command returns — and if `x` is an Apple binary, its
    /// environment is hidden. One tagged process in that session (the agent's server, python,
    /// node…) identifies the whole session. Sessions are only inherited, never joined, so a session
    /// holding a tagged process was created inside this terminal session's tree.
    static func members(sessionID: String, sid: pid_t?, extraSIDs: Set<pid_t> = []) -> [Int32] {
        let tag = "VIBETERM_SESSION_ID=" + sessionID
        let all = userPIDs()
        let ownSIDs = Set(selfAndAncestors().map { getsid($0) })
        var found = Set(all.filter { pid in
            if let sid, sid > 1, getsid(pid) == sid { return true }
            return environment(pid)?.contains(tag) ?? false
        })
        var sids = extraSIDs
        if let sid, sid > 1 { sids.insert(sid) }
        for pid in found { let s = getsid(pid); if s > 1 { sids.insert(s) } }
        // Never the caller's own terminal sessions (a `vibeterm close` run from another session).
        sids.subtract(ownSIDs)
        for pid in all where !found.contains(pid) && sids.contains(getsid(pid)) { found.insert(pid) }
        return Array(found)
    }
    static func tagged(_ sessionID: String) -> [Int32] { members(sessionID: sessionID, sid: nil) }

    /// Collected before tmux ends the session (the tree is still intact then). Returns the targets
    /// and the pane's session id, for a second sweep after the kill.
    static func collect(sessionID: String, panePID: Int?) -> (targets: [Target], sid: pid_t?) {
        var sid: pid_t?
        var pids: Set<Int32> = []
        var treeSIDs: Set<pid_t> = []
        if let panePID, let root = Int32(exactly: panePID), root > 1 {
            let tree = descendants(of: root)
            pids.formUnion(tree)
            let s = getsid(root)
            if s > 1 { sid = s }
            // Sessions opened by the agent's own command runner, while their leaders still live.
            for pid in tree { let t = getsid(pid); if t > 1 { treeSIDs.insert(t) } }
        }
        pids.formUnion(members(sessionID: sessionID, sid: sid, extraSIDs: treeSIDs))
        pids.subtract(selfAndAncestors())
        return (pids.compactMap(identity), sid)
    }
    /// After the kill: anything of the session that appeared since `collect`.
    static func sweep(sessionID: String, sid: pid_t?, known: [Target]) -> [Target] {
        let exclude = selfAndAncestors()
        var all = known
        for pid in members(sessionID: sessionID, sid: sid) where !exclude.contains(pid) {
            if let target = identity(pid), !all.contains(target) { all.append(target) }
        }
        return all
    }
    /// Still the same process (pid not reused since it was collected)?
    static func alive(_ target: Target) -> Bool { identity(target.pid) == target }

    /// Gives SIGHUP a moment, then SIGTERM, then SIGKILL. Returns how many had to be signalled.
    @discardableResult
    static func reap(_ targets: [Target], grace: TimeInterval = 0.5, term: TimeInterval = 1.5) -> Int {
        func wait(_ seconds: TimeInterval) -> [Target] {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            var left = targets.filter(alive)
            while !left.isEmpty, ProcessInfo.processInfo.systemUptime < deadline {
                usleep(50_000); left = left.filter(alive)
            }
            return left
        }
        let survivors = wait(grace)
        for target in survivors { _ = kill(target.pid, SIGTERM) }
        let stubborn = survivors.isEmpty ? [] : wait(term)
        for target in stubborn where alive(target) { _ = kill(target.pid, SIGKILL) }
        return survivors.count
    }

    /// Processes still tagged with a session id that is no longer on record (read-only; doctor).
    static func orphans(known: Set<String>) -> [(pid: Int32, session: String)] {
        var out: [(Int32, String)] = []
        for pid in userPIDs() {
            guard let tag = environment(pid)?.first(where: { $0.hasPrefix("VIBETERM_SESSION_ID=") }) else { continue }
            let id = String(tag.dropFirst("VIBETERM_SESSION_ID=".count)).lowercased()
            if !known.contains(id) { out.append((pid, id)) }
        }
        return out
    }
}
