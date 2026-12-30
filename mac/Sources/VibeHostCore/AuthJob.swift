import Foundation
import Darwin

/// Only this minimal snapshot crosses SSH. No account payload, raw CLI output or credentials.
struct AuthJob: Codable {
    var job: String
    var provider: String
    var hostId: String
    var user: String
    var expiresAt: Double
    var startRequests: [String] = []
    var createdAt = Date().timeIntervalSince1970
    var state = "starting"
    var reason = ""
    var businessContext = false
    var guiContext = false
    var credentialLocation = "unknown"
    var authMethod: String?
    var url: String?
    var userCode: String?
    var cancelRequested = false
    var runnerPid: Int32?
    var runnerBirth: String?
    var environmentAdjusted: Bool?
    var childStarting: Bool?
    var childPid: Int32?
    var childBirth: String?
    var configDirectory: String?
    var cliPath: String?
    var home: String?
    var terminal: Bool { ["completed", "attention", "failed", "cancelled", "expired"].contains(state) }
    mutating func finish(_ state: String, _ reason: String = "") {
        self.state = state; self.reason = reason; url = nil; userCode = nil
        childStarting = nil; childPid = nil; childBirth = nil; runnerPid = nil; runnerBirth = nil
    }
    var response: [String: Any] {
        var r: [String: Any] = ["job": job, "provider": provider, "host_id": hostId, "user": user,
            "expires_at": expiresAt, "state": state, "reason": reason, "business_context": businessContext,
            "gui_context": guiContext, "credential_location": credentialLocation]
        if let url { r["url"] = url }; if let userCode { r["user_code"] = userCode }
        if provider == "claude", let configDirectory { r["credential_file"] = configDirectory + "/.credentials.json" }
        if let authMethod { r["auth_method"] = authMethod }
        return r
    }
}

