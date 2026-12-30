import Darwin
import Foundation

/// Which conversation each managed session holds (helper 0.28.0, feature `resume_session`), so a
/// session whose terminal is gone (the Mac restarted, tmux ended, the agent exited) can go on.
/// `<state>/conversations/<session id>.json`, 0600: the agent's own conversation id and where its
/// transcript is, never any text. Written by the managed hooks (`notify`), whose input both Claude
/// Code and Codex give `session_id`; the phone only ever names the managed session, never this id.
struct ConversationRecord: Codable, Equatable {
    var v = 1
    let agent: String
    let conversation: String
    var path: String? = nil

    static let agents: Set<String> = ["claude", "codex", "kimi", "minimax"]
    /// The agents' ids are UUIDs (Claude v4, Codex v7), `session_<UUID>` (Kimi Code) or `mvs_` and
    /// 32 hexadecimal digits (MiniMax Code). Nothing else becomes an argument.
    static func validID(_ id: String, agent: String) -> Bool {
        switch agent {
        case "claude", "codex": return validUUIDText(id)
        case "kimi": return KimiFiles.validID(id)
        case "minimax": return MiniMaxFiles.validID(id)
        default: return false
        }
    }
    static func validUUIDText(_ id: String) -> Bool {
        id.range(of: #"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z"#, options: .regularExpression) != nil
    }
    var valid: Bool {
        v == 1 && Self.validID(conversation, agent: agent)
            && (path.map { $0.hasPrefix("/") && $0.utf8.count < 1024 } ?? true)
    }
    /// Constants plus the stored id. Codex: root options stay in front of its `resume` command.
    var arguments: [String] {
        switch agent {
        case "claude": return ["--resume", conversation]
        case "codex": return ["resume", conversation]
        default: return ["--session", conversation]
        }
    }
    /// Claude Code writes its transcript with the first message: before that there is nothing to
    /// go on with, and `--resume` would only fail. Codex moves its rollouts itself: not checked.
    var available: Bool { agent == "codex" || path.map { access($0, R_OK) == 0 } ?? true }
}

struct ConversationStore {
    let paths: Paths
    var directory: String { paths.state + "/conversations" }
    private func file(_ id: String) -> String { directory + "/" + id + ".json" }

