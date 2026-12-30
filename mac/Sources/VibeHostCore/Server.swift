import Foundation
import Darwin

/// Set by Kitestring for Mac before it starts the session service in-process.
public enum HostLauncher {
    nonisolated(unsafe) public static var isApp = false
}

struct ServerOriginRecord: Codable {
    let serverPid: Int
    let origin: String
    let startedAt: String
    /// The tmux binary that started the server (helper 0.11.0+); nil in older records.
    var tmuxPath: String? = nil
    /// Who started it: "app" (Kitestring for Mac), else nil (a terminal / the CLI).
    var launcher: String? = nil
    /// The kernel's start time distinguishes even two tmux processes in the same second.
    var processStart: UInt64? = nil
    var processMicro: UInt64? = nil

    static func identity(_ pid: Int) -> Reaper.Target? {
        guard let number = Int32(exactly: pid), number > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(number, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_ruid == getuid() else { return nil }
        return Reaper.Target(pid: number, start: info.pbi_start_tvsec, micro: info.pbi_start_tvusec)
    }

    private func matches(_ process: Reaper.Target) -> Bool {
        if processStart != nil || processMicro != nil {
            return processStart == process.start && processMicro == process.micro
        }
        // Old records have only the wall clock written just after starting the process.
        guard let date = ActivityRecord.date(startedAt) else { return false }
        return (-1...60).contains(date.timeIntervalSince1970 - Double(process.start))
    }

    static func verified(state: String, pid: Int) -> ServerOriginRecord? {
        guard let (record, _) = liveRecord(state: state), record.serverPid == pid,
              let process = identity(pid), record.matches(process) else { return nil }
        return record
    }

    /// The tmux of a server that is still running: the record's PID is alive and is a tmux
    /// process. Read without contacting the server (no socket, no tmux call). The recorded path
    /// (helper 0.11.0+) when the record has one; for an older record (0.10.x, no path: e.g. a
    /// Homebrew tmux started from the terminal) the running process's own executable
    /// (proc_pidpath), so client and server stay the same build (D1 应修 1).
    static func runningTmux(state: String) -> String? {
        guard let (record, running) = liveRecord(state: state) else { return nil }
        if let path = record.tmuxPath, path.hasPrefix("/"), access(path, X_OK) == 0 { return path }
        return access(running, X_OK) == 0 ? running : nil
    }
    /// The binaries a live server may be using: the recorded path and the process's executable.
    static func runningBinaries(state: String) -> [String] {
        guard let (record, running) = liveRecord(state: state) else { return [] }
        return [record.tmuxPath, running].compactMap { $0 }.filter { $0.hasPrefix("/") }
    }
    /// The recorded server while it still runs. A PID the system gave to a later tmux does not count.
    static func livePID(state: String) -> Int32? {
        guard let (record, _) = liveRecord(state: state), let process = identity(record.serverPid),
              record.matches(process) else { return nil }
        return process.pid
    }
    private static func liveRecord(state: String) -> (ServerOriginRecord, String)? {
        guard let data = BriefStore.readFile(state + "/server-origin.json", limit: 65536),
              let record = try? decoder().decode(ServerOriginRecord.self, from: data),
              let process = identity(record.serverPid) else { return nil }
        // An undated legacy record can locate its client binary, never attest origin or authorize a signal.
        if record.processStart != nil || record.processMicro != nil || ActivityRecord.date(record.startedAt) != nil {
            guard record.matches(process) else { return nil }
        }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(process.pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let running = String(cString: buffer)
        guard (running as NSString).lastPathComponent.hasPrefix("tmux") else { return nil }
        return (record, running)
    }
    /// `bin/tmux` → `bin/tmux-3.6b`: the last symlink resolved (only that one, so the recorded
    /// path still reads like the configured one, /tmp stays /tmp).
    static func resolvingFinalLink(_ path: String) -> String {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return path }
        return target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target
    }
}

struct ServerProbe {
    let status: String
    var error: HostError? = nil
    /// The running server's tmux version ("3.6a"), read in the same call as the probe.
    var version: String? = nil
    /// The running server's pid, from the same call (0.16.1, E-2): hello and an empty server's
    /// list no longer start a second tmux client for it.
    var pid: Int? = nil
    var running: Bool { status == "running" }
}

extension HostService {
    func probeServer(timeout: TimeInterval = 2) -> ServerProbe {
        var info = stat()
        if lstat(paths.socket, &info) != 0, errno == ENOENT {
            do { if try !tmux.socketPresent() { return ServerProbe(status: "stopped") } }
            catch { return ServerProbe(status: "failed", error: error as? HostError) }
        }
        do {
            // A read must never create the very service it is looking for. Require a full reply.
            let response = try tmux.run(["-N", "show-options", "-gqv", "exit-empty", ";", "display-message", "-p", "#{pid} #{version}"], timeout: timeout)
            if response.code == 0 {
                let line = Tmux.probeLine(response.out)
                if let pid = line.pid, pid > 1, Int32(exactly: pid) != nil,
                   let version = line.version, !version.isEmpty, version.utf8.count <= 64 {
                    return ServerProbe(status: "running", version: version, pid: pid)
                }
                return ServerProbe(status: "failed", error: HostError("tmux_failed", "无法确认会话服务状态", "host"))
            }
            if Tmux.serverAbsent(response) { return ServerProbe(status: "stopped") }
            let timedOut = response.code == commandTimeoutExitCode
            return ServerProbe(status: timedOut ? "timed_out" : "failed", error: HostError("tmux_failed",
                timedOut ? "会话服务探测超时；请在 Mac 上运行 vibeterm doctor 后重试"
                         : "无法确认会话服务状态；请在 Mac 上运行 vibeterm doctor 后重试", "host").timedOut(response))
        } catch {
            return ServerProbe(status: "failed", error: (error as? HostError) ?? HostError("tmux_failed", "无法确认会话服务状态", "host"))
        }
    }

