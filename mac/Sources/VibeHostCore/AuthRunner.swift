import Foundation
import Darwin
import Security
import CoreFoundation

/// One runner owns one login process from preparation through verification. Raw output stays
/// bounded in memory; all errors crossing RPC are closed reason codes, never CLI diagnostics.
final class AuthRunner {
    let jobs: AuthJobs
    let id: String
    var child: AuthProcess?
    var loginId: String?
    var loginEnvironment: [String: String] = [:]
    init(host: HostService, id: String) { jobs = AuthJobs(host: host); self.id = id }
    func update(_ change: (inout AuthJob) -> Void) throws {
        try jobs.locked { var job = try jobs.load(id); guard !job.terminal else { throw AuthFailure(job.state) }; change(&job); try jobs.save(job) }
    }
    func check() throws -> AuthJob {
        let job = try jobs.locked { try jobs.load(id) }
        if job.terminal { throw AuthFailure(job.state) }
        if job.cancelRequested { throw AuthFailure("cancelled") }
        if job.expiresAt <= Date().timeIntervalSince1970 { throw AuthFailure("expired") }
        return job
    }
    /// Stop the child before exec can publish secrets; persist ownership before allowing it to run.
    private func spawn(_ executable: String, _ args: [String], pty: Bool = false,
                       environment: [String: String] = [:], directory: String? = nil) throws -> AuthProcess {
        child?.stop(); child = nil
        try update { $0.childStarting = true; $0.childPid = nil; $0.childBirth = nil }
        let p = try AuthProcess(executable, args, pty: pty,
            environment: loginEnvironment.merging(environment) { $1 }, suspended: true, directory: directory)
        child = p
        do {
            guard !p.birth.isEmpty else { throw AuthFailure("launch_failed") }
            try update { $0.childPid = p.pid; $0.childBirth = p.birth; $0.childStarting = false }
            guard kill(p.pid, SIGCONT) == 0 else { throw AuthFailure("launch_failed") }
        } catch { p.stop(); child = nil; throw error }
        return p
    }

