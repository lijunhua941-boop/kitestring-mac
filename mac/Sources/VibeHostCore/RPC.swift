import Foundation
import Darwin
import CoreFoundation

enum JSONValue: Encodable {
    case object([String: JSONValue]), array([JSONValue]), string(String), integer(Int), boolean(Bool), double(Double), null
    init(_ value: Any) {
        if let v = value as? JSONDouble { self = .double(v.value) }
        else if let v = value as? [String: Any] { self = .object(v.mapValues(JSONValue.init)) }
        else if let v = value as? [Any] { self = .array(v.map(JSONValue.init)) }
        else if let v = value as? String { self = .string(v) }
        else if let v = value as? NSNumber {
            self = String(cString: v.objCType) == "c" ? .boolean(v.boolValue) : .integer(v.intValue)
        } else { self = .null }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .boolean(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

func emitJSON(_ value: [String: Any]) {
    if let data = try? encoder().encode(JSONValue(value)) {
        // SSH can close stdout while a file transfer is producing its reply. The legacy
        // write(_:) raises an Objective-C exception on EPIPE, bypassing Swift catch and
        // opening a macOS crash alert. A disconnected reader cannot receive a reply.
        try? FileHandle.standardOutput.write(contentsOf: data + Data([10]))
    }
}

public func validTitle(_ value: String) -> Bool {
    let scalars = value.unicodeScalars
    return (1...64).contains(scalars.count) && !scalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        && !value.trimmingCharacters(in: .whitespaces).isEmpty
}
/// Trims surrounding whitespace and derives a title from the directory when none is given.
public func resolvedTitle(_ requested: String?, cwd: String) -> String {
    if let requested = requested?.trimmingCharacters(in: .whitespaces), !requested.isEmpty { return requested }
    let name = String(String.UnicodeScalarView((cwd as NSString).lastPathComponent.unicodeScalars
        .filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64)))
    return name.trimmingCharacters(in: .whitespaces).isEmpty ? "/" : name
}
func normalizedCWD(_ raw: String) throws -> String {
    guard raw.hasPrefix("/") else { throw HostError("invalid_path", "工作目录须为绝对路径") }
    let path = URL(fileURLWithPath: raw).standardizedFileURL.path
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { throw HostError("cwd_not_found", "工作目录不存在") }
    guard isDir.boolValue else { throw HostError("not_a_directory", "工作目录不是文件夹") }
    guard access(path, X_OK) == 0 else { throw HostError("cwd_not_accessible", "无法进入工作目录") }
    return path
}

/// Everything this helper offers, by name (M9): the phone can stop guessing from the version.
/// Only ever added to; `files`, `models` and `feedback` keep their meaning (0.9.0+).
let helloFeatures = ["files", "models", "feedback", "transcript", "transcript_detail", "commands", "set_model",
                     "history", "leave_history", "recent_dirs", "rename", "login", "permission_mode", "shell_session",
                     "shell_assist", "auth", "inbox", "dictate", "size_sync", "native_scroll", "fs_search",
                     "file_get", "file_put", "doctor",
                     // 0.17.0: dev-server preview (`ports` RPC, `port-proxy` gate command).
                     "port_preview", "continue_at", "continue_guard",
                     // 0.17.2: `{"file": path}` scope — a file the conversation links to, read-only.
                     "file_link",
                     // 0.17.3: `fs_thumb` — a small JPEG of an image (the conversation's inline
                     // pictures); files the phone sent (the inbox) open through `{file}`.
                     "fs_thumb",
                     // 0.17.4: `transcript` takes `before` — the page of entries before the oldest
                     // one the phone holds (加载更早的对话 used to re-read the same last 6 MiB).
                     "transcript_before",
                     // 0.18.0: `create` takes agent `agy` (Google Antigravity CLI); its sessions'
                     // transcripts read like Claude's and Codex's; hello.agents has `agy`.
                     "agy",
                     // 0.33.0: `create` takes agents `kimi` (Kimi Code) and `minimax` (MiniMax Code);
                     // hello.agents has both, found only where they are installed.
                     "kimi", "minimax",
                     // 0.11.0: installed by Kitestring for Mac (or `vibe-host install`), tmux from
                     // the running server's own binary, per-device revoke (`deauthorize --key`).
                     "mac_app_install", "device_revoke",
                     // 0.11.1: half-done or unanswering installs are repaired, not refused; versioned
                     // bundled tmux; pairing link scheme from config.json (pair_scheme).
                     "install_repair", "pair_scheme",
                     // doctor RPC takes an optional `lang` (zh-Hans | en | es) for its messages (DL).
                     "doctor_lang",
                     // 0.13.0: every request may carry a top-level `lang` (zh-Hans | en | es) next to
                     // `op`; errors, transcript notes, model and command descriptions and the history
                     // note come back in it. Missing: Chinese, as before.
                     "rpc_lang",
                     // 0.14.0: `attach-id <uuid> <zh-Hans|en|es>`: the helper's own lines in the
                     // phone's terminal (a session that has ended, an attach error) in that language.
                     "attach_lang",
                     // 0.15.0: validates/forwards final request identity and review priority.
                     // Deduplication additionally requires the matching voice service deployment.
                     "dictate_request_id",
                     // 0.16.0: polish `note` says why nothing changed (timeout, rejected, too_long, …),
                     // the wait outlasts the service's deadline, `reuse` passes a retry through, and
                     // the polish payload may be 256 KiB.
                     "polish_retry",
                     // App build 64: dictate mode `feedback` (what the user sent of a dictation, for
                     // the service to learn from); a final passes on the service's `audio` level.
                     "dictate_feedback",
                     // 0.16.6: `git_changes` / `git_diff`, the session folder's changes against HEAD
                     // (read-only; GitChanges.swift, docs/GIT_CHANGES.md).
                     "git_diff",
                     // 0.16.6: lock-screen alerts. `push_register` / `push_unregister` / `push_status`;
                     // a session that starts waiting for the user alerts the registered phones.
                     "push",
                     // 0.16.6: `transcript` may carry `context` (how full the agent's context is).
                     "transcript_context",
                     // 0.16.7 (build 80): `app_update` asks Kitestring for Mac to check for updates
                     // now; reply `requested`, `app` (running | not_running | not_installed) and,
                     // when it had to start the App, `launched` (AppUpdate.swift, docs/MAC_APP.md §4b).
                     "app_update",
                     // 0.16.7: `git_changes` / `git_diff` take an optional `root` (the folder the
                     // phone checked); a session folder that now resolves elsewhere is `root_changed`.
                     "git_root_check",
                     // 0.16.8 (build 81): `account_usage` (params `fresh?`), the weekly and 5-hour
                     // limits of the Mac's Claude Code and Codex accounts (AccountUsage.swift).
                     "account_usage",
                     // 0.19.0 (docs/SESSION_BRIEF.md): `list` may carry `brief`, `git` and
                     // `stalled_since`; RPCs `brief_config` and `brief_handoff`.
                     "session_brief",
                     // 0.19.0: `push_register` takes `brief_key`; alerts may carry `enc`.
                     "push_brief",
                     // Remote windows (docs/DESKTOP.md): the `desktop` gate command relays one
                     // protocol-v1 stream to Kitestring for Mac's DesktopService (Unix socket).
                     "desktop",
                     // 0.21.3: `desktop` makes a terminal it runs on raw, so the phone may ask for
                     // one (sshd then treats the stream as interactive: TCP_NODELAY).
                     "desktop_pty",
                     // 0.22.0: hello carries `dictation` {configured, where, ready?} (where the
                     // phone's voice input is recognised; read from files only).
                     "dictation_status", "desktop_health", "desktop_repair", "tool_board_v1",
                     // 0.27.0 (docs/USAGE_MANAGER.md): `usage_manager`; `account_usage` may carry `credits`.
                     "usage_manager",
                     // 0.28.0 (docs/ARCHITECTURE.md「不断线」): `create` takes `access` ("full") and
                     // `resume_session`; `list` rows may carry `access`, `login`, `resumable`,
                     // `resumed_from` and `resumes`; `service_start`.
                     "access_full", "resume_session", "service_start",
                     // 0.29.0 (docs/MULTI_MAC.md): `machine_status` (CPU, memory, disk, what uses them)
                     // and `projects` (the owner's project list: list, save, scan, create).
                     "machine_status", "projects",
                     // 0.30.0: `projects` takes `check` (what a Mac lacks before work moves to it; names only).
                     "project_check",
                     // 0.30.0: `machines` (what the owner calls each Mac: list, save).
                     "machine_labels",
                     // 0.31.0: `projects` gives versions, `history` and takes `report` (ProjectFacts.swift).
                     "project_versions",
                     // 0.35.0 (docs/DISK.md): `disk` (what fills the disk, a plan of what can go, cleaning by that plan).
                     "disk"]

final class HostService {
    /// How long a create may take to record its tmux session (new-session's own timeout is 30 s).
    static let pendingCreateSeconds: TimeInterval = 45
    func creatingLock(_ id: String) -> String { paths.state + "/creating-" + id + ".lock" }
    /// A record whose create is still running (its creator holds the record's lock): tmux has not
    /// started it yet, or its agent has not taken up the conversation it is to continue. A pending record left by a crash, or by a create whose cleanup could not
    /// be confirmed, holds no lock: listed (and closable) as before.
    func creating(_ s: SessionRecord) -> Bool {
        let fd = open(creatingLock(s.id), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }
    let paths = Paths()
    lazy var state = State(paths)
    lazy var tmux = Tmux(paths: paths)
    private func required(_ params: [String: Any], _ key: String) throws -> String {
        guard let value = params[key] as? String else { throw HostError("bad_request", "缺少参数 \(key)") }
        return value
    }
    private func record(_ store: Store, _ id: String) throws -> SessionRecord {
        guard validUUID(id) else { throw HostError("invalid_id", "无效的会话 UUID") }
        guard let s = store.sessions.first(where: { $0.id == id.lowercased() }) else { throw HostError("session_not_found", "会话不存在") }
        return s
    }
    func resolve(_ token: String) throws -> SessionRecord {
        try state.locked { store in
            if validUUID(token), let s = store.sessions.first(where: { $0.id == token.lowercased() }) { return s }
            if let n = Int(token), let s = store.sessions.first(where: { $0.number == n }) { return s }
            throw HostError(validUUID(token) || Int(token) != nil ? "session_not_found" : "invalid_id", "会话不存在或编号无效")
        }
    }
    /// `language`: the request envelope's `lang` (0.13.0); nil when it had none (Chinese, and the
    /// doctor's own `params.lang`).
    func execute(_ op: String, params: [String: Any], requestId: String?, agentArgs: [String] = [], localCreate: Bool = false,
                 language: HostLanguage? = nil) throws -> [String: Any] {
        let lang = language ?? .zh
        switch op {
        case "auth_start", "auth_status", "auth_submit", "auth_cancel":
            return try AuthJobs(host: self).rpc(op, params, requestId: requestId)
        case "hello":
            // Read-only (M3): hello never waits for the state lock, and a damaged or newer state
            // still answers with what is wrong instead of only an error.
            let stateInfo = state.diagnose()
            let host: String
            if let id = stateInfo.hostId { host = id }
            else if stateInfo.fresh { host = try state.locked { $0.hostId } } // first run: create the identity
            else { throw stateInfo.error ?? HostError("state_corrupt", "无法读取会话状态文件") }
            var hostname = [CChar](repeating: 0, count: 256); _ = gethostname(&hostname, hostname.count)
            let user = ProcessInfo.processInfo.environment["USER"] ?? NSUserName()
            let hostName = String(decoding: hostname.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let probe = probeServer()
            let scroll = probe.error == nil ? nativeScrollStatus() : (ready: false, marker: false)
            let hooks = HookConfiguration(paths: paths)
            var result: [String: Any] = ["host_id": host, "helper_version": helperVersion,
                "protocol": protocolVersion, "user": user, "hostname": hostName,
                "agents": agentAvailabilityAll().mapValues(agentResult),
                "server": serverInfo(probe: probe), "native_scroll": scroll.ready,
                "hooks": hooks.readiness, "features": helloFeatures,
                "state": stateInfo.report(lang), "tmux_config_marker": scroll.marker,
                "dictation": Dictation.helloStatus(paths)]
            if let reason = hooks.claudeBlocked { result["hooks_detail"] = ["claude": reason] }
            if let path = paths.tmux, let r = try? command(path, ["-V"], timeout: 5), r.code == 0 {
                // version: the tmux that actually runs the sessions (the server's when it is up).
                let binary = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
                var info: [String: Any] = ["path": path, "binary_version": binary, "version": binary]
                if let server = probe.version { info["server_version"] = server; info["version"] = "tmux " + server }
                result["tmux"] = info
            } else { result["tmux"] = NSNull() }
            return result
        case "tool_check":
            guard Set(params.keys) == ["host_id", "action", "id"],
                  let target = params["host_id"] as? String, !target.isEmpty, target == state.diagnose().hostId
            else { throw HostError("bad_request", "Invalid tool target") }
            return try ToolBoard(home: paths.home).run(required(params, "action"), id: required(params, "id"))
        case "desktop_repair":
            guard Set(params.keys).isSubset(of: ["host_id", "action", "instance"]),
                  let action = DesktopRepair.Action(rawValue: try required(params, "action")),
                  let host = params["host_id"] as? String, !host.isEmpty, host == state.diagnose().hostId,
                  (action == .resume ? params["instance"] == nil : UUID(uuidString: params["instance"] as? String ?? "") != nil)
            else { throw HostError("bad_request", "Invalid desktop repair target") }
            let result = DesktopRepair.request(action, instance: params["instance"] as? String, paths: paths)
            return ["outcome": result.rawValue]
        case "service_start":
            guard Set(params.keys) == ["host_id"], let target = params["host_id"] as? String, !target.isEmpty,
                  target == state.diagnose().hostId else { throw HostError("bad_request", "Invalid service target") }
            return ["outcome": try ServiceStart.request(self).rawValue]
        case "list":
            CPUHistory.note(paths)
            // With what each continues, read together: a row whose session is just being replaced must
            // not come out without it (the phone would take its predecessors for gone).
            let launchFiles = LaunchStore(paths: paths)
            var (store, launches) = try state.locked { store in
                (store, Dictionary(store.sessions.map { ($0.id, launchFiles.read($0.id)) }, uniquingKeysWith: { a, _ in a }))
            }
            // A session another create is still starting (M2) is not listed until tmux has it.
            store.sessions.removeAll(where: creating)
            let panes = try tmux.panes()
            let activity = ActivityStore(paths: paths)
            var statuses: [String: ActivityRecord] = [:]
            let conversations = ConversationStore(paths: paths)
            var waiting: [Pane] = [], codex: [Pane] = [], minimax: [Pane] = []
            for session in store.sessions {
                guard let pane = tmux.livePane(session, panes), !pane.dead else { continue }
                let status = activity.current(session, pane: pane)
                statuses[session.id] = status
                if status?.activity == "waiting" { waiting.append(pane) }
                else if session.agent == "codex" { codex.append(pane) }
                else if session.agent == "minimax", status?.activity == "working" { minimax.append(pane) }
                // Codex goes to another conversation without a hook: which one it holds is noted while it runs.
                if session.agent == "codex", conversations.known(session.id) || status?.activity == "working",
                   let pid = Int32(exactly: pane.pid), let location = try? transcriptLocation(session, pid: pid, exited: false),
                   // The main turn can fail while a child still needs approval.
                   // Only the visible dialog check below can clear a waiting hook.
                   status?.activity == "working", codexEnd(session, pane, status, location: location) != nil {
                    statuses[session.id] = nil
                }
            }
            let dialogs = tmux.choiceDialogs(in: waiting)
            // 0.28.0: a form an MCP server opens in Codex fires no hook: the turn still says working,
            // or nothing at all (hooks not trusted, a hook too large to read).
            let forms = tmux.choiceDialogs(in: codex, shows: Tmux.codexFormVisible)
            // MiniMax Code runs no hook when its user stops a turn: its window title says so.
            let stopped = tmux.stoppedTitles(minimax)
            // 0.19.0 (session_brief): each repository's git summary, cached (no git process when warm).
            let protected = protectedFilePaths
            var real: [String: String] = [:]
            for session in store.sessions { if let path = Files.realPath(session.cwd).path { real[session.id] = path } }
            let gits = GitSummary.lookup(Array(real.values), paths: paths, protected: protected)
            let briefs = BriefStore(paths: paths)
            let now = Date()
            let sessions = store.sessions.map { session -> [String: Any] in
                var item = tmux.description(session, panes, launch: launches[session.id])
                if let pane = tmux.livePane(session, panes), let status = statuses[session.id],
                   status.activity != "stopped", status.activity != "waiting" || dialogs.contains(pane.paneID),
                   !stopped.contains(pane.paneID) {
                    item["activity"] = status.activity
                    item["activity_reason"] = status.reason
                    item["activity_at"] = status.at
                } else if item["state"] as? String == "gone", session.panePid != 0 {
                    activity.retire(session.id)
                }
                if let pane = tmux.livePane(session, panes), forms.contains(pane.paneID) {
                    item["activity"] = "waiting"; item["activity_reason"] = "question"
                    if item["activity_at"] == nil { item["activity_at"] = now.ISO8601Format() }
                }
                if let brief = briefs.read(session.id)?.json { item["brief"] = brief }
                if ["gone", "exited"].contains(item["state"] as? String ?? ""), panes[session.tmuxName]?.hasLivePanes != true,
                   conversations.read(session)?.available == true { item["resumable"] = true }
                if item["state"] as? String != "gone", let path = real[session.id], let git = gits[path] { item["git"] = git }
                // Working, yet neither its status nor its transcript changed for `stallSeconds`.
                if item["activity"] as? String == "working", let status = statuses[session.id],
                   let at = ActivityRecord.date(status.at), now.timeIntervalSince(at) >= Brief.stallSeconds,
                   let pane = tmux.livePane(session, panes), let pid = Int32(exactly: pane.pid),
                   let location = try? transcriptLocation(session, pid: pid, exited: pane.dead) {
                    let last = max(at, Transcript.modified(location.path))
                    if now.timeIntervalSince(last) >= Brief.stallSeconds { item["stalled_since"] = last.ISO8601Format() }
                }
                // 「重置后继续」(0.17.0): a pending request, or what the last one did (6 h).
                if session.agent != "shell" {
                    item.merge(ContinueSchedule.indication(paths, session.id, live: item["state"] as? String == "running")) { _, value in value }
                }
                return item
            }
            var listing: [String: Any] = ["host_id": store.hostId, "server": serverInfo(knownPID: panes.values.first?.serverPid),
                    "desktop_health": DesktopHealth.report(paths.state + "/desktop"),
                    "sessions": SessionListing.unique(sessions)]
            listing["tool_board"] = ToolBoard(home: paths.home).report(paths: paths)
            return listing
        case "create":
            let agent = try required(params, "agent")
            // agy (Antigravity CLI) since 0.18.0, announced by the `agy` feature.
            guard agent == "shell" || Agents.converses(agent) else { throw HostError("invalid_agent", "工具只能是 claude、codex、agy、kimi、minimax 或 shell") }
            var allowBackground = false
            if let value = params["allow_background_server"] {
                guard let boolean = value as? NSNumber, CFGetTypeID(boolean) == CFBooleanGetTypeID() else {
                    throw HostError("bad_request", "allow_background_server 必须是布尔值")
                }
                allowBackground = boolean.boolValue
            }
            // login: the session runs the agent's own sign-in command (a constant) instead of the agent.
            var login = false
            if let value = params["login"] {
                guard let boolean = value as? NSNumber, CFGetTypeID(boolean) == CFBooleanGetTypeID() else {
                    throw HostError("bad_request", "login 必须是布尔值")
                }
                login = boolean.boolValue
                if login, agent == "shell" { throw HostError("bad_request", "shell 会话没有登录流程") }
                // These sign in on their own first screen: a plain session is their sign-in.
                if Agents.isOptional(agent) { login = false }
            }
            // Claude Code's permission mode for the new session (the App's default-mode setting). Only
            // these two values become arguments; anything else is refused, never passed through.
            var modeArgs: [String] = []
            if let value = params["permission_mode"] {
                guard let mode = value as? String, ["auto", "manual"].contains(mode) else {
                    throw HostError("bad_request", "permission_mode 只能是 auto 或 manual")
                }
                if agent == "claude", !login { modeArgs = ["--permission-mode", mode] }
            }
            // 「完全放行」 (0.28.0): one value, mapped to constants (AgentAccess); it wins over permission_mode.
            var accessLevel: String?
            if let value = params["access"] {
                guard value as? String == "full", !login, let full = AgentAccess.fullArguments(agent) else {
                    throw HostError("bad_request", "access 只能是 full，且只用于 Claude Code 和 Codex 会话")
                }
                accessLevel = "full"; modeArgs = full
            }
            // 「继续这个会话」 (0.28.0): names a managed session; its folder, title and conversation come
            // from the helper's own records.
            var resumeID: String?
            if let value = params["resume_session"] {
                guard let id = value as? String, validUUID(id), !login, ConversationRecord.agents.contains(agent), params["cwd"] == nil else {
                    throw HostError("bad_request", "resume_session 须为可继续的会话的 UUID，且不带 cwd")
                }
                resumeID = id.lowercased()
            }
            let resumed = resumeID.flatMap { id in (try? state.inspect())?.sessions.first { $0.id == id } }
            if login, agent == "codex", !localCreate {
                throw HostError("auth_update_required", "请在 App Store 更新 iPhone 上的 Kitestring，再登录 Codex。")
            }
            // No cwd = the directory a new Mac terminal opens in (home); the agent can move from there itself.
            if params["cwd"] != nil && !(params["cwd"] is String) { throw HostError("bad_request", "cwd 必须是字符串") }
            let requestedCWD = resumed?.cwd ?? (params["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cwd = try normalizedCWD(requestedCWD.isEmpty ? paths.home : requestedCWD)
            guard params["title"] == nil || params["title"] is String else { throw HostError("bad_request", "title 必须是字符串") }
            let tool = Agents.name(agent)
            let defaultTitle = login ? lang.pick("登录 \(tool)", "Sign in to \(tool)", "Iniciar sesión en \(tool)") : nil
            let title = resolvedTitle((params["title"] as? String) ?? resumed?.title ?? defaultTitle, cwd: cwd)
            guard validTitle(title) else { throw HostError("invalid_title", "标题须为 1–64 个字符且不能含控制字符") }
            let cutoff = Date().addingTimeInterval(-7 * 86400)
            let requestDates = ISO8601DateFormatter()
            func priorRequest(_ store: inout Store) throws -> SessionRecord? {
                store.requests = store.requests.filter { requestDates.date(from: $0.value.at).map { $0 >= cutoff } ?? false }
                guard let requestId, let prior = store.requests[requestId] else { return nil }
                guard let s = store.sessions.first(where: { $0.id == prior.sessionId }) else {
                    throw HostError("session_not_found", "该 request_id 已用于已关闭的会话")
                }
                return s
            }
            func replay(_ found: SessionRecord) throws -> [String: Any] {
                // The original create may still be starting tmux (outside the lock, M2): wait for
                // it to record the session rather than report a session that is about to appear.
                var s = found
                let deadline = ProcessInfo.processInfo.systemUptime + Self.pendingCreateSeconds
                while creating(s), ProcessInfo.processInfo.systemUptime < deadline {
                    usleep(50_000)
                    guard let latest = (try? state.inspect())?.sessions.first(where: { $0.id == found.id }) else {
                        throw HostError("session_not_found", "该 request_id 已用于已关闭的会话")
                    }
                    s = latest
                }
                let panes = try tmux.panes()
                var item = tmux.description(s, panes)
                item["replayed"] = true
                if !localCreate, s.agent == "claude", let pid = panes[s.tmuxName]?.serverPid,
                   serverInfo(knownPID: pid)["origin"] as? String != "local-terminal" {
                    item["warnings"] = ["server_not_in_gui_session"]
                }
                return item
            }
            // A retry only reports the original session, even after the server stops. Checking
            // startup first could reject a valid replay or restart a server for a closed request.
            if requestId != nil, let s = try state.locked({ try priorRequest(&$0) }) { return try replay(s) }
            let resume = try resumeID.map { try beginResume($0, agent: agent) }
            defer { resume?.release() }
            // Read a moment ago for its folder: not read then, it would start in another one.
            if let resume, resume.old.cwd != resumed?.cwd { throw HostError("resume_busy", "这个会话的记录刚才没读到，请再试一次") }
            // Starting the server can take many seconds; doing it under the state lock made concurrent
            // list/history calls from the phone fail with lock_timeout. It has its own start lock.
            let preparedWarnings = try prepareServerForCreate(local: localCreate, allowBackground: allowBackground, agent: agent)
            // M2: the lock is held only to write records. Version probes, new-session (up to 30 s)
            // and cleanup run outside it, so hello/list/history from the phone never wait on them.
            let id = uuid(), name = "vt-" + id.replacingOccurrences(of: "-", with: "")
            // Held from before the record exists until it has its tmux identity (or is gone).
            try makeDir(paths.state)
            let creatingFD = open(creatingLock(id), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard creatingFD >= 0, flock(creatingFD, LOCK_EX | LOCK_NB) == 0 else {
                if creatingFD >= 0 { _ = close(creatingFD) }
                throw HostError("internal", "无法创建会话锁", "host")
            }
            var starting = true
            func started() {
                guard starting else { return }
                starting = false
                _ = unlink(creatingLock(id)); _ = flock(creatingFD, LOCK_UN); _ = close(creatingFD)
            }
            defer { started() }
            let reserved: SessionRecord? = try state.locked { store in
                // Another create with the same request ID may have completed since the first check.
                if try priorRequest(&store) != nil { return nil }
                let s = SessionRecord(id: id, number: store.nextNumber, agent: agent, title: title, cwd: cwd,
                    createdAt: now(), tmuxName: name, tmuxServerPid: 0, tmuxSessionCreated: 0,
                    panePid: 0, closedAt: nil)
                store.nextNumber += 1
                store.sessions.append(s)
                if let requestId { store.requests[requestId] = RequestRecord(sessionId: id, at: now()) }
                store.recentDirs.removeAll(where: { $0 == cwd }); store.recentDirs.insert(cwd, at: 0)
                store.recentDirs = Array(store.recentDirs.prefix(10))
                return s // saved when the lock ends: the durable idempotency record before tmux starts
            }
            guard var s = reserved else {
                guard let prior = try state.locked({ try priorRequest(&$0) }) else { throw HostError("session_not_found", "会话不存在") }
                return try replay(prior)
            }
            var confirming = false
            do {
                let launches = LaunchStore(paths: paths)
                let before = resume.flatMap { launches.read($0.old.id) }
                let resumes = resume.map { [$0.old.id] + (before?.resumes ?? []).prefix(LaunchRecord.maxResumes - 1) }
                try launches.save(id, LaunchRecord(access: accessLevel, login: login ? true : nil, resumes: resumes, incomplete: before?.incomplete))
                // stop-server may have run since the first check.
                let warnings = try checkedServerRunning() ? preparedWarnings
                    : try prepareServerForCreate(local: localCreate, allowBackground: allowBackground, agent: agent)
                let p = try tmux.create(s, args: modeArgs + (resume?.conversation.arguments ?? []) + agentArgs, login: login, language: localCreate ? nil : lang)
                s.tmuxServerPid = p.serverPid; s.tmuxSessionCreated = p.created; s.panePid = p.pid; s.paneId = p.paneID
                let recorded = try state.locked { store -> Bool in
                    guard let index = store.sessions.firstIndex(where: { $0.id == id }) else { return false }
                    store.sessions[index] = s
                    return true
                }
                // Closed while it was starting: the close found no pane yet, so end it here.
                guard recorded else {
                    try? tmux.killIfPresent(s)
                    throw HostError("session_not_found", "会话在创建过程中已被关闭")
                }
                if let resume {
                    confirming = true
                    try confirmResumed(s, resume.conversation)
                    // Known before its first hook, so it can go on again at once.
                    ConversationStore(paths: paths).save(id, resume.conversation)
                    // Listed before the row it continues goes: no list ever shows neither, and a
                    // phone that lost this reply finds `resumed_from` there.
                    started()
                    retireResumed(resume.old)
                }
                var item = tmux.description(s, [s.tmuxName: p])
                item["replayed"] = false
                if !warnings.isEmpty { item["warnings"] = warnings }
                return item
            } catch {
                // new-session may have succeeded before the failure (e.g. the status probe):
                // never leave a running agent without a record.
                let creationError = error
                do {
                    if !confirming { try tmux.killIfPresent(s) }
                    else if try !tmux.killIfDead(s) {
                        // Something runs in it: it stays, listed, as holding that conversation.
                        // (Kimi Code and MiniMax Code may have said they hold another: that stands.)
                        if let resume {
                            if !Agents.isOptional(agent) || ConversationStore(paths: paths).noted(s) == nil {
                                ConversationStore(paths: paths).save(id, resume.conversation)
                            } else { try? LaunchStore(paths: paths).save(id, LaunchRecord(access: accessLevel, login: nil, resumes: nil, incomplete: nil)) }
                        }
                        // Asked again after a lost answer, it is not told as the continuation it is not.
                        if let requestId { try? state.locked { store in if store.requests[requestId]?.sessionId == id { store.requests.removeValue(forKey: requestId) } } }
                        throw creationError
                    }
                }
                catch {
                    // Keep the durable pending record when cleanup cannot be confirmed.
                    // A later close can retry; dropping it would orphan a live agent.
                    throw creationError
                }
                try state.locked { store in
                    store.sessions.removeAll(where: { $0.id == id })
                    if let requestId, store.requests[requestId]?.sessionId == id { store.requests.removeValue(forKey: requestId) }
                }
                forgetFiles(id)
                ActivityStore(paths: paths).retire(id)
                throw creationError
            }
        case "rename":
            let id = try required(params, "id"), title = try required(params, "title").trimmingCharacters(in: .whitespaces)
            guard validTitle(title) else { throw HostError("invalid_title", "标题须为 1–64 个字符且不能含控制字符") }
            // The lock only changes the title (0.16.1, E-1); list-panes runs outside it, as for
            // list and close, so a slow tmux never holds up the other RPCs.
            let s = try state.locked { store -> SessionRecord in
                let s = try record(store, id)
                let index = store.sessions.firstIndex(where: { $0.id == s.id })!
                store.sessions[index].title = title
                return store.sessions[index]
            }
            return tmux.description(s, try tmux.panes())
        case "close":
            let id = try required(params, "id")
            guard let confirm = jsonInteger(params["confirm_number"]) else { throw HostError("bad_request", "缺少确认编号") }
            // M2: the lock only reads and then drops the record; listing panes, collecting the
            // process tree and kill-session run between, outside it, within one 5 s tmux budget.
            let s = try state.locked { store -> SessionRecord in
                let s = try record(store, id)
                guard confirm == s.number else { throw HostError("confirm_mismatch", "确认编号不匹配") }
                return s
            }
            // Collected while the process tree is intact; ended after tmux has had its say.
            // 0.11.3: one budget for all three tmux calls. A wedged tmux used to cost 5 s per call
            // (10-15 s before close said so); list-panes running out of time now refuses at once.
            let budget = Tmux.Budget()
            let pane: Pane?
            do { pane = try tmux.panes(timeout: budget.next())[s.tmuxName] }
            catch let e as HostError where e.timedOut { throw e }   // record kept, as below
            catch { pane = nil }
            let (targets, sid) = Reaper.collect(sessionID: s.id, panePID: pane?.pid)
            try tmux.killIfPresent(s, budget: budget)
            try state.locked { store in store.sessions.removeAll(where: { $0.id == s.id }) }
            forgetFiles(s.id)
            // Outside the state lock: waiting for stubborn processes must not block other RPCs. A
            // second sweep catches anything started between the collection and the kill.
            let reaped = Reaper.reap(Reaper.sweep(sessionID: id.lowercased(), sid: sid, known: targets))
            ActivityStore(paths: paths).retire(id.lowercased(), wait: true)
            // After the retirement: a late generator finds no snapshot and writes nothing.
            let live = (try? state.inspect())?.sessions.map(\.id)
            BriefStore(paths: paths).remove(id.lowercased(), keeping: live.map(Set.init))
            return ["closed": true, "reaped": reaped]
        case "history":
            let id = try required(params, "id")
            guard params["lines"] == nil || jsonInteger(params["lines"]) != nil else { throw HostError("bad_request", "历史行数须为 1–5000") }
            let lines = jsonInteger(params["lines"]) ?? 1000
            guard (1...5000).contains(lines) else { throw HostError("bad_request", "历史行数须为 1–5000") }
            let s = try state.locked { store in try record(store, id) }
            guard tmux.livePane(s, try tmux.panes()) != nil else { throw HostError("session_gone", "会话已不存在") }
            return ["text": try tmux.history(s, lines: lines), "lines": lines,
                    "note": lang.pick("历史快照，不是实时终端流", "History snapshot, not the live terminal",
                                      "Instantánea del historial, no el terminal en directo")]
        case "continue_at":
            return try continueAt(params)
        case "ports":
            // Dev-server preview (0.17.0): what this session's processes listen on, loopback only.
            let id = try required(params, "id")
            let s = try state.locked { store in try record(store, id) }
            guard let pane = tmux.livePane(s, try tmux.panes()), !pane.dead else { throw HostError("session_gone", "会话已不存在") }
            let root = Int32(pane.pid != 0 ? pane.pid : s.panePid)
            let listeners = SessionPorts.listening(pids: SessionPorts.processes(sessionID: s.id, panePid: root))
            // Build 85 (add-only): `web` says whether the port answers like a page; the agent's own
            // sockets never do. A phone that predates it shows every port, as before.
            let web = SessionPorts.webPorts(listeners, agentPid: Agents.converses(s.agent) ? root : nil)
            return ["ports": listeners.map { ["port": $0.port, "process": $0.process, "web": web[$0.port] ?? false] as [String: Any] }]
        case "leave_history":
            let id = try required(params, "id")
            let s = try state.locked { store in try record(store, id) }
            guard let pane = tmux.livePane(s, try tmux.panes()) else { throw HostError("session_gone", "会话已不存在") }
            try tmux.leaveHistory(s, pane: pane)
            return ["ok": true]
        case "transcript":
            let id = try required(params, "id")
            if params["limit"] != nil && jsonInteger(params["limit"]) == nil { throw HostError("bad_request", "limit 须为整数") }
            let limit = jsonInteger(params["limit"]) ?? 400
            guard (1...2000).contains(limit) else { throw HostError("bad_request", "limit 须为 1–2000") }
            // Only the lookup needs the state lock; reading and parsing the transcript does not.
            if params["etag"] != nil && !(params["etag"] is String) { throw HostError("bad_request", "etag 须为字符串") }
            if params["since"] != nil && !(params["since"] is String) { throw HostError("bad_request", "since 须为字符串") }
            if params["detail"] != nil && jsonBool(params["detail"]) == nil { throw HostError("bad_request", "detail 须为布尔值") }
            if params["before"] != nil && !(params["before"] is String) { throw HostError("bad_request", "before 须为字符串") }
            let s = try state.locked { store in try record(store, id) }
            return try transcript(s, limit: limit, known: params["etag"] as? String, since: params["since"] as? String,
                                  detail: jsonBool(params["detail"]) ?? false, before: params["before"] as? String, language: lang)
        case "commands":
            let id = try required(params, "id")
            let s = try state.locked { store in try record(store, id) }
            return ["commands": SlashCommands.list(agent: s.agent, cwd: s.cwd, home: paths.home, language: lang)]
        case "models":
            // The models and effort levels the session's agent can switch to (0.10.0+), read-only.
            let id = try required(params, "id")
            let s = try state.locked { store in try record(store, id) }
            guard s.agent == "claude" || s.agent == "codex" else { throw HostError("bad_request", "终端会话没有模型可选") }
            var location: TranscriptLocation?
            if let pane = tmux.livePane(s, try tmux.panes()), let pid = Int32(exactly: pane.pid) {
                location = try? transcriptLocation(s, pid: pid, exited: pane.dead)
            }
            // Codex (0.11.4): the models it used in this rollout too, and its catalog from its own folder.
            return ModelCatalog.list(agent: s.agent, home: paths.home, transcriptPath: location?.path,
                                     codexHome: location?.agent == "codex" ? location?.configDir : nil, language: lang,
                                     snapshots: paths.state + "/models")
        case "set_model":
            // Switches the session's model and/or effort the way the user would at the keyboard
            // (Claude: `/model x`, `/effort y`; Codex: its /model picker, read from the screen at
            // every step), and reports what the agent confirmed.
            let id = try required(params, "id")
            let s = try state.locked { store in try record(store, id) }
            guard s.agent == "claude" || s.agent == "codex" else { throw HostError("bad_request", "终端会话没有模型可选") }
            if params["model"] != nil && !(params["model"] is String) { throw HostError("bad_request", "model 须为字符串") }
            if params["effort"] != nil && !(params["effort"] is String) { throw HostError("bad_request", "effort 须为字符串") }
            let model = params["model"] as? String, effort = params["effort"] as? String
            guard model != nil || effort != nil else { throw HostError("bad_request", "缺少 model 或 effort") }
            if let model, !ModelSwitch.validModel(model) { throw HostError("bad_request", "model 只能是模型名或别名") }
            if let effort, !ModelSwitch.validEffort(effort) { throw HostError("bad_request", "effort 只能是小写字母") }
            guard let pane = tmux.livePane(s, try tmux.panes()), !pane.dead else { throw HostError("session_gone", "会话已不存在") }
            return try ModelSwitch(tmux: tmux, pane: pane, language: lang).apply(agent: s.agent, model: model, effort: effort)
        case "fs_roots", "fs_root_add", "fs_root_remove", "fs_list", "fs_stat", "fs_search", "fs_thumb": return try fileRPC(op, params, language: language)
        case "git_changes", "git_diff": return try gitRPC(op, params)   // 0.16.6, GitChanges.swift
        case "recent_dirs": return try state.locked { ["dirs": $0.recentDirs] }
        case "feedback": return try FeedbackStore.save(params, paths: paths)
        case "push_register": return try PushRegistry(paths: paths).register(params)
        case "push_unregister": return try PushRegistry(paths: paths).unregister(params)
        case "push_status": return PushRegistry(paths: paths).status(params)
        case "brief_config": return try briefConfig(params)   // 0.19.0, Brief.swift
        case "brief_handoff": return try briefHandoff(params)
        case "app_update": return AppUpdateRequest().run()   // build 80, AppUpdate.swift
        case "account_usage": return try accountUsage(params)   // build 81, AccountUsage.swift
        case "usage_manager": return try usageManager(params, language: language)   // 0.27.0, UsageGuardHost.swift
        case "machine_status": return try machineStatus()   // 0.29.0, MachineStatus.swift
        case "disk": return try Disk.call(params, paths: paths, helper: helperExecutable)   // 0.35.0, Disk.swift
        case "machines": return try machines(params)   // 0.30.0, Machines.swift
        case "projects": return try projects(params)   // 0.29.0, Projects.swift
        case "shell_assist": return try shellAssist(params)
        case "shell_assist_cancel": return try shellAssistCancel(params)
        case "doctor":
            guard params["port"] == nil || jsonInteger(params["port"]) != nil else { throw HostError("bad_request", "SSH 端口须为 1–65535") }
            let port = jsonInteger(params["port"]) ?? 22
            guard (1...65535).contains(port) else { throw HostError("bad_request", "SSH 端口须为 1–65535") }
            // An explicit `params.lang` (the doctor's own, DL) wins over the envelope's App language.
            let asked = (params["lang"] as? String).map(HostLanguage.rpc)
            return ["checks": doctor(port: port, language: asked ?? language ?? .zh)]
        default: throw HostError("unknown_op", "未知操作：\(op)")
        }
    }
    /// How long `rpc` waits for its request (E-4); `VIBETERM_TEST_RPC_READ_SECONDS` shortens it (tests).
    static var requestSeconds: TimeInterval {
        ProcessInfo.processInfo.environment["VIBETERM_TEST_RPC_READ_SECONDS"].flatMap(Double.init) ?? 30
    }
    /// The request from stdin: up to 64 KiB + 1 (the extra byte tells a request that is too
    /// large), read with `poll` against one deadline, as a hook's stdin is (0.16.1, E-4). A
    /// client that opens the channel and never finishes its request (an App suspended mid-write,
    /// a link that died quietly) used to keep the process until sshd gave up on the connection;
    /// `timedOut` makes that a `bad_request` instead. Normal clients are unaffected.
    static func readRequest(fd: Int32 = STDIN_FILENO, seconds: TimeInterval = requestSeconds) -> (data: Data, timedOut: Bool) {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return (data, false) }
        defer { _ = fcntl(fd, F_SETFL, flags) }
        while data.count < 65537 {
            let n = read(fd, &buffer, min(buffer.count, 65537 - data.count))
            if n == 0 { return (data, false) }
            if n > 0 { data.append(contentsOf: buffer[..<n]); continue }
            guard errno == EAGAIN || errno == EINTR else { return (data, false) }
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return (data, true) }
            var item = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            _ = poll(&item, 1, Int32(max(1, min(left * 1000, 1000))))
        }
        return (data, false)
    }
    func rpc() -> Int32 {
        // Opportunistic cleanup also runs for hello/list and malformed requests; no directory creation.
        try? AuthJobs(host: self).cleanupIfPresent()
        let request = Self.readRequest()
        let data = request.data
        // The language errors are worded in (0.13.0): the envelope's `lang`; for a request too large
        // or malformed to parse, a top-level-looking `"lang":"…"` in its bytes; else Chinese.
        var errorLanguage = HostLanguage.rpc(Self.scannedLanguage(data))
        do {
            guard data.count <= 65536 else { throw HostError("too_large", "请求超过 64 KiB") }
            // Never run what arrived in time only by chance: the client sends the whole request
            // and closes its end at once.
            guard !request.timedOut else { throw HostError("bad_request", "JSON 请求格式错误", detail: "timeout") }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw HostError("bad_request", "JSON 请求格式错误") }
            let envelopeLanguage = (object["lang"] as? String).map(HostLanguage.rpc)
            errorLanguage = envelopeLanguage ?? (object["op"] as? String == "doctor"
                ? HostLanguage.rpc(((object["params"] as? [String: Any])?["lang"]) as? String) : .zh)
            guard let version = jsonInteger(object["v"]) else { throw HostError("bad_request", "缺少协议版本") }
            guard version == protocolVersion else { throw HostError("unsupported_version", "不支持的协议版本") }
            guard let op = object["op"] as? String else { throw HostError("bad_request", "缺少操作名") }
            let requestId = object["request_id"] as? String
            if object["request_id"] != nil {
                guard let requestId, (1...64).contains(requestId.count),
                      requestId.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil
                else { throw HostError("bad_request", "request_id 格式错误") }
            }
            guard object["params"] == nil || object["params"] is [String: Any] else { throw HostError("bad_request", "params 必须是对象") }
            let params = object["params"] as? [String: Any] ?? [:]
            if op == "create", params.keys.contains("args") {
                throw HostError("bad_request", "远程创建不支持附加参数")
            }
            let started = DispatchTime.now()
            // Failures too (a timeout, transcript_busy): the slow ones are the useful entries.
            defer { if op != "doctor" { SlowLog.note(op: op, since: started, paths: paths) } }
            emitJSON(["v": 1, "ok": true, "result": try execute(op, params: params, requestId: requestId, language: envelopeLanguage)])
        } catch {
            let e = error as? HostError ?? HostError("internal", "内部错误，请在 Mac 上运行 vibeterm doctor", "host")
            var failure: [String: Any] = ["code": e.code, "message": HostText.error(e, errorLanguage), "layer": e.layer]
            // `detail` (0.16.1): the variable part, when the error has one — "timeout" for a tmux
            // call or a request that ran out of time (E-6, E-4), so the App can retry on its own.
            if let detail = e.detail { failure["detail"] = detail }
            emitJSON(["v": 1, "ok": false, "error": failure])
        }
        return 0
    }
    /// `"lang":"en"` in a request that cannot be parsed (too large, malformed): an unescaped quote
    /// before `lang` means it is a key, not text inside a string. nil when there is none.
    static func scannedLanguage(_ data: Data) -> String? {
        let text = String(decoding: data.prefix(65536), as: UTF8.self)
        guard text.contains("\"lang\""), let regex = try? NSRegularExpression(pattern: #"(?<!\\)"lang"\s*:\s*"([A-Za-z_-]{1,16})""#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

/// The `list` reply names each session id once (X1: the App traps on a repeated id).
public enum SessionListing {
    /// One row per id, at the position of its first appearance. Of repeated rows the newest
    /// status wins: a later `activity_at`, then a live pane (running > exited > gone), then the later row.
    public static func unique(_ items: [[String: Any]]) -> [[String: Any]] {
        var order: [String] = [], best: [String: [String: Any]] = [:], rest: [[String: Any]] = []
        for item in items {
            guard let id = item["id"] as? String else { rest.append(item); continue }
            if let kept = best[id] {
                if !newer(kept, than: item) { best[id] = item }
            } else { order.append(id); best[id] = item }
        }
        return order.compactMap { best[$0] } + rest
    }
    /// True when `a` is strictly newer than `b`.
    private static func newer(_ a: [String: Any], than b: [String: Any]) -> Bool {
        let at = { (row: [String: Any]) in (row["activity_at"] as? String).flatMap(ActivityRecord.date) ?? .distantPast }
        if at(a) != at(b) { return at(a) > at(b) }
        let rank = { (row: [String: Any]) in ["gone": 0, "exited": 1, "running": 2][row["state"] as? String ?? ""] ?? 0 }
        return rank(a) > rank(b)
    }
}
