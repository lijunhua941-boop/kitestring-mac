import Foundation
import Darwin

public struct CommandResult {
    public let code: Int32
    public let out: String
    public let err: String
    /// A signal number is not an exit status, even when it happens to be 1.
    public internal(set) var exitedNormally = true
}
public let commandTimeoutExitCode: Int32 = 124

/// Child processes started through `command` in this process (the App's refresh benchmark).
public enum SpawnCounter {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value = 0
    public static var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    static func bump() { lock.lock(); value += 1; lock.unlock() }
}

/// The most a child's stdout and stderr together may hold (0.12.0): a shell startup file that
/// prints without end, or a runaway command, used to be read into memory until the timeout.
public let commandOutputLimit = 32 << 20

public func command(_ executable: String, _ args: [String],
             environment: [String: String]? = nil, timeout: TimeInterval? = nil,
             outputLimit: Int = commandOutputLimit) throws -> CommandResult {
    SpawnCounter.bump()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
    if let environment { p.environment = environment }
    let stdout = Pipe(), stderr = Pipe()
    p.standardOutput = stdout; p.standardError = stderr
    p.standardInput = FileHandle.nullDevice
    // Process.waitUntilExit spins the run loop and adds ~60–90 ms after the child has already
    // exited; a termination handler + semaphore returns as soon as the exit is reaped.
    let exited = DispatchSemaphore(value: 0)
    // The exit also wakes the read loop (self-pipe): a grandchild that inherited stdout/stderr
    // (a login shell's background job from .zshrc) can hold them open long after the child has
    // exited, so pipe EOF alone must not decide when the command is finished.
    let wake = Pipe()
    let wakeRead = wake.fileHandleForReading.fileDescriptor, wakeWrite = wake.fileHandleForWriting.fileDescriptor
    p.terminationHandler = { _ in
        var byte: UInt8 = 1
        withExtendedLifetime(wake) { _ = write(wakeWrite, &byte, 1) }
        exited.signal()
    }
    do { try p.run() } catch { throw HostError("internal", "无法启动进程：\(executable)", "host") }
    let outFD = stdout.fileHandleForReading.fileDescriptor, errFD = stderr.fileHandleForReading.fileDescriptor
    for fd in [outFD, errFD, wakeRead] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
    var out = Data(), err = Data(), outOpen = true, errOpen = true
    let deadline = timeout.map { ProcessInfo.processInfo.systemUptime + $0 }
    var timedOut = false
    /// Set when the child has exited: what it wrote is already in the pipes, so read at most this
    /// much longer (normally EOF arrives at once) instead of waiting for every inherited copy to close.
    var drainUntil: TimeInterval?
    var overflowed = false
    while outOpen || errOpen {
        let now = ProcessInfo.processInfo.systemUptime
        if out.count + err.count > outputLimit { overflowed = true; break }
        if let drainUntil, now >= drainUntil { break }
        if let deadline, now >= deadline { timedOut = drainUntil == nil; break }
        var fds: [pollfd] = []
        if outOpen { fds.append(pollfd(fd: outFD, events: Int16(POLLIN | POLLHUP), revents: 0)) }
        if errOpen { fds.append(pollfd(fd: errFD, events: Int16(POLLIN | POLLHUP), revents: 0)) }
        if drainUntil == nil { fds.append(pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)) }
        let limit = [deadline, drainUntil].compactMap { $0 }.min()
        let waitMs: Int32 = limit.map { Int32(max(1, min(100, Int(($0 - now) * 1000)))) } ?? -1
        let ready = fds.withUnsafeMutableBufferPointer { poll($0.baseAddress, nfds_t($0.count), waitMs) }
        if ready < 0 { if errno == EINTR { continue }; break }
        if ready == 0 { continue }
        for item in fds where item.revents != 0 {
            if item.fd == wakeRead { drainUntil = ProcessInfo.processInfo.systemUptime + 0.1; continue }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            let n = read(item.fd, &buffer, buffer.count)
            if n > 0 {
                if item.fd == outFD { out.append(contentsOf: buffer[..<n]) }
                else { err.append(contentsOf: buffer[..<n]) }
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                if item.fd == outFD { outOpen = false } else { errOpen = false }
            }
        }
    }
    // The handler signals exactly once; `reaped` records whether that signal was consumed.
    // After the exit wake the signal is imminent: wait for it (below) rather than against a deadline.
    var reaped = false
    if overflowed {
        if p.isRunning { _ = kill(p.processIdentifier, SIGKILL) }
        exited.wait()
        throw HostError("output_too_large", "命令输出超过 \(outputLimit >> 20) MB：\(executable)", "host")
    }
    if let deadline, !timedOut, drainUntil == nil {
        reaped = exited.wait(timeout: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime)) == .success
        timedOut = !reaped
    }
    if timedOut, !reaped, p.isRunning {
        _ = kill(p.processIdentifier, SIGTERM)
        reaped = exited.wait(timeout: .now() + 0.1) == .success
        if !reaped { _ = kill(p.processIdentifier, SIGKILL) }
    }
    if !reaped { exited.wait() }
    return CommandResult(code: timedOut ? commandTimeoutExitCode : p.terminationStatus,
                         out: String(decoding: out, as: UTF8.self), err: String(decoding: err, as: UTF8.self),
                         exitedNormally: !timedOut && p.terminationReason == .exit)
}

extension HostError {
    /// The same error when the tmux call behind it ran out of time (0.16.1, E-6): `timedOut` for
    /// the helper's own decisions, `detail: "timeout"` for the phone (the message is unchanged).
    func timedOut(_ result: CommandResult) -> HostError {
        guard result.code == commandTimeoutExitCode else { return self }
        var e = self; e.timedOut = true; e.detail = "timeout"; return e
    }
}