struct AuthJobs {
    let host: HostService
    var root: String { host.paths.home + "/.local/state/vibeterm/auth" }
    func directory(_ id: String) -> String { root + "/" + id }
    func prepare() throws {
        var s = stat()
        if lstat(root, &s) == 0 {
            guard s.st_mode & S_IFMT == S_IFDIR, s.st_uid == getuid() else { throw AuthFailure("unsafe_state") }
        }
        try makeDir(root)
    }
    func load(_ id: String) throws -> AuthJob {
        guard validUUID(id) else { throw HostError("auth_invalid_job", "认证任务无效，请重试") }
        let path = directory(id.lowercased())
        var s = stat()
        guard lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == getuid(), s.st_mode & 0o077 == 0,
              let data = FileManager.default.contents(atPath: path + "/status.json"),
              let job = try? decoder().decode(AuthJob.self, from: data), job.job == id.lowercased()
        else { throw HostError("auth_expired", "认证任务已过期，请重新登录") }
        return job
    }
    func save(_ job: AuthJob) throws { try atomicWrite(encoder().encode(job), to: directory(job.job) + "/status.json") }
    func locked<T>(_ body: () throws -> T) throws -> T { try withFileLock(root + "/jobs.lock", body) }
    func stopRecorded(_ job: AuthJob) {
        if let pid = job.childPid, pid > 1, let birth = job.childBirth, !birth.isEmpty,
           authProcessBirth(pid) == birth, getpgid(pid) == pid {
            _ = kill(-pid, SIGTERM); usleep(50_000)
            if authProcessBirth(pid) == birth { _ = kill(-pid, SIGKILL) }
        }
    }
    func cleanupIfPresent() throws {
        var s = stat()
        guard lstat(root, &s) == 0 else { return }
        guard s.st_mode & S_IFMT == S_IFDIR, s.st_uid == getuid(), s.st_mode & 0o077 == 0 else { return }
        // Ordinary RPCs wait at most 0.2 s on login work; a still-contended lock skips this pass
        // (the next RPC that gets the lock cleans, and the phone's status polls clean too). A pass reads a
        // few small files (one live job per tool; finished ones are deleted a minute after expiry);
        // it is not capped, or an expired job holding a code could be skipped behind others.
        try withFileLock(root + "/jobs.lock", timeout: 0.2) { try cleanup() }
    }
    func cleanup() throws {
        for id in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where validUUID(id) {
            var metadata = stat()
            guard lstat(directory(id), &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
                  metadata.st_uid == getuid(), metadata.st_mode & 0o077 == 0 else { continue }
            // The jobs lock excludes in-progress atomic writes by every runner.
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory(id))) ?? []
                where name.hasPrefix("status.json.tmp-") {
                _ = unlink(directory(id) + "/" + name)
            }
            guard var job = try? load(id) else { continue }
            let live = job.runnerPid != nil && job.runnerBirth != nil
                && job.runnerPid.flatMap(authProcessBirth) == job.runnerBirth
            if !job.terminal, Date().timeIntervalSince1970 > job.expiresAt || (!live && (job.runnerPid != nil || Date().timeIntervalSince1970 > job.createdAt + 15)) {
                stopRecorded(job); job.finish(Date().timeIntervalSince1970 > job.expiresAt ? "expired" : "failed", "runner_lost")
                _ = unlink(directory(id) + "/control"); try save(job)
            }
            if job.terminal && Date().timeIntervalSince1970 > job.expiresAt + 60 {
                try? FileManager.default.removeItem(atPath: directory(id))
            }
        }
    }
    func rpc(_ op: String, _ params: [String: Any], requestId: String?) throws -> [String: Any] {
        try prepare()
        return try locked {
            try cleanup()
            if op == "auth_start" {
                guard let provider = params["provider"] as? String, ["claude", "codex"].contains(provider), Set(params.keys) == ["provider"] else {
                    throw HostError("auth_invalid_provider", "请选择 Claude Code 或 Codex")
                }
                let existing = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [])
                    .filter { validUUID($0) }.compactMap { try? load($0) }
                if let requestId, let prior = existing.first(where: { $0.startRequests.contains(requestId) }) {
                    guard prior.provider == provider else { throw HostError("auth_invalid_provider", "认证请求与工具不匹配") }
                    return prior.response
                }
                if var active = existing.first(where: { $0.provider == provider && !$0.terminal }) {
                    if let requestId, !active.startRequests.contains(requestId) {
                        active.startRequests = Array((active.startRequests + [requestId]).suffix(128)); try save(active)
                    }
                    return active.response
                }
                let probe = host.probeServer()
                if let error = probe.error { throw error }
                // Claude stores its login in the login keychain, which only the session service
                // (started on the Mac) can write; from SSH the login would land somewhere the
                // terminal may not read. Refuse rather than report a login that does not apply.
                if provider == "claude", !probe.running {
                    throw HostError("auth_needs_service", "Mac 上的会话服务未运行。请先在 Mac 本机终端运行 vibeterm start，再登录 Claude Code。")
                }
                let hostId = try host.state.locked { $0.hostId }
                var job = AuthJob(job: uuid(), provider: provider, hostId: hostId, user: NSUserName(), expiresAt: Date().timeIntervalSince1970 + 1200)
                if let requestId { job.startRequests = [requestId] }
                job.businessContext = probe.running
                job.guiContext = probe.running && host.serverInfo(probe: probe)["origin"] as? String == "local-terminal"
                try makeDir(directory(job.job)); try save(job)
                do {
                    if probe.running {
                        // Constant executable, a validated UUID, and complete redirection. tmux
                        // never sees a code/URL and never creates or writes to a pane.
                        let command = "exec </dev/null >/dev/null 2>&1; \"$HOME/.local/share/vibeterm/bin/vibe-host\" auth-spawn \(job.job); exit 0"
                        let result = try host.tmux.run(["run-shell", "-b", command], timeout: 5)
                        guard result.code == 0 else { throw AuthFailure("launch_failed") }
                    } else {
                        _ = try AuthProcess(host.paths.home + "/.local/share/vibeterm/bin/vibe-host", ["auth-runner", job.job], detached: true)
                    }
                } catch {
                    job.finish("failed", "launch_failed"); try save(job)
                }
                return job.response
            }
            guard let id = params["job"] as? String else { throw HostError("auth_invalid_job", "缺少认证任务") }
            var job = try load(id)
            guard job.hostId == (try host.state.locked { $0.hostId }) else { throw HostError("auth_host_changed", "Mac 身份已改变") }
            guard Set(params.keys).isSubset(of: op == "auth_submit" ? ["job", "code"] : ["job"]) else { throw HostError("bad_request", "认证参数无效") }
            if op == "auth_status" { return job.response }
            if op == "auth_cancel" {
                if !job.terminal { job.cancelRequested = true; try save(job) }
                return job.response
            }
            guard op == "auth_submit", job.provider == "claude", job.state == "waiting", !job.cancelRequested,
                  Date().timeIntervalSince1970 < job.expiresAt, let code = params["code"] as? String,
                  code.utf8.count <= 400, code.range(of: #"\A[A-Za-z0-9._~+/=%-]+#[A-Za-z0-9._~+/=%-]+\z"#, options: .regularExpression) != nil else {
                throw HostError("auth_invalid_code", "请粘贴本次 Claude 页面完整的授权码（含 # 后的部分）")
            }
            guard let url = job.url, let components = URLComponents(string: url),
                  let state = components.queryItems?.first(where: { $0.name == "state" })?.value,
                  !state.isEmpty, code.split(separator: "#", omittingEmptySubsequences: false).last.map(String.init) == state else {
                throw HostError("auth_invalid_code", "授权码不属于本次登录，请重新复制")
            }
            let fd = open(directory(job.job) + "/control", O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw HostError("auth_not_ready", "正在确认，请稍后重试") }
            defer { close(fd) }
            let data = Data((code + "\n").utf8)
            guard data.count <= fpathconf(fd, _PC_PIPE_BUF) else { throw HostError("auth_invalid_code", "授权码长度不受支持") }
            let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard written == data.count else { throw HostError("auth_not_ready", "正在确认，请稍后重试") }
            job.state = "submitting"; job.reason = ""; try save(job)
            return job.response
        }
    }
}
