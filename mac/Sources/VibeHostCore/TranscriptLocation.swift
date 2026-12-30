import Darwin
import Foundation

/// Native process identity avoids launching ps on each RPC. The microsecond start time and
/// ancestor chain distinguish reused PIDs and children that no longer belong to this pane.
struct TranscriptProcess: Codable, Equatable {
    let pid: Int32
    let parent: UInt32
    let seconds: UInt64
    let microseconds: UInt64
    let name: String

    static func read(_ pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else { return nil }
        let name = withUnsafeBytes(of: &info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return Self(pid: pid, parent: info.pbi_ppid, seconds: info.pbi_start_tvsec,
                    microseconds: info.pbi_start_tvusec, name: name)
    }

    static func chain(from pid: Int32, to root: Int32) -> [Self]? {
        var chain: [Self] = [], next = pid
        while chain.count < 64, let process = read(next), !chain.contains(where: { $0.pid == next }) {
            chain.append(process)
            if next == root { return chain.reversed() }
            guard let parent = Int32(exactly: process.parent), parent > 0 else { return nil }
            next = parent
        }
        return nil
    }
}

struct TranscriptStamp: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    static func read(_ path: String) -> Self? {
        var value = stat()
        guard stat(path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Self(device: value.st_dev, inode: value.st_ino, size: value.st_size,
                    modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanos: value.st_mtimespec.tv_nsec,
                    changedSeconds: value.st_ctimespec.tv_sec, changedNanos: value.st_ctimespec.tv_nsec)
    }
    var tag: String { "\(device)-\(inode)-\(size)-\(modifiedSeconds).\(modifiedNanos)-\(changedSeconds).\(changedNanos)" }
}

struct TranscriptLocation: Codable {
    let version: Int
    let path: String
    let agent: String
    let processes: [TranscriptProcess]
    let statusStamp: TranscriptStamp?
    let descriptor: Int32?
    /// The agent's own configuration folder, as its process was started with it (0.11.4):
    /// `CLAUDE_CONFIG_DIR` / `CODEX_HOME` from the agent process's environment (what the session's
    /// login shell gave it), else `~/.claude` / `~/.codex`. nil (caches from 0.11.3): the default.
    var configDir: String? = nil

    static func defaultConfigDir(agent: String, home: String) -> String {
        switch agent {
        case "claude": return home + "/.claude"
        case "agy": return home + "/.gemini/antigravity-cli"
        case "kimi": return home + "/.kimi-code"
        case "minimax": return home + "/.minimax"
        default: return home + "/.codex"
        }
    }
    /// Read from the process itself (KERN_PROCARGS2), not from the helper's environment: the agent
    /// runs under the user's login shell, which may set either variable. A relative or empty value
    /// is not what the agent resolved: the default.
    static func configDir(agent: String, pid: Int32, home: String) -> String {
        // Antigravity CLI has no documented override of its folder: always the default.
        guard agent != "agy" else { return defaultConfigDir(agent: agent, home: home) }
        let key = (agent == "claude" ? "CLAUDE_CONFIG_DIR" : agent == "kimi" ? "KIMI_CODE_HOME"
                   : agent == "minimax" ? "MINIMAX_DATA_DIR" : "CODEX_HOME") + "="
        if let entry = Reaper.environment(pid)?.first(where: { $0.hasPrefix(key) }) {
            let value = String(entry.dropFirst(key.count))
            if value.hasPrefix("/"), value.utf8.count < 1024 { return URL(fileURLWithPath: value).standardizedFileURL.path }
        }
        return defaultConfigDir(agent: agent, home: home)
    }