    private static let credentialVariables = ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
        "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_PROFILE", "OPENAI_API_KEY", "CODEX_API_KEY"]

    /// Only paths and presence bits leave the shell, never credential values. Startup output is
    /// discarded before the NUL-delimited marker; the same -l -i -c construction launches sessions.
    private func businessEnvironment(provider: String) throws -> (cli: String, home: String, config: String, override: Bool) {
        let flags = Self.credentialVariables.map { "${" + $0 + "+x}" }.map { "\"" + $0 + "\"" }.joined(separator: " ")
        let command = #"{ set +x +v; } 2>/dev/null; exec 2>/dev/null; printf '\0VT_AUTH_ENV\0'; command -v "$1"; printf '\0'; printf '%s\0' "$HOME" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "${CODEX_HOME:-$HOME/.codex}" "$PATH"; printf '%s\0' "# + flags
        let launch = businessShellLaunch(command, arguments: [provider])
        // As a business session starts: a terminal (shell configs may branch on `[[ -t 0 ]]`), the
        // session markers tmux sets, from the home directory. Configs keyed to a project directory
        // (direnv and the like) are not seen; see IMPLEMENTATION.md.
        let result = try statusCommand(launch.executable, launch.arguments, directory: jobs.host.paths.home, pty: true,
                                       environment: ["VIBETERM": "1", "VIBETERM_SESSION_ID": id, "COLORTERM": "truecolor"])
        guard result.code == 0, let marker = result.data.range(of: Data([0] + Array("VT_AUTH_ENV".utf8) + [0])) else { throw AuthFailure("environment_mismatch") }
        let values = result.data[marker.upperBound...].split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard values.count >= 6 + Self.credentialVariables.count else { throw AuthFailure("environment_mismatch") }
        let cli = values[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let home = values[1], config = values[provider == "claude" ? 2 : 3], path = values[4]
        guard [cli, home, config].allSatisfy({ $0.hasPrefix("/") }), access(cli, X_OK) == 0 else { throw AuthFailure("environment_mismatch") }
        let presence = Array(values[5..<(5 + Self.credentialVariables.count)])
        guard presence.allSatisfy({ $0 == "" || $0 == "x" }) else { throw AuthFailure("environment_mismatch") }
        let inherited = ProcessInfo.processInfo.environment
        let relevant = provider == "claude" ? 0..<7 : 7..<9
        let overridden = relevant.contains { presence[$0] == "x" || inherited[Self.credentialVariables[$0]] != nil }
        let configKey = provider == "claude" ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME"
        let ownHome = inherited["HOME"] ?? NSHomeDirectory()
        let ownConfig = inherited[configKey] ?? ownHome + "/." + provider
        let ownCLI = findExecutable(provider).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        try update { $0.environmentAdjusted = ownHome != home || ownConfig != config || ownCLI != URL(fileURLWithPath: cli).resolvingSymlinksInPath().path }
        // Adopt the resolved paths for both login and verification. Path differences from the
        // runner are reconciled here; credential overrides cannot safely be copied and stay attention.
        loginEnvironment = ["HOME": home, provider == "claude" ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME": config, "PATH": path]
        return (URL(fileURLWithPath: cli).resolvingSymlinksInPath().path, home,
                URL(fileURLWithPath: config).standardizedFileURL.path, overridden)
    }
    func run() -> Int32 {
        guard validUUID(id) else { return 2 }
        _ = signal(SIGPIPE, SIG_IGN)
        let fifo = jobs.directory(id) + "/control"
        var fd: Int32 = -1
        var outcome = "failed", reason = "unknown_output"
        var claudeLoginSucceeded = false
        do {
            try jobs.prepare()
            try jobs.locked {
                var job = try jobs.load(id)
                guard !job.terminal, job.runnerPid == nil else { throw AuthFailure("already_running") }
                job.runnerPid = getpid(); job.runnerBirth = authProcessBirth(getpid())
                try jobs.save(job)
            }
            guard mkfifo(fifo, 0o600) == 0 else { throw AuthFailure("launch_failed") }
            fd = open(fifo, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw AuthFailure("launch_failed") }
            let job = try check()
            let inherited = ProcessInfo.processInfo.environment
            var cli = findExecutable(job.provider)
            var home = inherited["HOME"] ?? NSHomeDirectory()
            var config = inherited[job.provider == "claude" ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME"] ?? home + "/." + job.provider
            var environmentVerified = false, credentialOverride = false
            do {
                let resolved = try businessEnvironment(provider: job.provider)
                cli = resolved.cli; home = resolved.home; config = resolved.config
                credentialOverride = resolved.override; environmentVerified = (try check()).environmentAdjusted != true
            } catch {
                _ = try check() // cancellation/expiry must not turn into a fallback login
            }
            guard let cli else { throw AuthFailure("cli_missing") }
            guard config.hasPrefix("/") else { throw AuthFailure("environment_mismatch") }
            try update { $0.cliPath = cli; $0.configDirectory = config; $0.home = home }
            if job.provider == "claude" {
                let credentials = config + "/.credentials.json"
                let before = signature(credentials)
                var keychain: SecKeychain?, status: SecKeychainStatus = 0
                let writable = SecKeychainCopyDefault(&keychain) == errSecSuccess
                    && SecKeychainGetStatus(keychain, &status) == errSecSuccess
                    && status & SecKeychainStatus(kSecUnlockStateStatus | kSecWritePermStatus) == SecKeychainStatus(kSecUnlockStateStatus | kSecWritePermStatus)
                try update { $0.credentialLocation = writable ? "keychain_available" : "keychain_unverified" }
                try claude(cli: cli, control: fd)
                claudeLoginSucceeded = true
                let changed = signature(credentials) != nil && signature(credentials) != before
                try update { $0.credentialLocation = changed ? "file_updated" : (writable ? "keychain_available" : "keychain_unverified") }
                let statusResult = try statusCommand(cli, ["auth", "status"])
                guard statusResult.code == 0, let object = try? JSONSerialization.jsonObject(with: statusResult.data) as? [String: Any],
                      let method = object["authMethod"] as? String else { throw AuthFailure("status_failed") }
                let safeMethod = ["none", "claude.ai", "oauth_token", "api_key", "api_key_helper", "third_party"].contains(method) ? method : "unknown"
                try update { $0.authMethod = safeMethod }
                if let reported = object["configDirectory"] as? String, URL(fileURLWithPath: reported).standardizedFileURL.path != URL(fileURLWithPath: config).standardizedFileURL.path { throw AuthFailure("environment_mismatch") }
                if method != "claude.ai" || credentialOverride { outcome = "attention"; reason = "credential_override" }
                else if changed || !writable { outcome = "attention"; reason = "credential_file_risk" }
                else if !environmentVerified { outcome = "attention"; reason = "environment_mismatch" }
                else if !job.businessContext || !job.guiContext { outcome = "attention"; reason = "business_unverified" }
                else { outcome = "completed"; reason = "" }
            } else {
                try codex(cli: cli)
                let status = try statusCommand(cli, ["login", "status"])
                guard status.code == 0 else { throw AuthFailure("status_failed") }
                try update { $0.credentialLocation = FileManager.default.fileExists(atPath: config + "/auth.json") ? "codex_file" : "codex_configured_store" }
                outcome = credentialOverride || !environmentVerified || !job.businessContext ? "attention" : "completed"
                reason = credentialOverride ? "credential_override" : (!environmentVerified ? "environment_mismatch" : (!job.businessContext ? "business_unverified" : ""))
            }
        } catch {
            reason = (error as? AuthFailure)?.reason ?? "process_failed"
            if reason == "already_running" { return 2 }
            outcome = reason == "cancelled" || reason == "expired" ? reason : ((claudeLoginSucceeded || ["credential_override", "environment_mismatch"].contains(reason)) ? "attention" : "failed")
        }
        if let loginId, let child, outcome != "completed" {
            try? sendRPC(child, method: "account/login/cancel", id: 99, params: ["loginId": loginId])
        }
        child?.stop(); child = nil
        if fd >= 0 { close(fd) }; _ = unlink(fifo)
        try? update { $0.finish(outcome, reason) }
        if ["completed","attention"].contains(outcome), let provider = try? jobs.load(id).provider {
            ToolBoard(home: jobs.host.paths.home).loginFinished(provider)
        }
        return 0
    }
    private func signature(_ path: String) -> String? {
        var s = stat(); guard lstat(path, &s) == 0 else { return nil }
        return "\(s.st_ino):\(s.st_size):\(s.st_mtimespec.tv_sec):\(s.st_mtimespec.tv_nsec)"
    }
    private func statusCommand(_ cli: String, _ args: [String], directory: String? = nil, pty: Bool = false,
                               environment: [String: String] = [:]) throws -> (code: Int32, data: Data) {
        child?.stop(); child = nil
        let p = try spawn(cli, args, pty: pty, environment: environment, directory: directory ?? loginEnvironment["HOME"])
        defer { p.stop(); child = nil }
        var bytes = Data(); let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            _ = try check(); bytes.append(p.readAvailable())
            guard bytes.count <= 262144 else { throw AuthFailure("unknown_output") }
            if let code = p.pollExit() { bytes.append(p.readAvailable()); return (code, bytes) }
            usleep(30_000)
        }
        throw AuthFailure("status_failed")
    }
    private func claude(cli: String, control: Int32) throws {
        // The login page opens on the phone; ask Claude not to open one on the Mac as well (if this
        // version ignores BROWSER, a harmless tab opens on the Mac).
        let p = try spawn(cli, ["auth", "login"], pty: true, environment: ["BROWSER": "/usr/bin/true"], directory: loginEnvironment["HOME"])
        var parser = AuthClaudeOutput(), published = false, input = Data(), invalidCount = 0
        let preparationDeadline = Date().addingTimeInterval(60)
        while true {
            _ = try check()
            try parser.append(p.readAvailable())
            let text = parser.plain
            if !published, let link = try parser.link() {
                try update { $0.url = link; $0.state = "waiting" }; published = true
            }
            let invalids = text.components(separatedBy: "Invalid code.").count - 1
            if invalids > invalidCount {
                invalidCount = invalids; try update { $0.state = "waiting"; $0.reason = "invalid_code" }
            }
            var bytes = [UInt8](repeating: 0, count: 512)
            let n = read(control, &bytes, bytes.count)
            if n > 0 { input.append(contentsOf: bytes[..<n]) }
            if let end = input.firstIndex(of: 10) {
                let code = input.prefix(upTo: end)
                input.removeSubrange(...end)
                guard published, code.count <= 400 else { throw AuthFailure("invalid_code") }
                // The exact original code#state goes to the same PTY, with echo disabled.
                try p.send(Data(code) + Data([10]))
            }
            if let exit = p.pollExit() {
                try parser.append(p.readAvailable())
                guard exit == 0 && parser.plain.contains("Login successful.") else { throw AuthFailure("login_failed") }
                return
            }
            if !published && Date() > preparationDeadline { throw AuthFailure("unknown_output") }
            usleep(30_000)
        }
    }
    private func sendRPC(_ p: AuthProcess, method: String, id: Int? = nil, params: [String: Any]? = nil) throws {
        var object: [String: Any] = ["method": method]
        if let id { object["id"] = id }; if let params { object["params"] = params }
        try p.send(JSONSerialization.data(withJSONObject: object) + Data([10]))
    }
    private func codex(cli: String) throws {
        let p = try spawn(cli, ["app-server"], directory: loginEnvironment["HOME"])
        try sendRPC(p, method: "initialize", id: 1, params: ["clientInfo": ["name": "vibeterm_auth", "version": "1.0"], "capabilities": ["experimentalApi": true]])
        var buffer = Data(), stage = 1
        var stageDeadline = Date().addingTimeInterval(60)
        while true {
            _ = try check(); buffer.append(p.readAvailable())
            guard buffer.count <= 262144 else { throw AuthFailure("unknown_output") }
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer.prefix(upTo: end); buffer.removeSubrange(...end)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw AuthFailure("unknown_output") }
                if let error = message["error"] as? [String: Any] {
                    let text = (error["message"] as? String ?? "").lowercased()
                    throw AuthFailure(text.contains("device code") && (text.contains("not enabled") || text.contains("disabled")) ? "device_disabled"
                        : (text.contains("expired") ? "expired" : ([-32601, -32602].contains(jsonInteger(error["code"]) ?? 0) ? "unsupported" : "login_failed")))
                }
                let result = message["result"] as? [String: Any]
                if jsonInteger(message["id"]) == 1 && stage == 1, result != nil {
                    try sendRPC(p, method: "initialized")
                    try sendRPC(p, method: "account/login/start", id: 2, params: ["type": "chatgptDeviceCode"])
                    stage = 2
                } else if jsonInteger(message["id"]) == 2 && stage == 2, let result {
                    guard result["type"] as? String == "chatgptDeviceCode", let login = result["loginId"] as? String, !login.isEmpty, login.count <= 256,
                          let url = result["verificationUrl"] as? String, authOfficialURL(url, provider: "codex"),
                          let code = result["userCode"] as? String, code.range(of: #"\A[A-Za-z0-9-]{4,64}\z"#, options: .regularExpression) != nil else { throw AuthFailure("unsafe_url") }
                    loginId = login
                    try update { $0.url = url; $0.userCode = code; $0.state = "waiting"; $0.expiresAt = min($0.expiresAt, Date().timeIntervalSince1970 + 900) }
                    stage = 3
                } else if message["method"] as? String == "account/login/completed", stage == 3,
                          let params = message["params"] as? [String: Any], params["loginId"] as? String == loginId {
                    guard let success = params["success"] as? NSNumber, CFGetTypeID(success) == CFBooleanGetTypeID(), success.boolValue else {
                        throw AuthFailure((params["error"] as? String)?.lowercased().contains("expired") == true ? "expired" : "login_failed")
                    }
                    try update { $0.state = "verifying"; $0.url = nil; $0.userCode = nil }
                    try sendRPC(p, method: "account/read", id: 3, params: ["refreshToken": false]); stage = 4; stageDeadline = Date().addingTimeInterval(15)
                } else if jsonInteger(message["id"]) == 3 && stage == 4, let result {
                    guard let account = result["account"] as? [String: Any], let type = account["type"] as? String else { throw AuthFailure("status_failed") }
                    try update { $0.authMethod = type == "chatgpt" ? "chatgpt" : (type == "apiKey" ? "api_key" : "unknown") }
                    guard type == "chatgpt" else { throw AuthFailure("credential_override") }
                    return
                }
            }
            if p.pollExit() != nil { throw AuthFailure("process_failed") }
            if stage != 3 && Date() > stageDeadline { throw AuthFailure("unsupported") }
            usleep(30_000)
        }
    }
}