    func serverRunning() -> Bool { probeServer().running }

    func checkedServerRunning() throws -> Bool {
        let probe = probeServer()
        if let error = probe.error { throw error }
        return probe.running
    }

    func socketPeerPID() -> Int? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(paths.socket.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: bytes.withUnsafeBytes { $0 })
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { return nil }
        return Int(pid)
    }

    func serverPID() -> Int? {
        if let result = try? tmux.run(["-N", "display-message", "-p", "#{pid}"], timeout: 2), result.code == 0,
           let pid = Int(result.out.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 { return pid }
        return socketPeerPID()
    }

    /// The phone's native history scroll needs config v3 in the *running* server: the live key
    /// (user-keys[0]) and no paste guessing. A server that is not running yet starts with the
    /// installed config.
    func nativeScrollReady() -> Bool { nativeScrollStatus().ready }

    /// `marker`: the config carries `@vibeterm-config` (false: an older config, checked binding
    /// by binding, which tmux 3.7+ no longer prints comparably; reinstalling adds the marker).
    func nativeScrollStatus() -> (ready: Bool, marker: Bool) {
        guard FileManager.default.fileExists(atPath: paths.socket) else {
            let config = (try? String(contentsOfFile: paths.config, encoding: .utf8)) ?? ""
            let lines = Set(config.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            if let marked = config.split(separator: "\n").lazy.compactMap({ Self.markerVersion(configLine: $0.trimmingCharacters(in: .whitespaces)) }).first {
                return (marked >= tmuxConfigVersion && nativeScrollMarkedLines.dropFirst().allSatisfy(lines.contains), true)
            }
            return (nativeScrollConfigLines.allSatisfy(lines.contains), false)
        }
        // A server that cannot be asked is not assumed ready: the phone uses the panel.
        // A terminator prevents a partial/failed probe from looking like an empty server.
        // list-sessions emits zero rows on an empty server; overrides must all disable guessing.
        // -N: these commands can start a server by default. Never restart a stale socket while probing.
        let marked = probeLines([["display-message", "-p", "marker:#{@vibeterm-config}"],
                                 ["show-options", "-sqv", "user-keys[0]"],
                                 ["show-options", "-gqv", "assume-paste-time"],
                                 ["list-sessions", "-F", "session:#{assume-paste-time}"]])
        // user-keys[0] prints no line at all when unset; then the rows no longer line up and
        // the check fails, as it should.
        guard let marked, marked.count >= 3, marked[0].hasPrefix("marker:") else { return (false, false) }
        let sessionsOK = marked.dropFirst(3).allSatisfy { $0 == "session:0" }
        let marker = marked[0].dropFirst("marker:".count)
        if let version = Int(marker) {
            return (version >= tmuxConfigVersion && marked[1] == "\u{1b}[57300~" && marked[2] == "0" && sessionsOK, true)
        }
        guard marker.isEmpty else { return (false, true) }
        // No marker: a config installed before the marker existed. Its bindings, found in the
        // whole tables (tmux 3.7 prints nothing for `list-keys -T <table> <key>`), compared with
        // runs of spaces collapsed (3.7+ pads the key column). One more probe, only for such a server.
        var expected: [String] = []
        for table in ["copy-mode", "copy-mode-vi"] { expected.append("bind-key -T \(table) User0 send-keys -X cancel") }
        for line in [nativeScrollWheelBinding, nativeScrollWheelDownBinding] {
            expected.append(line.replacingOccurrences(of: "bind -T", with: "bind-key -T").replacingOccurrences(of: "if -F", with: "if-shell -F"))
        }
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        }
        guard marked[1] == "\u{1b}[57300~", marked[2] == "0", sessionsOK,
              let bindings = probeLines([["list-keys", "-T", "copy-mode"], ["list-keys", "-T", "copy-mode-vi"], ["list-keys", "-T", "root"]])
        else { return (false, false) }
        let present = Set(bindings.map(normalized))
        return (expected.allSatisfy { present.contains(normalized($0)) }, false)
    }
    /// One tmux call (-N: never starts a server) running `commands`; their output lines without
    /// the terminator, or nil when the call failed or its output is incomplete.
    private func probeLines(_ commands: [[String]]) -> [String]? {
        let args = Array((commands + [["display-message", "-p", "vibeterm-scroll-end"]]).flatMap { $0 + [";"] }.dropLast())
        guard let r = try? tmux.run(["-N"] + args, timeout: 2), r.code == 0 else { return nil }
        let lines = r.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2, lines.last == "", lines[lines.count - 2] == "vibeterm-scroll-end" else { return nil }
        return Array(lines.dropLast(2))
    }
    static func markerVersion(configLine line: String) -> Int? {
        let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard words.count == 4, ["set", "set-option"].contains(words[0]), words[1] == "-g", words[2] == "@vibeterm-config" else { return nil }
        return Int(words[3].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
    }

    func serverInfo(knownPID: Int? = nil, probe: ServerProbe? = nil) -> [String: Any] {
        let probe = knownPID != nil ? ServerProbe(status: "running") : (probe ?? probeServer())
        guard probe.running else {
            var result: [String: Any] = ["running": false, "status": probe.status, "origin": NSNull(), "pid": NSNull()]
            if let error = probe.error { result["error_code"] = error.code }
            return result
        }
        // The probe already answered with the pid (E-2); only a probe without one asks again.
        let pid = knownPID ?? probe.pid ?? serverPID()
        var origin = "unknown"
        if let pid, let record = ServerOriginRecord.verified(state: paths.state, pid: pid),
           ["local-terminal", "ssh-direct"].contains(record.origin) {
            origin = record.origin
        }
        return ["running": true, "status": "running", "origin": origin, "pid": pid.map { $0 as Any } ?? NSNull()]
    }

    private func waitForServer(pid: Int, seconds: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return false }
            let probe = probeServer(timeout: min(2, left))
            if probe.running { return probe.pid == pid }
            usleep(100_000)
        }
    }