    private static func codexPath(pid: Int32, descriptor: Int32) -> String? {
        var info = vnode_fdinfowithpath()
        guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else { return nil }
        return withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    private static func isCodexPath(_ path: String, config: String) -> Bool {
        guard let canonical = realpath(config + "/sessions", nil) else { return false }
        defer { free(canonical) }
        let root = String(cString: canonical) + "/"
        return path.hasPrefix(root) && (path as NSString).lastPathComponent.hasPrefix("rollout-") && path.hasSuffix(".jsonl")
    }
    /// Antigravity CLI (agy, 1.x; measured by open-source integrations on 1.1–1.5) holds an flock on
    /// `<home>/presence/<conversationId>.lock` for the life of a conversation, with the descriptor
    /// open: the one pid → conversation map it leaves. The conversation lives in
    /// `<home>/brain/<id>/.system_generated/logs/transcript_full.jsonl` (the compact
    /// `transcript.jsonl` beside it truncates long fields and re-quotes tool arguments).
    static func agyConversation(lockPath path: String, home config: String) -> String? {
        guard let canonical = realpath(config + "/presence", nil) else { return nil }
        defer { free(canonical) }
        let root = String(cString: canonical) + "/"
        guard path.hasPrefix(root), path.hasSuffix(".lock") else { return nil }
        let name = String(path.dropFirst(root.count).dropLast(".lock".count))
        return validUUID(name) ? name.lowercased() : nil
    }
    /// The transcript file of one agy conversation that exists now: the full one, else the compact one.
    static func agyTranscript(config: String, conversation: String) -> String? {
        let logs = config + "/brain/" + conversation + "/.system_generated/logs/"
        return ["transcript_full.jsonl", "transcript.jsonl"].map { logs + $0 }.first { TranscriptStamp.read($0) != nil }
    }
    static func agyConversation(transcript path: String, config: String) -> String? {
        let brain = config + "/brain/"
        guard path.hasPrefix(brain), path.hasSuffix(".jsonl") else { return nil }
        let parts = path.dropFirst(brain.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[1] == ".system_generated", parts[2] == "logs",
              ["transcript_full.jsonl", "transcript.jsonl"].contains(String(parts[3])), validUUID(String(parts[0])) else { return nil }
        return String(parts[0]).lowercased()
    }
    func valid(home: String, root: Int32, exited: Bool = false) -> Bool {
        guard version == 1, processes.first?.pid == root, !processes.isEmpty,
              (exited || processes.allSatisfy({ TranscriptProcess.read($0.pid) == $0 })), let pid = processes.last?.pid else { return false }
        let config = configDir ?? Self.defaultConfigDir(agent: agent, home: home)
        guard config.hasPrefix("/") else { return false }
        if agent == "claude" {
            return path.hasPrefix(config + "/projects/") && path.hasSuffix(".jsonl") && statusStamp != nil
                && (exited || TranscriptStamp.read(config + "/sessions/\(pid).json") == statusStamp)
        }
        if agent == "agy" {
            guard let conversation = Self.agyConversation(transcript: path, config: config) else { return false }
            // The full file appears after the compact one may already be cached: prefer it.
            if !path.hasSuffix("/transcript_full.jsonl"), Self.agyTranscript(config: config, conversation: conversation) != path { return false }
            return exited || descriptor.map { fd in
                Self.codexPath(pid: pid, descriptor: fd).flatMap { Self.agyConversation(lockPath: $0, home: config) } == conversation
            } == true
        }
        if agent == "kimi" {
            guard path.hasPrefix(config + "/sessions/"), KimiFiles.conversation(path: path) != nil else { return false }
            let directory = String(path.dropLast("/agents/main/wire.jsonl".count))
            return exited || KimiFiles.holds(directory, pid: pid)
        }
        // Whether it is still the conversation on screen, its hooks say (HostService.transcriptLocation).
        if agent == "minimax" { return path.hasPrefix(config + "/v2/sessions/") && MiniMaxFiles.conversation(path: path) != nil }
        return agent == "codex" && Self.isCodexPath(path, config: config)
            && (exited || descriptor.map { Self.codexPath(pid: pid, descriptor: $0) == path } == true)
    }

    /// Kimi Code and MiniMax Code (0.33.0), looked for only in their own sessions. `noted`: the
    /// conversation the session's hooks named last; MiniMax Code's process shows its first at most.
    static func find(home: String, root: Int32, agent: String, noted: String?) -> Self? {
        for pid in Transcript.processTree(root) {
            guard let chain = TranscriptProcess.chain(from: pid, to: root) else { continue }
            if agent == "kimi" {
                let config = configDir(agent: agent, pid: pid, home: home)
                guard let file = KimiFiles.open(pid: pid, config: config, noted: noted) else { continue }
                return Self(version: 1, path: file, agent: agent, processes: chain, statusStamp: nil, descriptor: nil, configDir: config)
            }
            let files = openFiles(pid), log = files.compactMap(MiniMaxFiles.opened).last
            guard let config = log?.config ?? files.lazy.compactMap(MiniMaxFiles.dataFolder).first,
                  // Named by a hook: that one or none, never the one the program began with.
                  let id = noted ?? log?.conversation, let file = MiniMaxFiles.locate(id, config: config),
                  TranscriptStamp.read(file) != nil else { continue }
            return Self(version: 1, path: file, agent: agent, processes: chain, statusStamp: nil, descriptor: nil, configDir: config)
        }
        return nil
    }
    private static func openFiles(_ pid: Int32) -> [String] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0, bytes < 4 * 1024 * 1024 else { return [] }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride + 32)
        let count = descriptors.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        return descriptors.prefix(Int(count) / MemoryLayout<proc_fdinfo>.stride).filter { $0.proc_fdtype == PROX_FDTYPE_VNODE }
            .compactMap { codexPath(pid: pid, descriptor: $0.proc_fd) }
    }