struct Pane {
    /// 0 when tmux no longer reports it: tmux 3.8+ blanks `#{pane_pid}` once the pane has exited.
    let serverPid: Int; let name: String; let created: Int; let pid: Int
    let dead: Bool; let exitStatus: Int; let paneID: String
    let attached: Int; let size: String
    /// Panes in the session (all windows): the phone scrolls history natively only with one.
    var paneIDs: [String]
    var hasLivePanes: Bool
    var count: Int { paneIDs.count }
}

/// Parses "tmux 3.6a" / "tmux next-3.7" into (major, minor); nil when unparseable.
public func parseTmuxVersion(_ text: String) -> (Int, Int)? {
    guard let match = text.range(of: #"(\d+)\.(\d+)"#, options: .regularExpression) else { return nil }
    let parts = text[match].split(separator: ".")
    guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return nil }
    return (major, minor)
}
/// Oldest tmux that understands every option and flag this project relies on
/// (`new-session -e`, `run-shell -c`, `window-size smallest`, `allow-passthrough`).
public let minimumTmuxVersion = (3, 3)

/// One deadline shared by several tmux calls (0.11.3, `Tmux.Budget`): each call gets what is left
/// of it, at least `floor`, so a call that hangs uses up the rest instead of adding a full timeout
/// of its own. Worst case for close (R3 review L5): list-panes 5 s, then has-session and
/// kill-session at the 1 s floor each, about 7 s, not 5 (test 「Tmux.Budget：…总时长 ≤ 7 s」).
public struct TmuxBudget {
    /// How long close and create's cleanup wait for tmux in all (not per call): a wedged tmux must
    /// not hold them for the 30 s default, nor 5 s for each of list-panes, has-session and kill-session.
    public static let lockedTimeout: TimeInterval = 5
    public let end: TimeInterval
    public init(_ seconds: TimeInterval = TmuxBudget.lockedTimeout) { self.init(seconds, now: ProcessInfo.processInfo.systemUptime) }
    /// `now` on the uptime clock (tests pass their own).
    public init(_ seconds: TimeInterval, now: TimeInterval) { end = now + seconds }
    public func next(floor: TimeInterval = 1) -> TimeInterval { next(now: ProcessInfo.processInfo.systemUptime, floor: floor) }
    public func next(now: TimeInterval, floor: TimeInterval = 1) -> TimeInterval { max(floor, end - now) }
}

public func businessShellPath() -> String {
    getpwuid(getuid())?.pointee.pw_shell.flatMap { String(cString: $0) } ?? "/bin/zsh"
}

/// Shells that run a `-c` script with positional arguments ("$@", "$1") the way sh does.
let posixShells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "ksh93", "mksh", "oksh", "pdksh", "yash"]
public func isPOSIXShell(_ shell: String) -> Bool { posixShells.contains((shell as NSString).lastPathComponent) }

/// Starts the user's environment in front of a non-POSIX login shell's agent launch: the user's own
/// shell (fish, tcsh, nu…) reports its PATH, and a POSIX shell runs the constant command with it.
/// $1: the user's shell, $2: 1 when it accepts `-l` next to `-c` (not csh/tcsh), then the
/// command's own arguments. Constants only; the shell path is an argument, never command text.
let foreignShellPrelude = #"vt_shell=$1 vt_login=$2; shift 2; if [ "$vt_login" = 1 ]; then vt_path=$("$vt_shell" -l -c '/usr/bin/printenv PATH' </dev/null 2>/dev/null | /usr/bin/tail -n 1); else vt_path=$("$vt_shell" -c '/usr/bin/printenv PATH' </dev/null 2>/dev/null | /usr/bin/tail -n 1); fi; case $vt_path in /*) export PATH="$vt_path" ;; esac; unset vt_shell vt_login vt_path; "#

/// Shared verbatim by business sessions, the read-only authentication environment probe and the
/// terminal assistant: the user's login shell runs the constant `command` with `arguments` as
/// "$@". A login shell that is not POSIX (fish, tcsh, nu…) does not understand "$@" or `-l -i -c`
/// together: /bin/zsh runs the command instead, as a login shell (macOS path_helper), with the
/// PATH the user's own shell reports, so Claude Code / Codex installed through Homebrew, npm or
/// ~/.local/bin are found as they are in the user's terminal.
public func businessShellLaunch(_ command: String, arguments: [String] = [], shell: String = businessShellPath()) -> (executable: String, arguments: [String]) {
    if isPOSIXShell(shell) { return (shell, ["-l", "-i", "-c", command, "vibeterm"] + arguments) }
    let name = (shell as NSString).lastPathComponent
    let login = name == "csh" || name == "tcsh" ? "0" : "1"
    return ("/bin/zsh", ["-l", "-c", foreignShellPrelude + command, "vibeterm", shell, login] + arguments)
}

/// A plain interactive login shell for `shell` sessions; csh/tcsh take `-l` only on its own.
public func interactiveShellArguments(_ shell: String) -> [String] {
    let name = (shell as NSString).lastPathComponent
    return name == "csh" || name == "tcsh" ? ["-l"] : ["-l", "-i"]
}

let agentKeysUnset = "unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL CLAUDE_CODE_OAUTH_TOKEN OPENAI_API_KEY OPENAI_BASE_URL CODEX_API_KEY"

