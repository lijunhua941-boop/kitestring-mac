import Darwin
import Foundation

/// The agents a session can run (0.33.0). Claude Code and Codex are the two every Mac is expected
/// to have; the others are offered only where they are installed, and looking for them must not
/// slow a Mac without them (a file check, no interactive shell).
struct AgentSpec {
    let id: String
    let name: String
    /// The command its installer provides.
    let binary: String
    /// Where its installers put it ("~/" is the home folder).
    let installed: [String]
    var optional: Bool { !installed.isEmpty }

    func installedPath(home: String = Paths().home) -> String? {
        installed.map { $0.hasPrefix("~/") ? home + $0.dropFirst() : $0 }.first { access($0, X_OK) == 0 }
    }
}

enum Agents {
    static let all: [AgentSpec] = [
        AgentSpec(id: "claude", name: "Claude Code", binary: "claude", installed: []),
        AgentSpec(id: "codex", name: "Codex", binary: "codex", installed: []),
        // Google Antigravity CLI (0.18.0): the official script (`~/.local/bin`) and Homebrew's cask wrapper.
        AgentSpec(id: "agy", name: "Antigravity", binary: "agy",
                  installed: ["~/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]),
        // Kimi Code (Moonshot) and MiniMax Code (0.33.0): their official installers' folders.
        AgentSpec(id: "kimi", name: "Kimi Code", binary: "kimi", installed: ["~/.kimi-code/bin/kimi"]),
        AgentSpec(id: "minimax", name: "MiniMax Code", binary: "mcode", installed: ["~/.minimax-code/bin/mcode"]),
    ]
    static let ids = all.map(\.id)
    static func spec(_ id: String) -> AgentSpec? { all.first { $0.id == id } }
    static func name(_ id: String) -> String { spec(id)?.name ?? id }
    static func isOptional(_ id: String) -> Bool { spec(id)?.optional == true }
    /// Every session that holds a conversation, i.e. all but `shell`.
    static func converses(_ id: String) -> Bool { spec(id) != nil }
    /// The agents whose hooks report what they are doing.
    static let hooked: Set<String> = ["claude", "codex", "kimi", "minimax"]
}

// MARK: Hooks of Kimi Code and MiniMax Code

/// Claude Code and Codex take their hooks as arguments of the session. These two only read them
/// from a file of the user's: only our own entries are added there, nothing else changes, and the
/// command does nothing outside a Kitestring session.
struct AgentHookFiles {
    let home: String
    var helper: String { home + "/.local/share/vibeterm/bin/vibe-host" }

    static let kimiEvents: [(event: String, matcher: String?)] = [
        ("SessionStart", nil), ("UserPromptSubmit", nil), ("PermissionRequest", nil), ("PermissionResult", nil),
        ("PreToolUse", "^AskUserQuestion$"), ("PostToolUse", nil), ("Stop", nil), ("StopFailure", nil), ("Interrupt", nil),
    ]
    static let minimaxEvents: [(event: String, matcher: String?)] = [
        ("SessionStart", nil), ("UserPromptSubmit", nil), ("PermissionRequest", nil),
        ("PreToolUse", "^ask_user$"), ("PostToolUse", nil), ("Stop", nil),
    ]

    /// MiniMax Code runs hooks without the session's variables (measured with 0.9.2): there the
    /// helper finds them itself, `restoreEnvironment`.
    func command(agent: String, event: String) -> String {
        let quoted = "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'"
        if agent == "minimax" { return "[ ! -x \(quoted) ] || \(quoted) notify --agent \(agent) --event \(event); exit 0" }
        return "[ -z \"$VIBETERM_SESSION_ID\" ] || [ ! -x \(quoted) ] || \(quoted) notify --agent \(agent) --event \(event); exit 0"
    }
    private static func marker(_ agent: String, _ event: String) -> String { "notify --agent \(agent) --event \(event); exit 0" }

    /// Before a session of `agent` starts. A failure only costs the activity display.
    func install(agent: String) {
        guard access(helper, X_OK) == 0 else { return }
        switch agent {
        case "kimi": _ = try? update(config("KIMI_CODE_HOME", "/.kimi-code") + "/config.toml", kimi)
        case "minimax": _ = try? update(config("MINIMAX_DATA_DIR", "/.minimax") + "/hooks.json", minimax)
        default: break
        }
    }
    private func config(_ key: String, _ fallback: String) -> String {
        if let value = ProcessInfo.processInfo.environment[key], value.hasPrefix("/") { return value }
        return home + fallback
    }

    /// `change` gets the file's text ("" when there is none) and returns the new one, nil for no change.
    private func update(_ file: String, _ change: (String) -> String?) throws {
        let state = Paths().state
        try makeDir(state)
        try withFileLock(state + "/agent-hooks.lock", timeout: 2) {
            var target = file, info = stat(), link = stat(), mode: mode_t = 0o600, text = ""
            if let real = realpath(file, nil) { target = String(cString: real); free(real) }
            let exists = stat(target, &info) == 0
            if exists {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= 1_048_576,
                      let data = FileManager.default.contents(atPath: target), let known = String(data: data, encoding: .utf8) else { return }
                text = known; mode = info.st_mode & 0o777
            } else {
                // A link that leads nowhere is the user's to mend.
                guard errno == ENOENT, lstat(file, &link) != 0 else { return }
                let folder = (target as NSString).deletingLastPathComponent
                if access(folder, F_OK) != 0 { try makeDir(folder) }
            }
            guard let new = change(text), new != text else { return }
            let temp = target + ".kitestring-" + uuid()
            let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            defer { _ = close(fd); _ = unlink(temp) }
            try writeAll(Data(new.utf8), to: fd) { _ in HostError("internal", "写入状态文件失败") }
            guard fchmod(fd, mode) == 0, fsync(fd) == 0 else { return }
            // The agent may have saved its own settings in between: never write over those.
            var now = stat()
            if exists {
                guard stat(target, &now) == 0, now.st_ino == info.st_ino, now.st_size == info.st_size,
                      now.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec, now.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
                      renamex_np(temp, target, UInt32(RENAME_SWAP)) == 0 else { return }
                // What was there is now under the other name: saved or closed off since? Then it goes back.
                if stat(temp, &now) != 0 || now.st_mode & 0o777 != mode || FileManager.default.contents(atPath: temp) != Data(text.utf8) {
                    _ = renamex_np(temp, target, UInt32(RENAME_SWAP))
                }
            } else { _ = renamex_np(temp, target, UInt32(RENAME_EXCL)) }
        }
    }

    /// `[[hooks]]` tables may follow anything in a TOML file, unless `hooks` is already defined
    /// some other way: then a second definition would make the whole file unreadable.
    func kimi(_ text: String) -> String? {
        let inline = #"(?m)^\s*("hooks"|'hooks'|hooks)\s*[=.]|^\s*\[\s*("hooks"|'hooks'|hooks)\s*[\].]"#
        // A quoted name with an escape in it could spell anything, `hooks` too.
        let escaped = #"(?m)^\s*\[*\s*"[^"\n]*\\"#
        guard text.range(of: inline, options: .regularExpression) == nil, text.range(of: escaped, options: .regularExpression) == nil else { return nil }
        let missing = Self.kimiEvents.filter { !text.contains(Self.marker("kimi", $0.event)) }
        guard !missing.isEmpty else { return nil }
        var out = text
        if !out.isEmpty, !out.hasSuffix("\n") { out += "\n" }
        if !out.isEmpty { out += "\n" }
        out += "# Kitestring: shows on the phone what this agent is doing. Inactive outside Kitestring sessions.\n"
        for (event, matcher) in missing {
            out += "[[hooks]]\nevent = \(pythonJSONString(event))\n"
            if let matcher { out += "matcher = \(pythonJSONString(matcher))\n" }
            // A JSON string without escaped slashes is also a TOML basic string.
            out += "command = \(pythonJSONString(command(agent: "kimi", event: event)))\ntimeout = 5\n\n"
        }
        return out
    }

    /// MiniMax Code runs the file only with `"enabled": true` at its top. A file the user has
    /// switched off (or never on) stays off: turning it on would start hooks of theirs.
    func minimax(_ text: String) -> String? {
        var root: [String: Any] = ["enabled": true, "hooks": [String: Any]()]
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let known = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let hooks = known["hooks"] as? [String: Any] else { return nil }
            guard jsonBool(known["enabled"]) == true || (known["enabled"] == nil && hooks.isEmpty) else { return nil }
            root = known; root["enabled"] = true
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:], changed = false
        for (event, matcher) in Self.minimaxEvents {
            var groups: [[String: Any]] = []
            if let known = hooks[event] {
                guard let list = known as? [[String: Any]] else { return nil }
                groups = list
            }
            let present = groups.contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String)?.contains(Self.marker("minimax", event)) == true }
            }
            guard !present else { continue }
            var group: [String: Any] = ["hooks": [["type": "command", "command": command(agent: "minimax", event: event), "timeout": 5] as [String: Any]]]
            if let matcher { group["matcher"] = matcher }
            groups.append(group); hooks[event] = groups; changed = true
        }
        guard changed, let data = try? JSONSerialization.data(withJSONObject: root.merging(["hooks": hooks]) { $1 },
                                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}

