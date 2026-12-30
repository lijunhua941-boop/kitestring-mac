import Darwin
import Foundation

/// A disposable, content-free snapshot. Never encode an agent's input object.
struct ActivityRecord: Codable {
    let v: Int
    let sessionId: String
    let agent: String
    let activity: String
    let reason: String
    let source: String
    let at: String
    let seq: Int
    /// A waiting snapshot only (0.16.6): the seq its waiting episode began at, so push-send can tell
    /// a second hook of the same dialog (same episode) from a new dialog (a new one). Absent
    /// otherwise, and in snapshots written before 0.16.6.
    var episode: Int? = nil
    /// When the turn this snapshot belongs to began (0.18.0): the prompt's time, carried through
    /// its tool calls and dialogs to its Stop. A "done" alert goes out only for a turn that ran
    /// long enough (`Push.doneMinimumSeconds`). Absent in snapshots written before 0.18.0.
    var since: String? = nil

    static func mapping(agent: String, event: String, notification: String?) -> (String, String, String)? {
        guard Agents.hooked.contains(agent) else { return nil }
        let source = agent + ":" + event
        switch event {
        case "UserPromptSubmit": return ("working", "prompt", source)
        case "PostToolUse": return ("working", "tool", source)
        case "Stop": return ("done", "stop", source)
        // Fired when the permission dialog opens (Claude's Notification comes ~6 s later).
        case "PermissionRequest": return ("waiting", "permission", source)
        case "Notification" where agent == "claude":
            switch notification {
            case "permission_prompt": return ("waiting", "permission", source + ":permission_prompt")
            case "elicitation_dialog", "elicitation_url_dialog": return ("waiting", "question", source + ":" + notification!)
            // In particular, idle_prompt must never turn a completed turn back into waiting.
            default: return nil
            }
        // Codex has no notification hook: its question dialog (`request_user_input`) opens with
        // that tool's PreToolUse (the qualifier is the tool's name). Any other tool: nothing.
        case "PreToolUse" where agent == "codex" && notification == "request_user_input":
            return ("waiting", "question", source + ":request_user_input")
        // These end a Claude turn without a successful answer. Keep the new
        // sequence for scheduled input. No done push, summary or API error body.
        case "StopFailure" where agent == "claude":
            return notification == "rate_limit" ? ("stopped", "rate_limit", source + ":rate_limit") : ("stopped", "error", source)
        case "Interrupt" where agent == "claude": return ("stopped", "interrupt", source)
        // Kimi Code (0.33.0): an answered approval goes on at once, a failed turn is over too.
        case "PermissionResult" where agent == "kimi": return ("working", "tool", source)
        case "StopFailure" where agent == "kimi": return ("done", "stop", source)
        case "PreToolUse" where agent == "kimi" && notification == "AskUserQuestion",
             "PreToolUse" where agent == "minimax" && notification == "ask_user":
            return ("waiting", "question", source + ":" + notification!)
        default: return nil
        }
    }

    var valid: Bool {
        guard v == 1, validUUID(sessionId), sessionId == sessionId.lowercased(), seq > 0,
              Self.date(at) != nil else { return false }
        if let episode, activity != "waiting" || !(1...seq).contains(episode) { return false }
        let parts = source.split(separator: ":").map(String.init)
        guard (2...3).contains(parts.count), parts[0] == agent,
              let mapped = Self.mapping(agent: agent, event: parts[1], notification: parts.count == 3 ? parts[2] : nil)
        else { return false }
        return mapped == (activity, reason, source)
    }