/// The `-c` text of an agent session's login shell. Constants only; user data is never part of
/// the command text (arguments follow as "$@").
public func agentLaunchCommand(agent: String, login: Bool) -> String {
    switch (agent, login) {
    case ("claude", false): return "exec claude \"$@\""
    case ("claude", true): return "exec claude auth login \"$@\""
    // Inline (primary screen): Codex's transcript lands in tmux scrollback, so a drag on the
    // phone scrolls the real terminal history (tmux copy-mode), and it survives resizes intact.
    // Its full-screen mode ignores the wheel and keeps no history.
    case ("codex", false): return "exec codex --no-alt-screen \"$@\""
    // Google Antigravity CLI (helper 0.18.0): it signs in from its own first screen.
    // The official installer puts it in ~/.local/bin, on the PATH of the shells it configured.
    case ("agy", _): return "command -v agy >/dev/null 2>&1 || PATH=\"$HOME/.local/bin:$PATH\"; exec agy \"$@\""
    // Kimi Code and MiniMax Code (0.33.0) sign in on their own first screen too. Keys meant for the
    // other agents stay out of their environment: neither may answer on another account.
    case ("kimi", _): return agentKeysUnset + " MINIMAX_API_KEY; [ -x \"$HOME/.kimi-code/bin/kimi\" ] && PATH=\"$HOME/.kimi-code/bin:$PATH\"; exec kimi \"$@\""
    case ("minimax", _): return agentKeysUnset + " KIMI_API_KEY MOONSHOT_API_KEY; [ -x \"$HOME/.minimax-code/bin/mcode\" ] && PATH=\"$HOME/.minimax-code/bin:$PATH\"; exec mcode \"$@\""
    case ("codex", true): return "exec codex login --device-auth \"$@\""
    default: return "printf '%s\\n' 'Kitestring: unknown agent' >&2; exit 64"
    }
}