    /// tmux makes its socket again when asked (SIGUSR1, tmux(1)): the sessions of a server whose
    /// socket was deleted come back without a second server.
    func reconnectServer() throws {
        guard !FileManager.default.fileExists(atPath: paths.socket), let pid = ServerOriginRecord.livePID(state: paths.state) else { return }
        try makeDir((paths.socket as NSString).deletingLastPathComponent)
        _ = Darwin.kill(pid, SIGUSR1)
        _ = waitForServer(pid: Int(pid), seconds: 3)
    }
    /// `automatic`: nobody asked just now (the App opening or updating, a crash, the login item): a
    /// service the owner stopped stays stopped, false. Anything else is a request and ends that, unless
    /// the owner stopped it after it was `asked`.
    @discardableResult func serverStart(automatic: Bool = false, asked: Date? = nil) throws -> Bool {
        try makeDir(paths.state)
        let fd = open(paths.state + "/server-start.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostError("internal", "无法打开 server 启动锁") }
        defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw HostError("internal", "无法取得 server 启动锁") }
            if ProcessInfo.processInfo.systemUptime >= deadline { throw HostError("lock_timeout", "等待 server 启动锁超时") }
            usleep(20_000)
        }
        if automatic, ServiceStart.stoppedByOwner(state: paths.state) || Installer(home: paths.home).removing { return false }
        if let asked, ServiceStart.stopped(since: asked, state: paths.state) { return false }
        try reconnectServer()
        if try checkedServerRunning() { try ServiceStart.markStopped(false, state: paths.state); return true }
        try makeDir((paths.socket as NSString).deletingLastPathComponent)
        // A cold binary may take seconds on its first run. The client can time out after tmux
        // has accepted the start: never repeat the command or infer success from its exit alone.
        let started = try tmux.run(["start-server", ";", "display-message", "-p", "#{pid}"], timeout: 7)
        guard started.code == 0 || started.code == commandTimeoutExitCode,
              let pid = Int(started.out.trimmingCharacters(in: .whitespacesAndNewlines)),
              let process = ServerOriginRecord.identity(pid), waitForServer(pid: pid, seconds: 3),
              ServerOriginRecord.identity(pid) == process else {
            throw HostError("tmux_failed", "无法启动或识别受管 tmux server").timedOut(started)
        }
        let environment = ProcessInfo.processInfo.environment
        let origin = environment["SSH_CONNECTION"] != nil ? "ssh-direct" : "local-terminal"
        // The App's own server counts as a local GUI session too (same keychain and TCC context
        // as a Terminal-started one, with the App as the responsible process: DECISIONS 5.11).
        // The versioned file behind bin/tmux: a later install switches the link, not this file.
        let record = ServerOriginRecord(serverPid: pid, origin: origin, startedAt: now(),
                                        tmuxPath: paths.tmux.map(ServerOriginRecord.resolvingFinalLink), launcher: HostLauncher.isApp ? "app" : nil,
                                        processStart: process.start, processMicro: process.micro)
        try atomicWrite(encoder().encode(record), to: paths.state + "/server-origin.json")
        try ServiceStart.markStopped(false, state: paths.state)
        return true
    }
    private func withStartLock<T>(_ body: () throws -> T) throws -> T {
        try makeDir(paths.state)
        return try withFileLock(paths.state + "/server-start.lock", timeout: 15, body)
    }

    func prepareServerForCreate(local: Bool, allowBackground: Bool, agent: String) throws -> [String] {
        let probe = probeServer()
        if let error = probe.error { throw error }
        if probe.running {
            let origin = serverInfo(probe: probe)["origin"] as? String ?? "unknown"
            return !local && agent == "claude" && ["ssh-direct", "unknown"].contains(origin)
                ? ["server_not_in_gui_session"] : []
        }
        guard local || allowBackground else {
            throw HostError("server_not_running",
                "Mac 上的 VibeTerm 会话服务未运行。请在 Mac 的终端里运行一次 `vibeterm start`（或用 vibeterm 在本机启动任意会话）后重试。若坚持从手机启动，Codex 可正常使用，但 Claude Code 将无法读取 Mac 钥匙串中的登录凭证。", "host")
        }
        try serverStart()
        return local ? [] : ["server_not_in_gui_session"]
    }

    func stopServer(forRemoval: Bool = false) throws {
        try state.locked { store in
            let panes = try tmux.panes()
            let running = store.sessions.filter { panes[$0.tmuxName]?.hasLivePanes == true }
            guard running.isEmpty else {
                let names = running.map { "\(display($0.number)) \($0.agent) \($0.title)" }
                // detail: the names for English and Spanish (HostText) and Kitestring for Mac.
                throw HostError("sessions_running", "仍有运行中的受管会话：\(names.joined(separator: "；"))。请先关闭这些会话。", "host",
                                detail: names.joined(separator: ", "))
            }
            // Written first, and it must be: from here on nothing starts the service by itself. The
            // start lock: an automatic start that already looked for the note finishes before.
            try withStartLock {
                let already = ServiceStart.stoppedByOwner(state: paths.state)
                // Uninstall must preserve any earlier user stop, including
                // one recorded concurrently. An explicit stop always wins.
                if !forRemoval || !already {
                    try ServiceStart.markStopped(true, state: paths.state, forRemoval: forRemoval)
                }
                var uncertain = false
                do {
                    guard try checkedServerRunning() else { return }
                    let result = try tmux.run(["kill-server"], timeout: 5)
                    // A client timeout does not recall a command already delivered to tmux.
                    uncertain = result.code == commandTimeoutExitCode
                    guard result.code == 0 else {
                        throw HostError("tmux_failed", uncertain ? "未能确认会话服务已停止，已保留停止请求" : "无法停止受管 tmux server", "host").timedOut(result)
                    }
                } catch {
                    if !already && !uncertain { try? ServiceStart.markStopped(false, state: paths.state) }
                    throw error
                }
            }
        }
    }
}
