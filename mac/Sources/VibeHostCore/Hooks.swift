import Darwin
import Foundation

struct HookConfiguration {
    let paths: Paths
    var helper: String { paths.home + "/.local/share/vibeterm/bin/vibe-host" }
    var claudeSettings: String { paths.home + "/.local/share/vibeterm/claude-hooks.json" }

    var codexReady: Bool {
        var info = stat()
        return helper.hasPrefix("/") && stat(helper, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(helper, X_OK) == 0
    }
    /// Claude Code's own settings can switch every hook off (M10): `disableAllHooks` in the
    /// user's settings or the organization's managed settings, or a managed `allowManagedHooksOnly`
    /// (only the organization's hooks run, ours do not). Then the hooks file is useless and the
    /// session reports no activity: not ready, with the reason. Project-level settings depend on
    /// the session's folder and are not read here.
    static var managedSettingsPath: String {
        ProcessInfo.processInfo.environment["VIBETERM_CLAUDE_MANAGED_SETTINGS"]
            ?? "/Library/Application Support/ClaudeCode/managed-settings.json"
    }
    var claudeConfigDir: String { ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? paths.home + "/.claude" }
    /// nil, "disabled_by_policy" or "disabled_by_settings".
    var claudeBlocked: String? {
        /// The size is checked before anything is read (0.16.1, E-9), as `claudeReady` does: a
        /// settings file over 1 MiB is not loaded into every hello.
        func settings(_ path: String) -> [String: Any]? {
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 1_048_576 else { return nil }
            // One byte more than the size seen: a file that grew past the limit meanwhile is refused.
            var data = Data(count: Int(info.st_size) + 1)
            let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count > 0, count <= info.st_size else { return nil }
            data.count = count
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        if let managed = settings(Self.managedSettingsPath),
           jsonBool(managed["disableAllHooks"]) == true || jsonBool(managed["allowManagedHooksOnly"]) == true {
            return "disabled_by_policy"
        }
        for name in ["settings.json", "settings.local.json"] {
            if let user = settings(claudeConfigDir + "/" + name), jsonBool(user["disableAllHooks"]) == true { return "disabled_by_settings" }
        }
        return nil
    }
    var claudeReady: Bool {
        guard codexReady, claudeBlocked == nil else { return false }
        let fd = open(claudeSettings, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat(), bytes = [UInt8](repeating: 0, count: 65537)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 65536 else { return false }
        let count = read(fd, &bytes, bytes.count)
        guard count > 0, count <= 65536,
              let json = try? JSONSerialization.jsonObject(with: Data(bytes[..<count])) as? [String: Any],
              let hooks = json["hooks"] as? [String: Any] else { return false }
        // Empty arrays and the wrong helper/event used to be advertised as ready. Validate
        // the managed command without executing it; older valid five-event installs still work.
        let quoted = "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'"
        // Python shlex.quote (installer) uses a different, equivalent apostrophe spelling.
        var helpers = [quoted, "'" + helper.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"]
        if helper.range(of: #"\A[a-zA-Z0-9_/@%+=:,.-]+\z"#, options: .regularExpression) != nil { helpers.append(helper) }
        return ["UserPromptSubmit", "PermissionRequest", "PostToolUse", "Notification", "Stop"].allSatisfy { event in
            guard let groups = hooks[event] as? [[String: Any]] else { return false }
            return groups.contains { group in
                let expectedMatcher = event == "Notification"
                    ? "^(permission_prompt|elicitation_dialog|elicitation_url_dialog|idle_prompt)$" : ""
                guard (group["matcher"] as? String ?? "") == expectedMatcher,
                      let commands = group["hooks"] as? [[String: Any]] else { return false }
                return commands.contains { command in
                    command["type"] as? String == "command" && helpers.contains { path in
                        command["command"] as? String == path + " notify --agent claude --event " + event
                    }
                }
            }
        }
    }
    var readiness: [String: Bool] { ["claude": claudeReady, "codex": codexReady] }

    func arguments(agent: String, login: Bool) -> [String] {
        guard !login else { return [] }
        if agent == "claude", claudeReady { return ["--settings", claudeSettings] }
        guard agent == "codex", codexReady else { return [] }
        let quoted = "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
        return Self.codexEvents.flatMap { event, matcher in
            let command = quoted + " notify --agent codex --event " + event
            // A JSON basic string is also a TOML basic string (without escaped slashes).
            let literal = String(decoding: try! encoder.encode(command), as: UTF8.self)
            let match = matcher.map { "matcher=\"\($0)\"," } ?? ""
            return ["-c", "hooks.\(event)=[{\(match)hooks=[{type=\"command\",command=\(literal)}]}]"]
        }
    }
    /// Codex's hook events (0.163) and their tool matchers. SessionStart (0.11.4) fires as a new,
    /// cleared (`/clear`), resumed or forked conversation takes its first prompt (measured: lazily,
    /// just before UserPromptSubmit). PreToolUse only for `request_user_input`, whose question
    /// dialog it opens (Plan mode; measured: PreToolUse as the dialog appears, PostToolUse once it
    /// is answered). Codex asks the user to trust each new or changed session hook once
    /// ("Hooks need review"), so this list changes only with a reason.
    static let codexEvents: [(String, String?)] = [
        ("UserPromptSubmit", nil), ("PermissionRequest", nil), ("PostToolUse", nil), ("Stop", nil),
        ("SessionStart", nil), ("PreToolUse", "^request_user_input$"),
    ]
}