struct Tmux {
    let paths: Paths
    /// tmux is normally instantaneous; the default timeout only protects RPC callers
    /// from a wedged server so an SSH request can never hang forever.
    func run(_ args: [String], timeout: TimeInterval? = 30) throws -> CommandResult {
        guard let bin = paths.tmux, access(bin, X_OK) == 0 else { throw HostError("tmux_missing", "找不到 tmux", "host") }
        return try command(bin, ["-u", "-S", paths.socket, "-f", paths.config] + args, timeout: timeout)
    }
    func version() -> (Int, Int)? {
        guard let bin = paths.tmux, let r = try? command(bin, ["-V"], timeout: 5), r.code == 0 else { return nil }
        return parseTmuxVersion(r.out)
    }
    /// The running server's version ("3.6a"), nil when no server answers. Formats and options
    /// behave as the server's tmux does, whichever client binary sends the command (the client
    /// protocol has been 8 since tmux 3.x), so version decisions use this first.
    func serverVersionText() -> String? {
        guard FileManager.default.fileExists(atPath: paths.socket),
              let r = try? run(["display-message", "-p", "#{version}"], timeout: 5), r.code == 0 else { return nil }
        return Self.versionLine(r.out)
    }
    /// The `#{version}` line of a reply ("3.6a", "next-3.7"): the last line with a digit.
    static func versionLine(_ out: String) -> String? {
        out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { $0.contains(where: \.isNumber) })
    }
    /// The server probe's last line, `#{pid} #{version}` ("12345 3.6a", E-2). A line without a
    /// leading pid (a stub, an older reply) is read as the version alone, as before.
    static func probeLine(_ out: String) -> (pid: Int?, version: String?) {
        guard let line = out.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { !$0.isEmpty }) else { return (nil, nil) }
        let words = line.split(separator: " ")
        guard let first = words.first, let pid = Int(first), pid > 0 else { return (nil, versionLine(line)) }
        let version = words.dropFirst().joined(separator: " ")
        return (pid, version.isEmpty ? nil : version)
    }
    func requireSupportedVersion() throws {
        let server = serverVersionText().flatMap(parseTmuxVersion)
        guard let v = server ?? version() else { return } // unknown build string: let tmux itself report errors
        if v.0 < minimumTmuxVersion.0 || (v.0 == minimumTmuxVersion.0 && v.1 < minimumTmuxVersion.1) {
            let need = "\(minimumTmuxVersion.0).\(minimumTmuxVersion.1)"
            throw HostError("tmux_too_old", server != nil
                ? "会话服务正在用的 tmux 版本过旧（\(v.0).\(v.1)），需要 \(need) 或更新；请更新 Kitestring for Mac（或用 Homebrew 升级 tmux），然后运行 vibeterm stop-server 再 vibeterm start"
                : "tmux 版本过旧（\(v.0).\(v.1)），需要 \(need) 或更新；请更新 Kitestring for Mac（或用 Homebrew 升级 tmux）", "host")
        }
    }
    /// `list-panes -a` with this format, one row per pane (`parsePanes`).
    static let paneFormat = ["#{pid}", "#{q:session_name}", "#{session_created}", "#{pane_pid}", "#{pane_dead}", "#{pane_dead_status}", "#{pane_id}", "#{session_attached}", "#{window_width}x#{window_height}"].joined(separator: "\t")
    func panes(timeout: TimeInterval = 5) throws -> [String: Pane] {
        guard try socketPresent() else { return [:] }
        let r = try run(["list-panes", "-a", "-F", Self.paneFormat], timeout: timeout)
        guard let out = try Self.paneOutput(r) else { return [:] }
        return try Self.parsePanes(out)
    }
    /// The output of a `list-panes -a` call: nil for a server without sessions or no server at
    /// all (an empty list, not a failure); any other failure is `tmux_failed`.
    static func paneOutput(_ r: CommandResult) throws -> String? {
        guard r.code == 0 else {
            // A server that is up but has no sessions (vibeterm start, or every session closed
            // with exit-empty off) answers "no current target": an empty list, not a failure.
            if serverAbsent(r) || noSessions(r) { return nil }
            throw HostError("tmux_failed", "无法确认会话状态，请在 Mac 上运行 vibeterm doctor", "host").timedOut(r)
        }
        return r.out
    }
    static func parsePanes(_ out: String) throws -> [String: Pane] {
        var found: [String: Pane] = [:]
        for line in out.split(separator: "\n") {
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count > 1, c[1].range(of: #"\Avt-[0-9a-f]{32}\z"#, options: .regularExpression) != nil else { continue }
            // tmux 3.8+ prints an empty #{pane_pid} for an exited pane (3.7 and earlier keep the PID).
            guard c.count == 9, let server = Int(c[0]), let created = Int(c[2]),
                  let pid = Int(c[3]) ?? (c[3].isEmpty && c[4] == "1" ? 0 : nil), ["0", "1"].contains(c[4]), Int(c[7]) != nil,
                  c[6].range(of: #"\A%[0-9]+\z"#, options: .regularExpression) != nil else {
                throw HostError("tmux_failed", "无法解析会话状态，请在 Mac 上运行 vibeterm doctor", "host")
            }
            // list-panes -a is ordered session → window → pane: the first row is the agent's own
            // pane. A split or extra window (C-] % / C-] c, agent teammate panes) must not replace it.
            if found[c[1]] != nil {
                found[c[1]]?.paneIDs.append(c[6])
                if c[4] == "0" { found[c[1]]?.hasLivePanes = true }
                continue
            }
            found[c[1]] = Pane(serverPid: server, name: c[1], created: created, pid: pid,
                               dead: c[4] == "1", exitStatus: Int(c[5]) ?? 0,
                               paneID: c[6], attached: Int(c[7]) ?? 0, size: c[8],
                               paneIDs: [c[6]], hasLivePanes: c[4] == "0")
        }
        return found
    }
    func livePane(_ s: SessionRecord, _ panes: [String: Pane]) -> Pane? {
        guard let p = panes[s.tmuxName], p.serverPid == s.tmuxServerPid,
              p.created == s.tmuxSessionCreated else { return nil }
        if p.pid == s.panePid { return p }
        // tmux 3.8+ reports no PID for an exited pane: server, session_created and (when
        // recorded) the pane id identify it instead.
        guard p.dead, p.pid == 0, s.paneId == nil || s.paneId == p.paneID else { return nil }
        return p
    }
    /// `launch`: read already (`.some(nil)`: there is none).
    func description(_ s: SessionRecord, _ panes: [String: Pane], launch known: LaunchRecord?? = nil) -> [String: Any] {
        var item: [String: Any] = ["id": s.id, "number": s.number, "display_number": display(s.number),
            "agent": s.agent, "title": s.title, "cwd": s.cwd, "created_at": s.createdAt,
            "state": "gone", "attached_clients": 0]
        if let launch = known ?? LaunchStore(paths: paths).read(s.id) {   // 0.28.0: how it was started
            if let access = launch.access { item["access"] = access }
            if launch.login == true { item["login"] = true }
            if launch.incomplete == true { item["resumes_incomplete"] = true }
            if let resumes = launch.resumes, let latest = resumes.first { item["resumed_from"] = latest; item["resumes"] = resumes }
        }
        if let p = livePane(s, panes) {
            item["state"] = p.dead ? "exited" : "running"
            item["pane_pid"] = p.pid != 0 ? p.pid : s.panePid; item["attached_clients"] = p.attached; item["size"] = p.size
            item["panes"] = p.count
            if p.dead { item["exit_status"] = p.exitStatus }
            // A terminal session's shell is alive as long as the window is open: whether a command
            // runs in it is the terminal's foreground process group (helper 0.16.10). Optional
            // field; nil where it cannot be read (the phone then keeps saying running).
            if s.agent == "shell", !p.dead, let busy = shellCommandRunning(pid_t(p.pid != 0 ? p.pid : s.panePid)) {
                item["command_running"] = busy
            }
        }
        return item
    }
    /// `language`: the App's (an RPC create), set as the session's VIBETERM_LANG so what the helper
    /// prints inside the session (the shell's Enter check, `vibeterm` commands) is in it; nil (a
    /// session made on the Mac) passes the Mac's own VIBETERM_LANG through (helper 0.14.0).
    func create(_ s: SessionRecord, args: [String], login: Bool = false, language: HostLanguage? = nil) throws -> Pane {
        try requireSupportedVersion()
        try makeDir((paths.socket as NSString).deletingLastPathComponent)
        let override = ProcessInfo.processInfo.environment["VIBETERM_AGENT_OVERRIDE_" + s.agent]
        let executable: String; let commandArgs: [String]
        if let override {
            guard override.hasPrefix("/"), access(override, X_OK) == 0 else { throw HostError("agent_missing", "测试 agent 覆盖文件不可执行", "cli") }
            executable = override; commandArgs = args
        } else {
            let shell = businessShellPath()
            if s.agent == "shell" {
                // A plain interactive login shell: for commands an agent will not run itself.
                executable = shell; commandArgs = interactiveShellArguments(shell)
            } else {
                let constant = agentLaunchCommand(agent: s.agent, login: login)
                let launch = businessShellLaunch(constant, arguments:
                    HookConfiguration(paths: paths).arguments(agent: s.agent, login: login) + args, shell: shell)
                executable = launch.executable; commandArgs = launch.arguments
            }
        }
        var tmuxArgs = ["new-session", "-d", "-s", s.tmuxName, "-x", "120", "-y", "40",
                        "-c", s.cwd, "-e", "VIBETERM_SESSION_ID=\(s.id)", "-e", "VIBETERM=1"]
        let locale = ProcessInfo.processInfo.environment
        for key in ["LANG", "LC_ALL", "LC_CTYPE", "VIBETERM_STATE_DIR"] + (language == nil ? ["VIBETERM_LANG"] : []) {
            if let value = locale[key] { tmuxArgs += ["-e", "\(key)=\(value)"] }
        }
        if let language { tmuxArgs += ["-e", "VIBETERM_LANG=\(language.code)"] }
        if !["LC_ALL", "LC_CTYPE", "LANG"].contains(where: { locale[$0]?.range(of: "UTF-8", options: .caseInsensitive) != nil }) {
            tmuxArgs += ["-e", "LANG=en_US.UTF-8"]
        }
        tmuxArgs += ["-e", "COLORTERM=truecolor"]
        // zsh shell sessions: the user's own startup files, then the Enter check (vibe-host shell-check).
        let zdot = paths.home + "/.local/share/vibeterm/zsh"
        if override == nil, s.agent == "shell", (executable as NSString).lastPathComponent == "zsh",
           FileManager.default.fileExists(atPath: zdot + "/.zshrc") {
            if let user = locale["ZDOTDIR"] { tmuxArgs += ["-e", "VIBETERM_USER_ZDOTDIR=\(user)"] }
            tmuxArgs += ["-e", "ZDOTDIR=\(zdot)"]
        }
        AgentHookFiles(home: paths.home).install(agent: s.agent)
        let r = try run(tmuxArgs + ["--", executable] + commandArgs)
        guard r.code == 0 else { throw HostError("tmux_failed", "创建 tmux 会话失败：\(r.err.trimmingCharacters(in: .whitespacesAndNewlines))").timedOut(r) }
        guard let p = try panes()[s.tmuxName] else { throw HostError("tmux_failed", "无法读取新会话状态") }
        return p
    }
    /// How long close and create's cleanup wait for tmux in all (not per call): a wedged tmux must
    /// not hold them for the 30 s default, nor 5 s for each of list-panes, has-session and kill-session.
    static let lockedTimeout: TimeInterval = TmuxBudget.lockedTimeout
    typealias Budget = TmuxBudget
    func kill(_ s: SessionRecord, timeout: TimeInterval = Tmux.lockedTimeout) throws {
        let r = try run(["kill-session", "-t", "=" + s.tmuxName], timeout: timeout)
        if r.code != 0 { throw HostError("tmux_failed", "结束会话失败：\(r.err)").timedOut(r) }
    }
    /// Ends the tmux session by name whether or not it still matches the record (a half-created or
    /// reshaped session must not be left running without a record). Missing session = done.
    func killIfPresent(_ s: SessionRecord, budget: Budget = Budget()) throws {
        if try !socketPresent() { return }
        let has = try run(["has-session", "-t", "=" + s.tmuxName], timeout: budget.next())
        if has.code == 0 { try kill(s, timeout: budget.next()); return }
        // Absent only when tmux says so; any other failure (timeout, socket trouble) must not let
        // the caller drop the record of a session that may still be running. A server with no
        // sessions at all (after a reboot `vibeterm start` brings one up empty) answers "no current
        // target" instead of "can't find session": that session is gone too.
        guard has.code != commandTimeoutExitCode && (Self.errorLines(has).contains { $0.hasPrefix("can't find session") }
                || Self.serverAbsent(has) || Self.noSessions(has)) else {
            throw HostError("tmux_failed", "无法确认会话状态，请在 Mac 上运行 vibeterm doctor", "host").timedOut(has)
        }
    }
    /// Whether there is a server to ask. No socket while the recorded server still runs is neither
    /// "stopped" nor "no sessions": its sessions live on, out of reach (`server_unreachable`).
    func socketPresent() throws -> Bool {
        if FileManager.default.fileExists(atPath: paths.socket) { return true }
        // A server that is just ending removes its socket first.
        for _ in 0..<20 {
            guard ServerOriginRecord.livePID(state: paths.state) != nil else { return false }
            usleep(50_000)
            if FileManager.default.fileExists(atPath: paths.socket) { return true }
        }
        throw HostError("server_unreachable", "会话服务还在运行，但现在连不上它。请在 Mac 上的 Kitestring 菜单里点「启动服务」重新接上", "host")
    }
    /// Ends the session only if it is the recorded one and nothing at all runs in it; tmux decides
    /// both and acts in one step. True when it is gone. Never by name alone (`killIfPresent`).
    func killIfDead(_ s: SessionRecord) throws -> Bool {
        guard let pane = try panes()[s.tmuxName] else { return true }
        guard pane.serverPid == s.tmuxServerPid, pane.created == s.tmuxSessionCreated, !pane.hasLivePanes else { return false }
        let r = try run(["if-shell", "-F", "-t", pane.paneID, Self.all([
            "#{==:#{pid},\(pane.serverPid)}", "#{==:#{session_name},\(s.tmuxName)}", "#{==:#{session_created},\(pane.created)}",
            "#{m/r:^D+$,#{W:#{P:#{?pane_dead,D,L}}}}"]), "kill-session -t =\(s.tmuxName)"], timeout: Self.lockedTimeout)
        guard r.code == 0 else { throw HostError("tmux_failed", "结束会话失败：\(r.err)").timedOut(r) }
        return try panes()[s.tmuxName] == nil
    }
    /// Every condition, as one tmux format (`&&` takes two operands before tmux 3.6).
    static func all(_ conditions: [String]) -> String {
        conditions.dropLast().reversed().reduce(conditions.last ?? "0") { "#{&&:\($1),\($0)}" }
    }
    /// tmux's own error lines, lowercased. They embed the socket path ("error connecting to <path>
    /// (<reason>)"), so classification looks only at how a line starts (and, for connection errors,
    /// at the parenthesised reason it ends with): words inside a path never decide.
    static func errorLines(_ result: CommandResult) -> [String] {
        result.err.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }
    static func noSessions(_ result: CommandResult) -> Bool {
        guard result.code != commandTimeoutExitCode else { return false }
        return errorLines(result).contains { line in
            ["no current target", "no sessions", "no current session"].contains { line.hasPrefix($0) }
        }
    }
    static func serverAbsent(_ result: CommandResult) -> Bool {
        guard result.code != commandTimeoutExitCode else { return false }
        return errorLines(result).contains { line in
            line.hasPrefix("no server running") || (line.hasPrefix("error connecting") &&
                (line.hasSuffix("(no such file or directory)") || line.hasSuffix("(connection refused)")))
        }
    }

    /// Every pane of the session back to live (`copy-mode -q` is a no-op for a live pane): the
    /// phone may have scrolled one that is not the active pane. One tmux call normally; a pane
    /// closed since it was listed fails that call. Refresh once and retry the surviving panes,
    /// with a bounded timeout, rather than silently reporting success on server/permission errors.
    /// Reuse the identity-checked snapshot already obtained by attach/leave_history.
    func leaveHistory(_ s: SessionRecord, pane: Pane) throws {
        func cancel(_ ids: [String]) throws -> CommandResult {
            let all = Array(ids.flatMap { ["copy-mode", "-q", "-t", $0, ";"] }.dropLast())
            return try run(all, timeout: 5)
        }
        let result = try cancel(pane.paneIDs)
        if result.code == 0 { return }
        if result.code != commandTimeoutExitCode,
           let current = livePane(s, try panes()), try cancel(current.paneIDs).code == 0 { return }
        throw HostError("tmux_failed", "无法确认会话状态，请在 Mac 上运行 vibeterm doctor", "host").timedOut(result)
    }
    /// `copy-mode -q` for every pane, as one command list (attach-id puts it in front of the
    /// sizing commands, E-14).
    static func leaveHistoryCommands(_ pane: Pane) -> [String] {
        pane.paneIDs.flatMap { ["copy-mode", "-q", "-t", $0, ";"] }
    }
    /// Whether the pane's visible screen still shows an agent's choice dialog (its footer).
    /// No hook fires when a permission is denied or while an approved tool runs, so a "waiting"
    /// activity is only reported while the dialog is really there; unknown → not waiting.
    func choiceDialogs(in panes: [Pane], shows: (String) -> Bool = Tmux.choiceFooterVisible) -> Set<String> {
        guard !panes.isEmpty else { return [] }
        // One read-only client and one shared deadline, irrespective of waiting count. Use
        // identity-checked pane IDs, not a window index that the user may have moved/renumbered.
        let marker = "vibeterm-capture-" + uuid()
        let commands = panes.flatMap { pane in
            ["capture-pane", "-p", "-t", pane.paneID, ";", "display-message", "-p", "-t", pane.paneID,
             marker + " #{pid} #{pane_pid} #{session_created} #{session_name} #{pane_dead}", ";"]
        }
        guard let r = try? run(["-N"] + commands.dropLast(), timeout: 1), r.code == 0 else { return [] }
        var remaining = r.out[...], found: Set<String> = []
        for pane in panes {
            // A server restart can reuse %0 between list-panes and capture. Revalidate its
            // identity in the same command queue, and refuse partial/misaligned output.
            let boundary = "\n\(marker) \(pane.serverPid) \(pane.pid) \(pane.created) \(pane.name) 0\n"
            guard let range = remaining.range(of: boundary) else { return [] }
            if shows(String(remaining[..<range.lowerBound])) { found.insert(pane.paneID) }
            remaining = remaining[range.upperBound...]
        }
        return remaining.isEmpty ? found : []
    }
    /// The panes whose title says the turn is over without an end of its own ("Stopped | proj | MCode").
    func stoppedTitles(_ panes: [Pane]) -> Set<String> {
        guard !panes.isEmpty, let r = try? run(["list-panes", "-a", "-F", "#{pane_id} #{pane_title}"], timeout: 2), r.code == 0 else { return [] }
        let known = Set(panes.map(\.paneID))
        return Set(r.out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, known.contains(parts[0]), parts[1].hasPrefix("Stopped |") || parts[1].hasPrefix("Failed |") else { return nil }
            return parts[0]
        })
    }
    /// The dialog is the last thing on screen: its footer (possibly wrapped) ends the screen (Claude's and
    /// Codex's input boxes always have a border or status line below them, so typed text can
    /// never pose as one), with a cursor option line ("❯ 1. Yes", "› 1. Yes, proceed", or the
    /// trust prompt's choices) anywhere above it on the visible screen.
    static func choiceFooterVisible(_ screen: String) -> Bool {
        choiceFooterVisible(screen, requireOptions: true)
    }
    /// For an unattended Return, even a partially drawn dialog is enough to stop.
    static func choiceFooterVisible(_ screen: String, requireOptions: Bool) -> Bool {
        if kimiDialogVisible(screen) || minimaxDialogVisible(screen) { return true }
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Match the whole footer, not a prefix such as "Esc to cancel this build". Joining
        // up to three rows also handles a narrow screen wrapping inside the opening phrase.
        let footers: Set<String> = ["esc to cancel", "esc to cancel · tab to amend",
            "enter to confirm", "enter to confirm · esc to cancel",
            "press enter to confirm or esc to cancel",
            "enter to select · ↑/↓ to navigate · esc to cancel",
            // Codex 0.166 (measured 2026-11-03): "Hooks need review", its pickers (/model,
            // /permissions, /review, "Enable full access?"), the reasoning step, the login screen.
            "enter confirm · esc skip", "enter select · esc back", "enter default · s session · esc back",
            "press enter to continue"]
        guard let start = (max(0, lines.count - 3)..<lines.count).first(where: {
            footers.contains(lines[$0...].joined(separator: " ").lowercased()) || codexQuestionFooter(lines[$0...])
                || keyHintFooter(lines[$0...]) || codexFormFooter(lines[$0...])
        }) else { return false }
        if !requireOptions { return true }
        // A form's text field has no option line; its "Field 1/2" line says what it is.
        if codexFormFooter(lines[start...]), lines[..<start].contains(where: codexFormHeader) { return true }
        return lines[..<start].contains { line in
            guard let marker = line.first, marker == "❯" || marker == "›" else { return false }
            let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
            if rest == "No, exit" || rest == "Yes, I trust this folder" { return true }
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            return !digits.isEmpty && rest.dropFirst(digits.count).hasPrefix(". ")
        }
    }
    /// Kimi Code 2.11 (measured): the approval ("↑/↓ select · 1/2/3/4 choose · ↵ confirm", options
    /// "▶ 1. Approve once") and its questions ("↑↓ select  1-3 / ↵ choose  …  esc cancel", options
    /// "→ [1] …"). A rule closes both; its input box is gone while one is open.
    static func kimiDialogVisible(_ screen: String) -> Bool {
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let rule = lines.last, rule.count >= 10, rule.allSatisfy({ $0 == "─" }) else { return false }
        let foot = lines.dropLast().suffix(3).joined(separator: " ")
        // A narrow screen cuts the keys off at its edge.
        let approval = foot.range(of: #"↑/↓ select · [1-9/]+ choose"#, options: .regularExpression) != nil
        let question = foot.range(of: #"↑↓ select +[1-9][-/][1-9 ]"#, options: .regularExpression) != nil
        guard approval || question else { return false }
        return lines.contains { $0.range(of: approval ? #"^▶ \d{1,2}\. "# : #"^→ \[(\d{1,2}|[ x✓])\] "#, options: .regularExpression) != nil }
    }
    /// MiniMax Code 0.9 (measured): a box that ends the screen but for the status line, its last row
    /// the keys ("↑/↓ choose · Enter confirm · Esc deny · Ctrl+C stop", "… Enter send · Esc cancel").
    static func minimaxDialogVisible(_ screen: String) -> Bool {
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let end = lines.lastIndex(where: { $0.hasPrefix("╰─") && $0.hasSuffix("─╯") }), lines.count - end <= 3,
              let top = lines[..<end].lastIndex(where: { $0.hasPrefix("╭─") }) else { return false }
        let rows = lines[(top + 1)..<end].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "│ ")) }
        let foot = rows.suffix(2).joined(separator: " ")
        guard foot.contains("Esc deny · Ctrl+C stop") || foot.contains("Enter deny · Esc go back") || foot.hasSuffix("Enter send · Esc cancel") else { return false }
        return foot.contains("Enter deny") || rows.contains { $0.range(of: #"^› \d{1,2} "#, options: .regularExpression) != nil }
    }
    /// Build 104: a footer of "·"-separated key hints in any order and combination, as the App's
    /// PromptDetector (`known`, VibeTermKit) reads it: Claude Code 2.1.3xx's approval dialog says
    /// "Tab to amend · Esc to cancel" (the reverse of the older "Esc to cancel · Tab to amend"; real
    /// screen in android/core/src/test/resources/alert-screen-claude-bash-2.1.txt), and may add
    /// "ctrl+g to edit in <editor>". Every clause must be a known hint and one of them more than
    /// "tab to amend" / "↑/↓ to navigate"; a narrow screen wraps anywhere (rows joined by a space).
    /// Keep in step with PromptDetector.known.
    static let keyHints: Set<String> = ["esc to cancel", "enter to confirm", "enter to select", "↑/↓ to navigate",
        "tab to amend", "press enter to confirm or esc to cancel", "tab/arrow keys to navigate", "space to toggle",
        "enter confirm", "esc skip", "enter select", "esc back", "enter default", "s session", "press enter to continue",
        "↑/↓ choose", "←/→ change size", "esc not now", "↑/↓ navigate", "tab amend", "ctrl+g edit/expand command"]
    static func keyHintFooter(_ lines: ArraySlice<String>) -> Bool {
        let clauses = lines.joined(separator: " ").lowercased()
            .components(separatedBy: CharacterSet(charactersIn: "·•"))
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard clauses.count >= 2, !clauses.contains(where: \.isEmpty) else { return false }
        let known: (String) -> Bool = {
            keyHints.contains($0) || $0.range(of: #"^ctrl\+g to edit in [a-z0-9 .+_-]{1,24}$"#, options: .regularExpression) != nil
        }
        return clauses.allSatisfy(known) && clauses.contains { !["↑/↓ to navigate", "tab to amend", "↑/↓ navigate", "tab amend"].contains($0) }
    }
    /// Codex's question dialog (`request_user_input`, 0.163): a footer of " | "-separated hints,
    /// wrapped at a separator on a narrow screen. Measured: "tab to add notes | enter to submit
    /// answer | esc to interrupt", with "←/→ to navigate questions" for several questions, "enter
    /// to submit all" on the last one, "tab or esc to clear notes" while notes are open. Every
    /// part must be one of these, and one of them the submit hint.
    static let codexQuestionHints: Set<String> = ["tab to add notes", "tab or esc to clear notes", "enter to submit answer",
                                                   "enter to submit all", "←/→ to navigate questions", "esc to interrupt",
                                                   "⌃p / ⌃n change question"]
    static func codexQuestionFooter(_ lines: ArraySlice<String>) -> Bool {
        let parts = lines.joined(separator: " | ").lowercased().components(separatedBy: " | ")
        return parts.allSatisfy {
            codexQuestionHints.contains($0) || $0.range(of: #"^option \d{1,2}/\d{1,2}$"#, options: .regularExpression) != nil
        } && parts.contains { $0.hasPrefix("enter to submit") }
    }
    /// Codex's MCP form (0.28.0; Codex 0.179-0.180, mcp_server_elicitation.rs `footer_tips`): the
    /// approval of an MCP tool call ("enter to submit | esc to cancel") and a server's own form.
    /// Every part must be one of its hints, a submit hint and "esc to cancel" among them.
    static let codexFormHints: Set<String> = ["enter to submit", "enter to submit answer", "enter to submit all",
        "←/→ to navigate fields", "⌃p / ⌃n change field", "ctrl + p / ctrl + n change field", "f6 to decline", "esc to cancel"]
    static func codexFormFooter(_ lines: ArraySlice<String>) -> Bool {
        let parts = lines.joined(separator: " | ").lowercased().components(separatedBy: " | ")
        return parts.allSatisfy(codexFormHints.contains) && parts.contains("esc to cancel") && parts.contains { $0.hasPrefix("enter to submit") }
    }
    static func codexFormHeader(_ line: String) -> Bool {
        line.range(of: #"^Field \d{1,2}/\d{1,2}( \(\d{1,2} required unanswered\))?$"#, options: .regularExpression) != nil
    }
    /// The whole form is on the screen: strict enough to be believed without a hook (`list`), as
    /// Codex fires none for a form an MCP server opens by itself.
    static func codexFormVisible(_ screen: String) -> Bool {
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let start = (max(0, lines.count - 3)..<lines.count).first(where: { codexFormFooter(lines[$0...]) }) else { return false }
        return lines[..<start].contains(where: codexFormHeader)
    }
    /// Types `text` into the pane as literal keystrokes (`-l`: "/model" is not a key name).
    func sendLiteral(_ pane: Pane, _ text: String) throws {
        let r = try run(["send-keys", "-t", pane.paneID, "-l", text], timeout: 5)
        guard r.code == 0 else { throw HostError("tmux_failed", "无法向会话输入：\(r.err)", "host").timedOut(r) }
    }
    /// One named key (Enter, Escape, Down, Up, BSpace).
    func sendKey(_ pane: Pane, _ key: String) throws {
        let r = try run(["send-keys", "-t", pane.paneID, key], timeout: 5)
        guard r.code == 0 else { throw HostError("tmux_failed", "无法向会话输入：\(r.err)", "host").timedOut(r) }
    }
    /// The screen line the pane's cursor is on (where typed text goes), trailing blanks dropped.
    /// `escapes`: with its SGR attributes (`capture-pane -e`), to tell a dimmed placeholder from text.
    func cursorLine(_ pane: Pane, escapes: Bool = false) throws -> String {
        let at = try run(["display-message", "-p", "-t", pane.paneID, "#{cursor_y}"], timeout: 5)
        guard at.code == 0, let y = Int(at.out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw HostError("tmux_failed", "读取光标位置失败：\(at.err)", "host").timedOut(at)
        }
        let r = try run(["capture-pane", "-p"] + (escapes ? ["-e"] : []) + ["-t", pane.paneID, "-S", "\(y)", "-E", "\(y)"], timeout: 5)
        guard r.code == 0 else { throw HostError("tmux_failed", "读取屏幕失败：\(r.err)", "host").timedOut(r) }
        return String(r.out.split(separator: "\n", omittingEmptySubsequences: false).first ?? "")
            .replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
    }
    /// The pane's visible screen now (wrapped lines joined).
    func screen(_ pane: Pane) throws -> String {
        let r = try run(["capture-pane", "-p", "-J", "-t", pane.paneID], timeout: 5)
        guard r.code == 0 else { throw HostError("tmux_failed", "读取屏幕失败：\(r.err)", "host").timedOut(r) }
        return r.out
    }
    /// The visible screen and up to `back` lines above it (build 85, ModelSwitch: a line that
    /// scrolls off the top is still counted).
    func screen(_ pane: Pane, back: Int) throws -> String {
        let r = try run(["capture-pane", "-p", "-J", "-S", "-\(back)", "-t", pane.paneID], timeout: 5)
        guard r.code == 0 else { throw HostError("tmux_failed", "读取屏幕失败：\(r.err)", "host").timedOut(r) }
        return r.out
    }
    func history(_ s: SessionRecord, lines: Int) throws -> String {
        let r = try run(["capture-pane", "-p", "-J", "-S", "-\(lines)", "-t", "=" + s.tmuxName + ":0.0"])
        guard r.code == 0 else { throw HostError("tmux_failed", "读取历史失败：\(r.err)").timedOut(r) }
        return r.out
    }
}

/// The screen rule `list` verifies a hook's "waiting" against, for the test executable (the
/// type that holds it is internal).
public enum ScreenProbe {
    public static func choiceFooterVisible(_ screen: String) -> Bool { Tmux.choiceFooterVisible(screen) }
    public static func codexFormVisible(_ screen: String) -> Bool { Tmux.codexFormVisible(screen) }
}

/// Whether a command runs in the foreground of the terminal whose shell is `pid`: the terminal's
/// foreground process group is no longer the shell's own. nil: no such process or no terminal.
func shellCommandRunning(_ pid: pid_t) -> Bool? {
    guard pid > 0 else { return nil }
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var info = kinfo_proc(), length = MemoryLayout<kinfo_proc>.size
    guard sysctl(&mib, UInt32(mib.count), &info, &length, nil, 0) == 0, length > 0,
          info.kp_proc.p_pid == pid else { return nil }
    let foreground = info.kp_eproc.e_tpgid, own = info.kp_eproc.e_pgid
    guard foreground > 0, own > 0 else { return nil }
    return foreground != own
}