    static func date(_ string: String) -> Date? {
        // Cache writes include fractions; sessions.json predates them.
        (try? Date(string, strategy: .iso8601)) ??
            (try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

struct ActivityStore {
    let paths: Paths

    /// Open directories by descriptor, refusing symlinks for the status cache itself.
    private func directory(create: Bool) -> Int32? {
        if create {
            // Respect an intentionally read-only cache instead of chmod-ing it writable.
            var existing = stat()
            if lstat(paths.state, &existing) == 0,
               existing.st_mode & S_IFMT != S_IFDIR || access(paths.state, W_OK) != 0 { return nil }
            try? makeDir(paths.state)
        }
        let root = open(paths.state, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return nil }
        defer { close(root) }
        if create { _ = mkdirat(root, "status", 0o700) }
        let fd = openat(root, "status", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        if create, faccessat(root, "status", W_OK, 0) != 0 || fchmod(fd, 0o700) != 0 { close(fd); return nil }
        return fd
    }

    private func read(_ id: String, directory: Int32) -> ActivityRecord? {
        let fd = openat(directory, id + ".json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= 4096 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4097)
        let count = Darwin.read(fd, &bytes, bytes.count)
        guard count > 0, count <= 4096,
              let value = try? decoder().decode(ActivityRecord.self, from: Data(bytes[..<count])),
              value.valid, value.sessionId == id else { return nil }
        return value
    }

    func current(_ session: SessionRecord, pane: Pane) -> ActivityRecord? {
        guard !pane.dead, let directory = directory(create: false) else { return nil }
        defer { close(directory) }
        guard let record = read(session.id, directory: directory), record.agent == session.agent,
              let at = ActivityRecord.date(record.at), let created = ActivityRecord.date(session.createdAt),
              at >= created, let pid = Int32(exactly: pane.pid), let process = Reaper.identity(pid),
              at.timeIntervalSince1970 >= Double(process.start) + Double(process.micro) / 1_000_000
        else { return nil }
        return record
    }

    /// Lock files persist: unlinking a flock inode allows two independent writers. One byte
    /// marks a retired UUID, so hooks already in flight cannot resurrect a closed session.
    private func lock(_ id: String, directory: Int32, wait: Bool = false) -> Int32? {
        let fd = openat(directory, id + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              fchmod(fd, 0o600) == 0 else { close(fd); return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + (wait ? 0.1 : 0)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard wait, errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < deadline else { close(fd); return nil }
            usleep(1_000)
        }
        return fd
    }

    /// The snapshot that was there before, the new seq and, for a waiting snapshot, the seq its
    /// waiting episode began at (lock-screen alerts, 0.16.6: `episode == seq` is a new one); nil
    /// when nothing was published.
    @discardableResult
    func publish(id: String, agent: String, mapping: (String, String, String)) -> (prior: ActivityRecord?, seq: Int, episode: Int?)? {
        guard let directory = directory(create: true) else { return nil }
        defer { close(directory) }
        guard let fd = lock(id, directory: directory) else { return nil }
        defer { close(fd) }
        // Keep the counter in the persistent lock inode too: a corrupt or removed JSON
        // snapshot must not reuse a seq already consumed by a future notification sender.
        var counter = [UInt8](repeating: 0, count: 10)
        let count = pread(fd, &counter, counter.count, 0)
        guard count == 0 || (count == 9 && counter[0] == 0) else { return nil }
        let stored = counter[1...8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let storedValue = Int(exactly: stored) else { return nil }
        let prior = read(id, directory: directory)
        let previous = max(storedValue, prior?.seq ?? 0)
        guard previous < Int.max else { return nil }
        let now = Date(), seq = previous + 1
        let episode: Int? = mapping.0 != "waiting" ? nil
            : Push.isNewEpisode(prior: prior, source: mapping.2, now: now,
                                ended: { PushRegistry(paths: paths).endedEpisode(id) }) ? seq : (prior?.episode ?? prior?.seq)
        let stamp = now.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        // A prompt starts a turn; the turn's later events keep its start; anything after a done
        // (or with no snapshot) starts counting now.
        let inTurn = prior.map { $0.activity == "working" || $0.activity == "waiting" } ?? false
        let since = mapping.1 == "prompt" || !inTurn ? stamp : (prior?.since ?? prior?.at ?? stamp)
        let record = ActivityRecord(v: 1, sessionId: id, agent: agent,
            activity: mapping.0, reason: mapping.1, source: mapping.2,
            at: stamp, seq: seq, episode: episode, since: since)
        guard let data = try? encoder().encode(record) else { return nil }
        let temp = id + ".tmp-" + uuid()
        let out = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return nil }
        defer { close(out); unlinkat(directory, temp, 0) }
        guard fchmod(out, 0o600) == 0 else { return nil }
        do { try writeAll(data, to: out) { _ in HostError("internal", "") } }
        catch { return nil }
        let next = UInt64(previous + 1)
        let saved: [UInt8] = [0] + (0..<8).map { UInt8(truncatingIfNeeded: next >> (56 - $0 * 8)) }
        guard saved.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == saved.count else { return nil }
        // Disposable cache: atomic visibility without an fsync stall on the agent's path.
        _ = renameat(directory, temp, directory, id + ".json")
        return (prior, seq, episode)
    }

    /// The current snapshot, read without the lock (push-send, 0.16.6).
    func snapshot(_ id: String) -> ActivityRecord? {
        guard let directory = directory(create: false) else { return nil }
        defer { close(directory) }
        return read(id, directory: directory)
    }

    func retire(_ id: String, wait: Bool = false) {
        guard validUUID(id), let directory = directory(create: true) else { return }
        defer { close(directory) }
        guard let fd = lock(id, directory: directory, wait: wait) else { return }
        defer { close(fd) }
        var marker: UInt8 = 1
        guard pwrite(fd, &marker, 1, 0) == 1 else { return }
        _ = unlinkat(directory, id + ".json", 0)
    }

    /// /clear or a conversation switch reuses the pane but must not retain its old "done".
    /// Keep the counter and retirement marker; subsequent hooks can still publish normally.
    func discard(_ id: String) {
        guard let directory = directory(create: false) else { return }
        defer { close(directory) }
        guard let fd = lock(id, directory: directory) else { return }
        defer { close(fd) }
        _ = unlinkat(directory, id + ".json", 0)
    }
}

enum HookNotify {
    /// Hook stdin is normally an already-written pipe. Bound both size and time so an open,
    /// incomplete pipe can never hold up an agent; no Foundation read-to-EOF / exceptions.
    private static func input() -> Data? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.025
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        let flags = fcntl(STDIN_FILENO, F_GETFL)
        guard flags >= 0, fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
        defer { _ = fcntl(STDIN_FILENO, F_SETFL, flags) }
        while ProcessInfo.processInfo.systemUptime < deadline {
            let n = read(STDIN_FILENO, &buffer, min(buffer.count, 65537 - data.count))
            if n == 0 { return data }
            if n > 0 {
                data.append(contentsOf: buffer[..<n])
                if data.count > 65536 { return nil }
            } else if errno == EAGAIN || errno == EINTR {
                var item = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP), revents: 0)
                _ = poll(&item, 1, 1)
            } else { return nil }
        }
        return nil
    }

    static func run(_ args: [String]) -> Int32 {
        if args.count == 5, args[2] == "minimax" { AgentHookFiles.restoreEnvironment() }
        guard let rawID = ProcessInfo.processInfo.environment["VIBETERM_SESSION_ID"], validUUID(rawID),
              args.count == 5, args[1] == "--agent", args[3] == "--event",
              Agents.hooked.contains(args[2]) else { return 0 }
        if Agents.isOptional(args[2]), !AgentHookFiles.belongs(agent: args[2], session: rawID.lowercased()) { return 0 }
        guard let data = input() else {
            // Identity and event come from the managed hook environment/argv, not its body.
            // A body over 64 KiB (e.g. approving a Write of a large file) or one that never
            // completes is dropped, not the event: an event that means "waiting" without reading
            // its body (PermissionRequest; subagent dialogs count too) is still published, and
            // list verifies it against the screen. Events whose meaning depends on the body
            // (subagent working/done, notification type, start source) cannot justify retaining
            // an old completion, so they clear the snapshot. Codex's PreToolUse means something only
            // with its tool's name: without it, nothing changes.
            let mapping = ActivityRecord.mapping(agent: args[2], event: args[4], notification: nil)
            if let mapping, mapping.0 == "waiting" {
                let published = ActivityStore(paths: Paths()).publish(id: rawID.lowercased(), agent: args[2], mapping: mapping)
                PushHook.waiting(id: rawID.lowercased(), agent: args[2], reason: mapping.1, tool: nil, published: published)
            } else if mapping != nil || (args[2] == "claude" && args[4] == "Notification") || args[4] == "SessionStart" {
                ActivityStore(paths: Paths()).discard(rawID.lowercased())
                // A prompt too large to read: the brief's instruction is unknown now, its summary stale.
                if args[4] == "UserPromptSubmit" { BriefHook.prompt(id: rawID.lowercased(), prompt: nil, seq: nil) }
            }
            return 0
        }
        guard var payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return 0 }
        if args[2] == "kimi" {
            // Its main conversation is agent "main"; the prompt is a list of parts.
            if payload["agent_id"] as? String == "main" { payload["agent_id"] = nil }
            if payload["prompt"] is [Any] { payload["prompt"] = Transcript.partsText(payload["prompt"]) }
            if let reply = payload["response_text"] { payload["last_assistant_message"] = reply }
        }
        let subagent = (payload["agent_id"] as? String).map { !$0.isEmpty } ?? false
        // 0.28.0: which conversation this session holds, for 「继续这个会话」.
        if !subagent, ["SessionStart", "UserPromptSubmit", "Stop"].contains(args[4]) {
            ConversationStore(paths: Paths()).note(id: rawID.lowercased(), agent: args[2], payload: payload)
        }
        if args[4] == "SessionStart" {
            // Compaction continues the same turn: preserve its state. Unknown sources do too.
            // Codex (0.163, measured) sends startup (also after /new), resume, clear and fork;
            // its compaction fires PreCompact/PostCompact instead, which are not subscribed.
            if !subagent, let source = payload["source"] as? String,
               ["startup", "resume", "clear", "fork"].contains(source) {
                ActivityStore(paths: Paths()).discard(rawID.lowercased())
                BriefHook.cleared(id: rawID.lowercased())
                // 0.30.0: which Mac this is, in the owner's words; 0.31.0: which project. The hook's only output ever.
                if ["claude", "codex"].contains(args[2]), let text = Machines.hookOutput(Paths(), cwd: payload["cwd"] as? String) { print(text); fflush(stdout) }
            }
            return 0
        }
        // The user stopped the turn: neither working nor finished.
        if args[2] == "kimi", args[4] == "Interrupt" {
            if !subagent { ActivityStore(paths: Paths()).discard(rawID.lowercased()) }
            return 0
        }
        let qualifier: Any?
        if args[2] == "claude", args[4] == "StopFailure" { qualifier = payload["error"] }
        else if args[2] != "claude", args[4] == "PreToolUse" { qualifier = payload["tool_name"] }
        else { qualifier = payload["notification_type"] }
        guard let mapping = ActivityRecord.mapping(agent: args[2], event: args[4], notification: qualifier as? String)
        else { return 0 }
        // A subagent's tool calls carry the same session identity: they must not turn the main
        // conversation's pending dialog back into "working" (its own dialogs still count).
        if mapping.0 != "waiting", subagent { return 0 }
        let published = ActivityStore(paths: Paths()).publish(id: rawID.lowercased(), agent: args[2], mapping: mapping)
        if mapping.0 == "waiting" {
            PushHook.waiting(id: rawID.lowercased(), agent: args[2], reason: mapping.1, tool: payload["tool_name"] as? String,
                             published: published, payload: payload)
        } else if mapping.0 == "done" {
            BriefHook.stopped(id: rawID.lowercased(), agent: args[2], payload: payload, published: published)
        } else if mapping.1 == "prompt", let published {
            // Session briefs (0.19.0): the instruction the user just gave (Claude and Codex both send `prompt`).
            BriefHook.prompt(id: rawID.lowercased(), prompt: payload["prompt"] as? String, seq: published.seq)
        }
        return 0
    }
}