extension AgentHookFiles {
    /// These hooks are in the user's own settings, so the same program run by an agent (or in a
    /// terminal session) calls them as well. Only the one the session was made for speaks for it.
    static func belongs(agent: String, session id: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: Paths().state + "/sessions.json"),
              let store = try? decoder().decode(Store.self, from: data),
              let session = store.sessions.first(where: { $0.id == id }), session.agent == agent else { return false }
        var names: [String] = [], pid = getppid(), top = pid
        for _ in 0..<16 {
            guard pid > 1, let process = TranscriptProcess.read(pid), process.name != "tmux" else { break }
            names.append(process.name); top = pid; pid = Int32(exactly: process.parent) ?? 0
        }
        // Another pane of the session is not it either (its pane is recorded a moment after the start).
        if session.panePid > 0, session.panePid != Int(top) { return false }
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish"]
        guard let own = names.first(where: { !shells.contains($0) }) else { return true }
        return names.filter { $0 == own }.count == 1
    }
    /// The session this hook belongs to. MiniMax Code gives its hooks a fixed list of variables, and
    /// its new process title covers the ones it was started with: the tmux it runs in knows.
    static func restoreEnvironment() {
        guard ProcessInfo.processInfo.environment["VIBETERM_SESSION_ID"] == nil else { return }
        var pid = getppid()
        for _ in 0..<16 {
            guard pid > 1, let process = TranscriptProcess.read(pid), let parent = Int32(exactly: process.parent), parent > 1 else { return }
            guard TranscriptProcess.read(parent)?.name == "tmux" else { pid = parent; continue }
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard let arguments = Reaper.arguments(parent), let mark = arguments.firstIndex(of: "-S"), arguments.indices.contains(mark + 1),
                  arguments[mark + 1].hasPrefix("/") else { return }
            let running = proc_pidpath(parent, &path, UInt32(path.count)) > 0 ? String(cString: path) : ""
            guard let binary = access(running, X_OK) == 0 ? running : Paths().tmux else { return }
            func ask(_ question: [String]) -> [String] {
                guard let r = try? VibeHostCore.command(binary, ["-u", "-S", arguments[mark + 1]] + question, timeout: 2), r.code == 0 else { return [] }
                return r.out.split(separator: "\n").map(String.init)
            }
            guard let name = ask(["list-panes", "-a", "-F", "#{pane_pid} #{session_name}"]).first(where: { $0.hasPrefix("\(pid) vt-") })?.split(separator: " ").last else { return }
            for entry in ask(["show-environment", "-t", "=" + name]) where entry.hasPrefix("VIBETERM_") {
                guard let mark = entry.firstIndex(of: "=") else { continue }
                setenv(String(entry[..<mark]), String(entry[entry.index(after: mark)...]), 1)
            }
            return
        }
    }
}

/// The tests' view of the two file edits.
public enum AgentHookProbe {
    public static func kimi(_ text: String, home: String) -> String? { AgentHookFiles(home: home).kimi(text) }
    public static func minimax(_ text: String, home: String) -> String? { AgentHookFiles(home: home).minimax(text) }
}
