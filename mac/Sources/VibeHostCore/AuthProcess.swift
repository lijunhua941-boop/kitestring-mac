import Foundation
import Darwin

/// All children get a new process group. No shell, credential arguments or inherited RPC fds.
final class AuthProcess {
    let pid: pid_t
    let input: Int32
    let output: Int32
    let birth: String
    private var reaped = false
    private(set) var exitCode: Int32?
    init(_ executable: String, _ arguments: [String], pty: Bool = false, detached: Bool = false,
         environment overrides: [String: String] = [:], suspended: Bool = false, directory: String? = nil,
         unsetting: Set<String> = []) throws {
        var master: Int32 = -1, slave: Int32 = -1
        var incoming: [Int32] = [-1, -1], outgoing: [Int32] = [-1, -1]
        if pty {
            guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw AuthFailure("launch_failed") }
            var settings = termios(); _ = tcgetattr(slave, &settings)
            settings.c_lflag &= ~tcflag_t(ECHO | ECHONL); _ = tcsetattr(slave, TCSANOW, &settings)
        } else if !detached {
            guard pipe(&incoming) == 0, pipe(&outgoing) == 0 else { throw AuthFailure("launch_failed") }
        }
        let devnull = open("/dev/null", O_RDWR | O_CLOEXEC)
        defer {
            for fd in [slave, incoming[0], outgoing[1], devnull] where fd >= 0 { close(fd) }
        }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        let childIn = detached ? devnull : (pty ? slave : incoming[0])
        let childOut = detached ? devnull : (pty ? slave : outgoing[1])
        posix_spawn_file_actions_adddup2(&actions, childIn, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, childOut, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, pty ? childOut : devnull, STDERR_FILENO)
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }
        // SETSID breaks the SSH controlling-terminal/session association for fallback runners.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | (suspended ? POSIX_SPAWN_START_SUSPENDED : 0) | (detached ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP)))
        if !detached { posix_spawnattr_setpgroup(&attributes, 0) }
        let args = ([executable] + arguments).map { strdup($0) }
        let env = ProcessInfo.processInfo.environment.merging(overrides) { $1 }.filter { !unsetting.contains($0.key) }
            .map { strdup("\($0.key)=\($0.value)") }
        defer { (args + env).forEach { free($0) } }
        var argv = args + [nil], envp = env + [nil], child: pid_t = 0
        let result = posix_spawn(&child, executable, &actions, &attributes, &argv, &envp)
        guard result == 0 else {
            for fd in [master, incoming[1], outgoing[0]] where fd >= 0 { close(fd) }
            throw AuthFailure("launch_failed")
        }
        pid = child; birth = authProcessBirth(child) ?? ""
        input = detached ? -1 : (pty ? master : incoming[1])
        output = detached ? -1 : (pty ? master : outgoing[0])
        if output >= 0 { _ = fcntl(output, F_SETFL, fcntl(output, F_GETFL) | O_NONBLOCK) }
        if input >= 0 { _ = fcntl(input, F_SETFL, fcntl(input, F_GETFL) | O_NONBLOCK) }
    }
    deinit { if input >= 0 { close(input) }; if output >= 0 && output != input { close(output) } }
    func readAvailable() -> Data {
        var result = Data(), bytes = [UInt8](repeating: 0, count: 8192)
        while result.count < 262144 {
            let n = read(output, &bytes, bytes.count)
            if n <= 0 { break }; result.append(contentsOf: bytes[..<n])
        }
        return result
    }
    func send(_ data: Data) throws {
        try writeAll(data, to: input) { _ in HostError("auth_write", "认证进程暂时无法接收，请重试") }
    }
    func pollExit() -> Int32? {
        if let exitCode { return exitCode }
        // WNOWAIT leaves the child as our zombie until stop(), reserving its PID/PGID.
        var info = siginfo_t()
        if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == pid {
            exitCode = info.si_code == CLD_EXITED ? info.si_status : 128 + info.si_status
        }
        return exitCode
    }
    func stop() {
        // While this object owns the unreaped child, its PID cannot be reused. Kill its group
        // before reaping so descendants are cleaned even when the leader has already exited.
        guard !reaped else { return }
        _ = kill(-pid, SIGTERM); usleep(50_000); _ = kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR { }
        reaped = true
        if exitCode == nil { exitCode = 128 }
    }
}

struct AuthFailure: Error { let reason: String; init(_ reason: String) { self.reason = reason } }

func authProcessBirth(_ pid: pid_t) -> String? {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var info = kinfo_proc(), length = MemoryLayout<kinfo_proc>.size
    guard sysctl(&mib, UInt32(mib.count), &info, &length, nil, 0) == 0, length > 0 else { return nil }
    return "\(info.kp_proc.p_starttime.tv_sec):\(info.kp_proc.p_starttime.tv_usec)"
}

func authOfficialURL(_ text: String, provider: String) -> Bool {
    guard text.utf8.count <= 16384, let url = URLComponents(string: text), url.scheme == "https",
          url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
          let host = url.host, url.percentEncodedHost == host,
          url.percentEncodedPath == url.path else { return false }
    var parameters: [String: String] = [:]
    for item in (url.percentEncodedQuery ?? "").split(separator: "&", omittingEmptySubsequences: false) where !item.isEmpty {
        let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(pair[0])
        guard !name.contains("%"), name == name.lowercased(), parameters[name] == nil,
              pair.count == 2, let value = String(pair[1]).removingPercentEncoding, !value.isEmpty else { return false }
        parameters[name] = value
    }
    if provider == "codex" {
        return ["auth.openai.com", "chatgpt.com"].contains(host) && ["/codex/device", "/device", "/activate"].contains(url.path)
    }
    return provider == "claude" && ["claude.com", "claude.ai", "platform.claude.com", "console.anthropic.com"].contains(host)
        && ["/cai/oauth/authorize", "/oauth/authorize"].contains(url.path)
        && ["redirect_uri", "state", "client_id", "code_challenge", "code_challenge_method", "response_type"].allSatisfy { parameters[$0] != nil }
        && parameters["redirect_uri"] == "https://platform.claude.com/oauth/code/callback"
        && parameters["response_type"] == "code" && parameters["code_challenge_method"] == "S256"

}

/// Reparse the bounded accumulated buffer, so escape sequences/UTF-8 split at any byte work.
struct AuthClaudeOutput {
    var data = Data()
    mutating func append(_ bytes: Data) throws {
        guard data.count + bytes.count <= 262144 else { throw AuthFailure("unknown_output") }
        data.append(bytes)
    }
    var plain: String {
        String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{1b}\\][^\u{7}\u{1b}]*(?:\u{7}|\u{1b}\\\\)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
    }
    func link() throws -> String? {
        let text = plain
        // The manual link, not the automatic localhost callback URL. Wait for the prompt so
        // a partial URL can never be presented; terminal soft wraps aren't part of PTY bytes.
        guard text.contains("Paste code here if prompted"), let marker = text.range(of: "If the browser didn't open, visit:", options: .backwards) else { return nil }
        let tail = String(text[marker.upperBound...])
        guard let end = tail.range(of: "Paste code here if prompted") else { return nil }
        let candidate = String(tail[..<end.lowerBound]).filter { !$0.isWhitespace }
        guard authOfficialURL(candidate, provider: "claude") else { throw AuthFailure("unsafe_url") }
        return candidate
    }
}