    static func find(home: String, root: Int32) -> Self? {
        let pids = Transcript.processTree(root)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        for pid in pids {
            let config = configDir(agent: "claude", pid: pid, home: home)
            let status = config + "/sessions/\(pid).json"
            guard let stamp = TranscriptStamp.read(status), stamp.size <= 64 * 1024,
                  let chain = TranscriptProcess.chain(from: pid, to: root), let process = chain.last,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: status)),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = info["sessionId"] as? String, validUUID(id) else { continue }
            if let recorded = info["procStart"] {
                guard let text = recorded as? String, let date = formatter.date(from: text),
                      abs(date.timeIntervalSince1970 - Double(process.seconds)) < 1 else { continue }
            }
            guard TranscriptStamp.read(status) == stamp else { continue }
            let projects = config + "/projects"
            let dirs = (try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? []
            let files = dirs.map { "\(projects)/\($0)/\(id.lowercased()).jsonl" }.filter { TranscriptStamp.read($0) != nil }
            if let file = files.max(by: { Transcript.modified($0) < Transcript.modified($1) }) {
                return Self(version: 1, path: file, agent: "claude", processes: chain, statusStamp: stamp, descriptor: nil, configDir: config)
            }
        }
        // Codex keeps its rollout open. On a warm lookup validate only its cached fd; a cold
        // lookup enumerates vnode fds directly, without one lsof subprocess per descendant.
        for pid in pids {
            guard let chain = TranscriptProcess.chain(from: pid, to: root) else { continue }
            let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard bytes > 0, bytes < 4 * 1024 * 1024 else { continue }
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride + 32)
            let count = descriptors.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
            guard count > 0 else { continue }
            var config: String?   // read once a vnode is open, not for every descendant
            let agyHome = defaultConfigDir(agent: "agy", home: home)
            for fd in descriptors.prefix(Int(count) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
                guard let path = codexPath(pid: pid, descriptor: fd.proc_fd) else { continue }
                // agy: the first presence lock is the conversation the pane's agy opened first (its
                // subagents run as conversations of their own). No transcript yet: nothing said yet.
                if path.hasSuffix(".lock"), let conversation = agyConversation(lockPath: path, home: agyHome) {
                    guard let file = agyTranscript(config: agyHome, conversation: conversation) else { return nil }
                    return Self(version: 1, path: file, agent: "agy", processes: chain, statusStamp: nil, descriptor: fd.proc_fd, configDir: agyHome)
                }
                guard path.hasSuffix(".jsonl") else { continue }
                if config == nil { config = configDir(agent: "codex", pid: pid, home: home) }
                if let config, isCodexPath(path, config: config) {
                    return Self(version: 1, path: path, agent: "codex", processes: chain, statusStamp: nil, descriptor: fd.proc_fd, configDir: config)
                }
            }
        }
        return nil
    }
}

extension HostService {
    func transcriptLocation(_ session: SessionRecord, pid: Int32, exited: Bool) throws -> TranscriptLocation {
        let noted = ["kimi", "minimax"].contains(session.agent) ? ConversationStore(paths: paths).noted(session) : nil
        let directory = paths.state + "/transcripts"
        let cache = directory + "/" + session.id + ".json"
        if let stamp = TranscriptStamp.read(cache), stamp.size < 64 * 1024,
           let data = try? Data(contentsOf: URL(fileURLWithPath: cache)),
           let cached = try? JSONDecoder().decode(TranscriptLocation.self, from: data),
           session.agent != "minimax" || noted == nil || MiniMaxFiles.conversation(path: cached.path) == noted,
           // tmux 3.8 has no pid any more for an ended pane.
           cached.valid(home: paths.home, root: exited && pid <= 0 ? cached.processes.first?.pid ?? 0 : pid, exited: exited), TranscriptStamp.read(cached.path) != nil { return cached }
        let own = ["kimi", "minimax"].contains(session.agent)
        guard !exited, let found = own ? TranscriptLocation.find(home: paths.home, root: pid, agent: session.agent, noted: noted)
                                       : TranscriptLocation.find(home: paths.home, root: pid) else {
            if !exited { try? FileManager.default.removeItem(atPath: cache) }   // else what is known of it stays
            throw HostError("transcript_unavailable", "没有找到这个会话的对话记录（可能还没开始对话，或运行的不是 Claude Code / Codex）")
        }
        // A cache is optional, atomic, and contains paths/identities only, never transcript text.
        if found.valid(home: paths.home, root: pid) {
            try? makeDir(directory)
            if let data = try? JSONEncoder().encode(found) { try? atomicWrite(data, to: cache) }
        }
        return found
    }
}