    private func load(_ path: String, limit: Int = 4096) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size > 0, info.st_size <= limit else { return nil }
        var bytes = [UInt8](repeating: 0, count: limit)
        let count = Darwin.read(fd, &bytes, bytes.count)
        return count > 0 ? Data(bytes[..<count]) : nil
    }
    private func stored(_ id: String) -> ConversationRecord? {
        guard let data = load(file(id)), let value = try? decoder().decode(ConversationRecord.self, from: data), value.valid else { return nil }
        return value
    }
    private static func written(_ path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    }
    /// The transcript the helper saw this session's own agent process hold (TranscriptLocation):
    /// its file name carries the id.
    private func observed(_ session: SessionRecord) -> ConversationRecord? {
        guard let data = load(cache(session.id), limit: 65536), let pid = Int32(exactly: session.panePid),
              let found = try? JSONDecoder().decode(TranscriptLocation.self, from: data), found.agent == session.agent,
              found.valid(home: paths.home, root: pid, exited: true) else { return nil }
        return Self.record(found)
    }
    static func record(_ found: TranscriptLocation) -> ConversationRecord? {
        if let id = found.agent == "kimi" ? KimiFiles.conversation(path: found.path) : found.agent == "minimax" ? MiniMaxFiles.conversation(path: found.path) : nil {
            return ConversationRecord(agent: found.agent, conversation: id, path: found.path)
        }
        let name = ((found.path as NSString).lastPathComponent as NSString).deletingPathExtension
        let value = ConversationRecord(agent: found.agent, conversation: String(name.suffix(36)).lowercased(), path: found.path)
        return value.valid ? value : nil
    }
    /// The conversation the session's hooks named last.
    func noted(_ session: SessionRecord) -> String? { stored(session.id).flatMap { $0.agent == session.agent ? $0.conversation : nil } }
    private func cache(_ id: String) -> String { paths.state + "/transcripts/" + id + ".json" }
    func known(_ id: String) -> Bool { access(file(id), F_OK) == 0 || access(cache(id), F_OK) == 0 }
    /// Which conversation this session held last. Two witnesses: the hooks' note (rewritten at every
    /// prompt) and the transcript seen open in its process (rewritten when that changes). Codex
    /// switches conversations without a hook, so where they differ the later one counts, and two
    /// that cannot be told apart count for nothing.
    func read(_ session: SessionRecord) -> ConversationRecord? {
        let note = stored(session.id).flatMap { $0.agent == session.agent ? $0 : nil }, seen = observed(session)
        guard let note, let seen else { return note ?? seen }
        if note.conversation == seen.conversation { return note.path == nil ? seen : note }
        // MiniMax Code's process never shows a switch: its hooks do, at once.
        if session.agent == "minimax" { return note }
        guard let noted = Self.written(file(session.id)), let at = Self.written(cache(session.id)),
              abs(noted.timeIntervalSince(at)) >= 1 else { return nil }
        return noted > at ? note : seen
    }
    /// The agents name the conversation they leave as they exit ("codex resume <id>", "claude --resume
    /// <id>"): the last word where the terminal still shows it. Only an id the helper already knew for
    /// this session is taken from the screen; another one means the record is out of date: nil.
    func read(_ session: SessionRecord, lastScreen: String) -> ConversationRecord? {
        guard let latest = read(session) else { return nil }
        guard let named = Self.namedAtExit(lastScreen), named != latest.conversation else { return latest }
        return [stored(session.id), observed(session)].compactMap { $0 }.first { $0.agent == session.agent && $0.conversation == named }
    }
    static func namedAtExit(_ screen: String) -> String? {
        let tail = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(12).joined(separator: " ")
        let pattern = #"(?:codex resume|claude (?:--resume|-r)) +[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#
        var found: String?, rest = tail[...]
        while let r = rest.range(of: pattern, options: .regularExpression) { found = String(rest[r].suffix(36)); rest = rest[r.upperBound...] }
        return found
    }
    func save(_ id: String, _ value: ConversationRecord) {
        guard validUUID(id), value.valid else { return }
        // Unchanged: only its time moves (`read` compares it with the transcript seen open).
        if stored(id) == value { _ = utimes(file(id), nil); return }
        guard let data = try? encoder().encode(value) else { return }
        try? makeDir(directory)
        try? atomicWrite(data, to: file(id))
    }
    func remove(_ id: String) { if validUUID(id) { _ = unlink(file(id)) } }
    /// From a managed hook of the main conversation; a rewrite only when the conversation changed.
    func note(id: String, agent: String, payload: [String: Any]) {
        guard let conversation = (payload["session_id"] as? String)?.lowercased() else { return }
        // Kimi Code names its record only at the end of a turn, MiniMax Code a temporary copy of it.
        if agent == "kimi" || agent == "minimax" {
            let known = stored(id).flatMap { $0.agent == agent && $0.conversation == conversation ? $0.path : nil }
            // MiniMax Code tells a hook its data folder, where hooks.json is (measured).
            let own = agent == "minimax" ? ProcessInfo.processInfo.environment["MINIMAX_HOOKS_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } : nil
            let config = own ?? TranscriptLocation.configDir(agent: agent, pid: getppid(), home: paths.home)
            return save(id, ConversationRecord(agent: agent, conversation: conversation, path: known
                ?? (agent == "kimi" ? KimiFiles.locate(conversation, config: config) : MiniMaxFiles.locate(conversation, config: config))))
        }
        save(id, ConversationRecord(agent: agent, conversation: conversation, path: payload["transcript_path"] as? String))
    }
}

/// 「完全放行」 (helper 0.28.0, feature `access_full`; docs/SECURITY.md): the phone sends an enum,
/// the helper turns it into these constants. Nothing the phone sends ever becomes an argument.
/// Flags as Claude Code 2.1.358 and Codex 0.180.0 document them.
public enum AgentAccess {
    public static func fullArguments(_ agent: String) -> [String]? {
        switch agent {
        case "claude": return ["--permission-mode", "bypassPermissions"]
        case "codex": return ["--sandbox", "danger-full-access", "--ask-for-approval", "never"]
        default: return nil
        }
    }
}

/// What a session was started with and what it continues, one file per session: helpers before
/// 0.28.0 rewrite sessions.json without the fields they do not know.
struct LaunchRecord: Codable, Equatable {
    var v = 1
    /// "full": 「完全放行」.
    var access: String? = nil
    /// The agent's own sign-in command runs in it, not the agent.
    var login: Bool? = nil
    /// The managed sessions this one continues, the latest first.
    var resumes: [String]? = nil
    /// There is more, or there may be, that could not be read: nobody takes what is not named for ended.
    var incomplete: Bool? = nil
    static let plain = LaunchRecord()
    /// How far back `resumes` goes: a phone that was away for more would take an older one for gone.
    static let maxResumes = 1000
}
struct LaunchStore {
    let paths: Paths
    var directory: String { paths.state + "/launch" }
    private func file(_ id: String) -> String { directory + "/" + id + ".json" }
    /// nil: nothing recorded (an ordinary session, or an older helper's).
    func read(_ id: String) -> LaunchRecord? {
        guard validUUID(id) else { return nil }
        var info = stat()
        if lstat(file(id), &info) != 0, errno == ENOENT { return nil }
        guard let data = FileManager.default.contents(atPath: file(id)), data.count <= 1 << 17,
              let value = try? decoder().decode(LaunchRecord.self, from: data) else { return LaunchRecord(incomplete: true) }
        return value
    }
    /// Before the agent starts, and it must succeed: a session with full access always says so.
    func save(_ id: String, _ value: LaunchRecord) throws {
        guard value != .plain else { return }
        try makeDir(directory)
        try atomicWrite(encoder().encode(value), to: file(id))
    }
    func remove(_ id: String) { if validUUID(id) { _ = unlink(file(id)) } }
}

extension HostService {
    /// Held from before the checks until the replacement is registered, so two phones cannot both
    /// open one conversation, whichever of its sessions they ask for.
    struct Resume { let old: SessionRecord; let conversation: ConversationRecord; let lock: Int32
        func release() { _ = flock(lock, LOCK_UN); _ = close(lock) }
    }
    static let resumeUnavailable = HostError("resume_unavailable", "没有找到这个会话的对话记录，无法继续；可以在同一个文件夹新建会话")
    func beginResume(_ id: String, agent: String) throws -> Resume {
        let conversations = ConversationStore(paths: paths)
        func ended(_ store: Store, _ panes: [String: Pane]) throws -> (SessionRecord, ConversationRecord) {
            guard let old = store.sessions.first(where: { $0.id == id }) else { throw HostError("session_not_found", "会话不存在") }
            guard old.agent == agent else { throw HostError("bad_request", "要继续的会话不是这个工具") }
            guard !creating(old), panes[old.tmuxName]?.hasLivePanes != true else {
                throw HostError("session_running", "这个会话还在运行，直接打开即可")
            }
            var screen = ""
            if let pane = panes[old.tmuxName] { screen = try tmux.screen(pane) }
            guard let conversation = conversations.read(old, lastScreen: screen), conversation.available else { throw Self.resumeUnavailable }
            return (old, conversation)
        }
        let (_, first) = try ended(try state.locked { $0 }, try tmux.panes())
        let directory = paths.state + "/resuming"
        try makeDir(directory)
        // One file per conversation, kept: removing it would let a waiter lock a file nobody else sees.
        let fd = open(directory + "/" + agent + "-" + first.conversation + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw HostError("internal", "无法创建会话锁", "host") }
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw HostError("resume_busy", "这个会话正在继续，请稍候刷新列表") }
            let store = try state.locked { $0 }, panes = try tmux.panes()
            let (old, conversation) = try ended(store, panes)
            guard conversation == first else { throw HostError("resume_busy", "这个会话正在继续，请稍候刷新列表") }
            if let open = store.sessions.first(where: { other in
                other.id != id && other.agent == agent && (creating(other) || tmux.livePane(other, panes)?.dead == false)
                    && conversations.read(other)?.conversation == conversation.conversation
            }) { throw HostError("conversation_open", "这段对话已经在会话 \(display(open.number)) 里打开") }
            return Resume(old: old, conversation: conversation, lock: fd)
        } catch { _ = flock(fd, LOCK_UN); _ = close(fd); throw error }
    }
    /// The agent refuses a conversation by exiting: a replacement counts once it holds the
    /// conversation, or is still alive after a while (an agent that does not show what it holds).
    func confirmResumed(_ s: SessionRecord, _ conversation: ConversationRecord) throws {
        let seconds = ProcessInfo.processInfo.environment["VIBETERM_TEST_RESUME_MS"].flatMap(Double.init).map { $0 / 1000 } ?? 5
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            guard let pane = tmux.livePane(s, try tmux.panes()), !pane.dead else {
                throw HostError("resume_failed", "\(agentName(s.agent)) 没能继续这段对话，原来的会话没有改动")
            }
            if Agents.isOptional(s.agent) {
                // What its hooks named, else what its process holds. Another one: it was not gone on with.
                let named = ConversationStore(paths: paths).noted(s) ?? Int32(exactly: pane.pid).flatMap {
                    TranscriptLocation.find(home: paths.home, root: $0, agent: s.agent, noted: nil).flatMap(ConversationStore.record)?.conversation
                }
                if named == conversation.conversation { return }
                if let named { ConversationStore(paths: paths).save(s.id, ConversationRecord(agent: s.agent, conversation: named, path: nil)) }
                if named != nil { throw HostError("resume_failed", "\(agentName(s.agent)) 没能继续这段对话，原来的会话没有改动") }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= deadline {
                // The login shell still starts up (or waits for an answer): the agent has not seen it.
                let launch = agentLaunchCommand(agent: s.agent, login: false)
                guard Reaper.arguments(Int32(exactly: pane.pid) ?? 0)?.contains(where: { $0.hasSuffix(launch) }) == true else { return }
                guard now < deadline + 8 else { throw HostError("resume_failed", "\(agentName(s.agent)) 没能继续这段对话，原来的会话没有改动") }
            }
            if !Agents.isOptional(s.agent), let pid = Int32(exactly: pane.pid), let found = TranscriptLocation.find(home: paths.home, root: pid),
               found.agent == s.agent, (found.path as NSString).lastPathComponent.hasSuffix(conversation.conversation + ".jsonl") { return }
            usleep(250_000)
        }
    }
    private func agentName(_ agent: String) -> String { Agents.name(agent) }
    /// The session a new one took over from goes, unless something runs in it again.
    func retireResumed(_ old: SessionRecord) {
        guard (try? tmux.killIfDead(old)) == true,
              (try? state.locked { store in store.sessions.removeAll(where: { $0.id == old.id }) }) != nil else { return }
        forgetFiles(old.id)
        ActivityStore(paths: paths).retire(old.id)
        BriefStore(paths: paths).remove(old.id)
    }
    /// The files kept for a session besides its record.
    func forgetFiles(_ id: String) {
        try? FileManager.default.removeItem(atPath: paths.state + "/transcripts/" + id + ".json")
        try? FileManager.default.removeItem(atPath: paths.state + "/transcripts/" + id + ".context.json")
        ConversationStore(paths: paths).remove(id)
        LaunchStore(paths: paths).remove(id)
    }
}
