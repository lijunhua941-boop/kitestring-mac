import Darwin
import Foundation
import VibeHostCore

// Helper 0.28.0 (docs/ARCHITECTURE.md「不断线」): Codex MCP forms, 「完全放行」, 「继续这个会话」,
// starting the session service for the phone. Agents are stubs that write down their arguments.

private let mcpApproval = """
  Field 1/1
  Allow the demo MCP server to run tool "demo"?

  path: /tmp/demo

  › 1. Allow                   Run the tool and continue
    2. Allow for this session  Run the tool and remember this
                               choice for this session
    3. Always allow            Run the tool and remember this
                               choice for future tool calls
    4. Cancel                  Cancel this tool call
  enter to submit | esc to cancel

"""

/// An agent that writes its arguments (one per line) and stays: `cat` reads the terminal.
@MainActor private func recordingAgent(_ f: Fixture, _ agent: String) throws -> String {
    let script = f.root + "/agent-" + agent, args = f.root + "/args-" + agent
    try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(args).tmp'\nmv '\(args).tmp' '\(args)'\nexec cat\n".write(toFile: script, atomically: true, encoding: .utf8)
    _ = chmod(script, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_" + agent] = script
    return args
}
@MainActor private func arguments(_ path: String) -> [String] {
    for _ in 0..<80 {
        if let text = try? String(contentsOfFile: path, encoding: .utf8) {
            _ = unlink(path)
            return text.split(separator: "\n").map(String.init)
        }
        usleep(50_000)
    }
    return ["<none>"]
}
@MainActor private func hook(_ f: Fixture, _ id: String, _ agent: String, _ event: String, _ payload: [String: Any]) throws {
    var env = f.env; env["VIBETERM_SESSION_ID"] = id
    _ = try run(f.host, ["notify", "--agent", agent, "--event", event], env: env, input: try encoded(payload))
}
func tmuxName(_ id: String) -> String { "vt-" + id.replacingOccurrences(of: "-", with: "") }
@MainActor private func row(_ f: Fixture, _ id: String) throws -> [String: Any]? {
    (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]])?.first { $0["id"] as? String == id }
}

@MainActor func continuityTests() {
    test("0.28.0 Codex 的 MCP 审批与表单脚注：算对话框；相近的文字不算") {
        try require(ScreenProbe.choiceFooterVisible(mcpApproval) && ScreenProbe.codexFormVisible(mcpApproval), "MCP 工具审批")
        try require(ScreenProbe.choiceFooterVisible(mcpApproval.replacingOccurrences(of: "enter to submit | esc", with: "enter to submit\n  esc")), "窄屏折行")
        let text = "  Field 1/2 (1 required unanswered)\n  Name\n  › Type your answer\n\n  enter to submit answer | ⌃p / ⌃n change field\n  f6 to decline | esc to cancel\n"
        try require(ScreenProbe.choiceFooterVisible(text) && ScreenProbe.codexFormVisible(text), "没有选项行的文字栏")
        for bad in [mcpApproval + "› Ask Codex to do anything\n  gpt-6 high · /tmp\n",
                    mcpApproval.replacingOccurrences(of: "enter to submit | esc to cancel", with: "enter to submit | esc to cancel it"),
                    mcpApproval.replacingOccurrences(of: "enter to submit | esc to cancel", with: "enter to submit"),
                    "  enter to submit | esc to cancel\n"] {
            try require(!ScreenProbe.choiceFooterVisible(bad) && !ScreenProbe.codexFormVisible(bad), "不该算：\(bad.suffix(80))")
        }
        try require(!ScreenProbe.codexFormVisible(mcpApproval.replacingOccurrences(of: "  Field 1/1\n", with: "")), "没有 Field 行，不能单凭屏幕认定")
        try require(ScreenProbe.choiceFooterVisible("  Pick\n› 1. A\n  2. B\n  option 1/2 | enter to submit all | ⌃p / ⌃n change question | esc to interrupt\n"), "Codex 问题框的新提示")
    }

    test("0.28.0 list：Codex 的 MCP 审批（有 hook）与服务器自己开的表单（没有 hook）都显示在等", requiresTmux: true) {
        let f = try Fixture()
        let script = f.root + "/form"
        try mcpApproval.write(toFile: f.root + "/screen", atomically: true, encoding: .utf8)
        try "#!/bin/sh\nstty -echo\nread x\nclear\ncat '\(f.root)/screen'\nread y\nclear\necho done\nexec cat\n".write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755); f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
        let made = try f.result(f.rpc("create", ["agent": "codex", "cwd": f.home, "allow_background_server": true]))
        let id = made["id"] as! String, name = "=" + "vt-" + id.replacingOccurrences(of: "-", with: "") + ":0.0"
        usleep(1_200_000)   // hook times count only after the pane's process started
        try hook(f, id, "codex", "PermissionRequest", ["session_id": id, "tool_name": "mcp__demo__demo"])
        try require(try row(f, id)?["activity"] == nil, "屏幕上还没有对话框：不报等待")
        _ = try f.tm(["send-keys", "-t", name, "Enter"])
        // A busy machine draws late: looked at until it is there, at most 6 s.
        @MainActor func settled(_ activity: String) throws -> [String: Any]? {
            var last = try row(f, id)
            for _ in 0..<30 where last?["activity"] as? String != activity { usleep(200_000); last = try row(f, id) }
            return last
        }
        let asked = try settled("waiting")
        try require(asked?["activity"] as? String == "waiting" && asked?["activity_reason"] as? String == "permission", "MCP 审批：\(asked ?? [:])")
        try hook(f, id, "codex", "PostToolUse", ["session_id": id])
        try require(try row(f, id)?["activity"] as? String == "waiting" && row(f, id)?["activity_reason"] as? String == "question", "没有 hook 的表单：\(try row(f, id) ?? [:])")
        _ = try f.tm(["send-keys", "-t", name, "Enter"])
        try require(try settled("working")?["activity"] as? String == "working", "表单答完就不再等")
    }

    test("0.28.0 list：从来没有 hook 的 Codex 会话，MCP 服务器的文字表单照样显示在等", requiresTmux: true) {
        let f = try Fixture()
        let form = "  Field 1/2 (1 required unanswered)\n  Name\n  › Type your answer\n\n  enter to submit answer | ⌃p / ⌃n change field\n  f6 to decline | esc to cancel\n"
        try form.write(toFile: f.root + "/screen", atomically: true, encoding: .utf8)
        let script = f.root + "/form"
        try "#!/bin/sh\nstty -echo\nread x\nclear\ncat '\(f.root)/screen'\nread y\nclear\nexec cat\n".write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755); f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
        let id = try f.create("codex")["id"] as! String
        func snapshots() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: f.root + "/state/status"))?.filter { $0.hasSuffix(".json") } ?? [] }
        try require(snapshots().isEmpty && row(f, id)?["activity"] == nil, "开头没有状态快照，也没有状态")
        // A busy machine draws late: looked at until it is there, at most 6 s.
        @MainActor func settled(_ done: ([String: Any]?) -> Bool) throws -> [String: Any]? {
            var last = try row(f, id)
            for _ in 0..<30 where !done(last) { usleep(200_000); last = try row(f, id) }
            return last
        }
        _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "Enter"])
        let waiting = try settled { $0?["activity"] != nil }
        try require(waiting?["activity"] as? String == "waiting" && waiting?["activity_reason"] as? String == "question" && waiting?["activity_at"] is String, "\(waiting ?? [:])")
        try require(snapshots().isEmpty, "仍然没有快照：不是 hook 报的")
        _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "Enter"])
        try require(try settled { $0 != nil && $0?["activity"] == nil }?["activity"] == nil, "表单关掉就不再等")
    }

    test("0.28.0 完全放行：只认 access=full，助手换成固定参数；会话带标记；其余一律拒绝", requiresTmux: true) {
        let f = try Fixture()
        let features = try f.result(f.rpc("hello"))["features"] as? [String] ?? []
        try require(Set(["access_full", "resume_session", "service_start"]).isSubset(of: features), "features：\(features)")
        for (agent, want) in [("claude", ["--permission-mode", "bypassPermissions"]),
                              ("codex", ["--sandbox", "danger-full-access", "--ask-for-approval", "never"])] {
            let args = try recordingAgent(f, agent)
            let full = try f.result(f.rpc("create", ["agent": agent, "cwd": f.home, "allow_background_server": true, "permission_mode": "manual", "access": "full"]))
            let got = arguments(args)
            try require(got == want, "\(agent)：\(got)")
            try require(full["access"] as? String == "full", "回复要带标记")
            try require(try row(f, full["id"] as! String)?["access"] as? String == "full", "列表要带标记")
            // An older helper (0.27.0) reads and rewrites the same sessions.json: nothing of 0.28.0 is in it to lose.
            let store = try String(contentsOfFile: f.root + "/state/sessions.json", encoding: .utf8)
            try require(!store.contains("access"), "sessions.json 里不该有新字段")
            _ = try f.rpc("rename", ["id": full["id"]!, "title": "改名"])
            try require(try row(f, full["id"] as! String)?["access"] as? String == "full", "改名后仍有标记")
            let plain = try f.result(f.rpc("create", ["agent": agent, "cwd": f.home, "allow_background_server": true]))
            let none = arguments(args)
            try require(none.isEmpty && plain["access"] == nil, "没选时什么都不加：\(none)")
        }
        for bad: [String: Any] in [["agent": "claude", "access": "bypassPermissions"], ["agent": "claude", "access": ["full"]], ["agent": "claude", "access": true],
                                   ["agent": "codex", "access": "full --search"], ["agent": "shell", "access": "full"], ["agent": "agy", "access": "full"],
                                   ["agent": "claude", "access": "full", "login": true]] {
            try require(f.error(try f.rpc("create", bad.merging(["allow_background_server": true]) { a, _ in a })) == "bad_request", "被接受：\(bad)")
        }
    }

    test("0.28.0 继续这个会话：只用助手自己记的对话 ID；旧行被取代；活着的、没记录的、重复的都拒绝", requiresTmux: true) {
        let f = try Fixture()
        f.env["VIBETERM_TEST_RESUME_MS"] = "400"
        let folder = f.home + "/work"; try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (agent, conversation) in [("claude", "0000abcd-1234-4000-8abc-00000000000c"), ("codex", "0000abcd-1234-7000-8abc-000000000007")] {
            let args = try recordingAgent(f, agent)
            let made = try f.result(f.rpc("create", ["agent": agent, "cwd": folder, "title": "报价 A", "allow_background_server": true]))
            _ = arguments(args)
            let id = made["id"] as! String
            let transcript = f.root + "/\(agent)-\(conversation).jsonl"
            try hook(f, id, agent, "UserPromptSubmit", ["session_id": conversation, "transcript_path": transcript, "prompt": "x"])
            // A subagent's hook and an id that is no UUID never replace it.
            try hook(f, id, agent, "UserPromptSubmit", ["session_id": "0000abcd-1234-7000-8abc-000000000008", "agent_id": "sub", "prompt": "x"])
            try hook(f, id, agent, "Stop", ["session_id": "--dangerously-skip-permissions"])
            let resume: [String: Any] = ["agent": agent, "resume_session": id, "allow_background_server": true]
            try require(f.error(try f.rpc("create", resume)) == "session_running", "活着的会话不能再开一份")
            _ = try f.tm(["kill-session", "-t", "=vt-" + id.replacingOccurrences(of: "-", with: "")])
            if agent == "claude" {
                try require(try row(f, id)?["resumable"] == nil, "Claude 还没写下对话：不给继续")
                try require(f.error(try f.rpc("create", resume)) == "resume_unavailable", "没有对话记录")
            }
            try "{}\n".write(toFile: transcript, atomically: true, encoding: .utf8)
            try require(try row(f, id)?["state"] as? String == "gone" && row(f, id)?["resumable"] as? Bool == true, "已消失的行可以继续")
            for bad: [String: Any] in [["resume_session": conversation + "x"], ["resume_session": "last"], ["resume_session": id, "cwd": "/tmp"],
                                       ["resume_session": id, "agent": "shell"], ["resume_session": 1]] {
                try require(f.error(try f.rpc("create", resume.merging(bad) { _, b in b })) == "bad_request", "被接受：\(bad)")
            }
            try require(f.error(try f.rpc("create", resume.merging(["agent": agent == "claude" ? "codex" : "claude"]) { _, b in b })) == "bad_request", "工具不符")
            let request = UUID().uuidString.lowercased()
            let next = try f.result(f.rpc("create", resume, id: request))
            let got = arguments(args)
            try require(got == (agent == "claude" ? ["--resume", conversation] : ["resume", conversation]), "\(agent)：\(got)")
            try require(next["title"] as? String == "报价 A" && next["cwd"] as? String == made["cwd"] as? String && next["id"] as? String != id, "标题和文件夹照旧：\(next)")
            let ran = try f.tm(["display-message", "-p", "-t", "=" + tmuxName(next["id"] as! String) + ":", "#{pane_dead} #{pane_current_path}"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
            let real = String(cString: Darwin.realpath(folder, nil))
            try require(ran == "0 " + real, "进程真的在原文件夹里活着：\(ran)")
            try require(next["resumed_from"] as? String == id && row(f, next["id"] as! String)?["resumed_from"] as? String == id, "回复和列表都说明接的是哪一个")
            try require(try row(f, id) == nil, "旧行被取代")
            let again = try f.result(f.rpc("create", resume, id: request))
            try require(again["id"] as? String == next["id"] as? String && again["replayed"] as? Bool == true && again["resumed_from"] as? String == id, "重试只报告同一个会话")
            try require(f.error(try f.rpc("create", resume)) == "session_not_found", "旧会话已被取代")
            // Gone again before any hook ran: still known. With full access, both sets of arguments.
            let nextID = next["id"] as! String
            _ = try f.tm(["kill-session", "-t", "=vt-" + nextID.replacingOccurrences(of: "-", with: "")])
            let third = try f.result(f.rpc("create", ["agent": agent, "resume_session": nextID, "access": "full", "allow_background_server": true]))
            let both = arguments(args)
            try require(third["resumes"] as? [String] == [nextID, id], "连着继续：两个旧会话都查得到")
            do {
                let file = f.root + "/state/launch/" + (third["id"] as! String) + ".json", saved = try Data(contentsOf: URL(fileURLWithPath: file))
                var record = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
                record["resumes"] = (0..<1000).map { _ in UUID().uuidString.lowercased() }
                try JSONSerialization.data(withJSONObject: record).write(to: URL(fileURLWithPath: file))
                try require((try row(f, third["id"] as! String)?["resumes"] as? [String])?.count == 1000, "最长的续接记录，清单里是全的")
                try Data("{".utf8).write(to: URL(fileURLWithPath: file))
                try require(try row(f, third["id"] as! String)?["resumes_incomplete"] as? Bool == true, "续接记录读不出来：清单里说明不全")
                try saved.write(to: URL(fileURLWithPath: file))
                try require(try row(f, third["id"] as! String)?["resumes_incomplete"] == nil, "读得出来就不说")
            }
            try require(both.suffix(2) == (agent == "claude" ? ["--resume", conversation] : ["resume", conversation]) && both.count == (agent == "claude" ? 4 : 6), "\(both)")
            // The same conversation open in another managed session.
            let other = try f.result(f.rpc("create", ["agent": agent, "cwd": folder, "allow_background_server": true])); _ = arguments(args)
            try hook(f, other["id"] as! String, agent, "UserPromptSubmit", ["session_id": conversation, "transcript_path": transcript])
            _ = try f.tm(["kill-session", "-t", "=vt-" + (other["id"] as! String).replacingOccurrences(of: "-", with: "")])
            try require(f.error(try f.rpc("create", ["agent": agent, "resume_session": other["id"]!, "allow_background_server": true])) == "conversation_open", "同一段对话不开两份")
            _ = try f.rpc("close", ["id": third["id"]!, "confirm_number": third["number"]!])
            try require(access(f.root + "/state/conversations/" + (third["id"] as! String) + ".json", F_OK) != 0, "移除后不留对话 ID")
        }
    }

    test("0.28.0 继续失败：替身马上退出就算没成功，原会话、画面和记录原样留着；失败的不留痕迹", requiresTmux: true) {
        let f = try Fixture()
        let conversation = "0000abcd-1234-7000-8abc-000000000007", script = f.root + "/agent"
        try "#!/bin/sh\n[ \"$1\" = resume ] && { sleep 0.3; echo no such conversation; exit 1; }\nread x\necho original screen\n".write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755); f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
        let id = try f.create("codex")["id"] as! String
        try hook(f, id, "codex", "UserPromptSubmit", ["session_id": conversation, "prompt": "x"])
        _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "Enter"])
        for _ in 0..<30 where try row(f, id)?["state"] as? String == "running" { usleep(200_000) }
        let before = try row(f, id)
        try require(before?["state"] as? String == "exited" && before?["resumable"] as? Bool == true, "\(before ?? [:])")
        try require(f.error(try f.rpc("create", ["agent": "codex", "resume_session": id, "allow_background_server": true])) == "resume_failed", "没接上要报错")
        let rows = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
        try require(rows.count == 1 && rows[0]["id"] as? String == id && rows[0]["state"] as? String == "exited" && rows[0]["resumable"] as? Bool == true, "\(rows)")
        try require(try f.tm(["capture-pane", "-p", "-t", "=" + tmuxName(id) + ":"]).out.contains("original screen"), "原来的画面还在")
        try require(try f.tm(["list-sessions", "-F", "#{session_name}"]).out.split(separator: "\n").count == 1, "替身已清掉")
        try require((try? FileManager.default.contentsOfDirectory(atPath: f.root + "/state/launch"))?.isEmpty != false, "替身的记录已清掉")
    }

    test("0.28.0 继续时登录 shell 还停在启动文件里：不算接上，原会话不动", requiresTmux: true) {
        guard ["zsh"].contains((businessShellPath() as NSString).lastPathComponent) else { return }
        let f = try Fixture()
        f.env["VIBETERM_TEST_RESUME_MS"] = "400"; f.env["ZDOTDIR"] = f.root; f.env["VIBETERM_AGENT_OVERRIDE_codex"] = nil
        try FileManager.default.createDirectory(atPath: f.root + "/stub", withIntermediateDirectories: true)
        try "#!/bin/sh\nread x\n".write(toFile: f.root + "/stub/codex", atomically: true, encoding: .utf8)
        _ = chmod(f.root + "/stub/codex", 0o755)
        try "PATH=\(f.root)/stub:$PATH\n[ -e \(f.root)/slow ] && sleep 40\n".write(toFile: f.root + "/.zshrc", atomically: true, encoding: .utf8)
        let id = try f.create("codex")["id"] as! String
        try hook(f, id, "codex", "UserPromptSubmit", ["session_id": "0000abcd-1234-7000-8abc-000000000007", "prompt": "x"])
        usleep(1_500_000)
        _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "Enter"])
        for _ in 0..<30 where try row(f, id)?["state"] as? String == "running" { usleep(200_000) }
        try require(try row(f, id)?["state"] as? String == "exited", "先结束")
        try "".write(toFile: f.root + "/slow", atomically: true, encoding: .utf8)
        try require(f.error(try f.rpc("create", ["agent": "codex", "resume_session": id, "allow_background_server": true])) == "resume_failed", "shell 没起来不算")
        try require(try row(f, id)?["resumable"] as? Bool == true, "原会话还能继续")
        // The new one stays, listed: whatever its shell waits for can be answered there.
        let rows = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
        try require(rows.count == 2 && rows.contains { $0["id"] as? String != id && $0["state"] as? String == "running" }, "\(rows.count)")
    }

    test("0.28.0 继续确认期间：替身还不出现在列表里；没接上但里面有别的东西在跑，就留着不结束", requiresTmux: true) {
        let f = try Fixture()
        f.env["VIBETERM_TEST_RESUME_MS"] = "6000"
        let conversation = "0000abcd-1234-7000-8abc-000000000007", script = f.root + "/agent"
        try "#!/bin/sh\n[ \"$1\" = resume ] && { sleep 3; exit 1; }\nread x\n".write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755); f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
        let id = try f.create("codex")["id"] as! String
        try hook(f, id, "codex", "UserPromptSubmit", ["session_id": conversation, "prompt": "x"])
        _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "Enter"])
        for _ in 0..<30 where try row(f, id)?["state"] as? String == "running" { usleep(200_000) }
        let group = DispatchGroup(), host = f.host, env = f.env
        nonisolated(unsafe) var reply = ""
        let input = try encoded(["v": 1, "op": "create", "params": ["agent": "codex", "resume_session": id, "allow_background_server": true]])
        DispatchQueue.global().async(group: group) { reply = (try? run(host, ["rpc"], env: env, input: input).out) ?? "" }
        var other: String?
        for _ in 0..<40 where other == nil {
            usleep(50_000)
            other = try f.tm(["list-sessions", "-F", "#{session_name}"]).out.split(separator: "\n").map(String.init).first { $0 != tmuxName(id) }
        }
        usleep(300_000)
        let during = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
        try require(other != nil && during.count == 1 && during[0]["id"] as? String == id, "确认前不列出：\(during.count)")
        _ = try f.tm(["new-window", "-d", "-t", "=" + other! + ":", "cat"])
        group.wait()
        try require(reply.contains("resume_failed"), reply)
        try require(try f.tm(["list-sessions", "-F", "#{session_name}"]).out.contains(other!), "里面有东西在跑，不结束")
        let after = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
        try require(after.count == 2 && after.contains { $0["id"] as? String == id }, "两行都在：\(after.count)")
    }

    test("0.28.0 继续时旧会话里又开始干活：不结束它，也不删它的记录", requiresTmux: true) {
        let f = try Fixture()
        f.env["VIBETERM_TEST_RESUME_MS"] = "2500"
        let conversation = "0000abcd-1234-7000-8abc-000000000007", script = f.root + "/agent"
        try "#!/bin/sh\n[ \"$1\" = resume ] && exec cat\nread x\n".write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755); f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
        let id = try f.create("codex")["id"] as! String
        try hook(f, id, "codex", "UserPromptSubmit", ["session_id": conversation, "prompt": "x"])
        _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "Enter"])
        for _ in 0..<30 where try row(f, id)?["state"] as? String == "running" { usleep(200_000) }
        // Somebody opens a window in the ended session while the replacement is starting.
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/bin/sh")
        opener.arguments = ["-c", "sleep 1; exec '\(f.tmux)' -S '\(f.socket)' new-window -t '=\(tmuxName(id)):' cat"]
        opener.environment = f.env
        try opener.run()
        let next = try f.result(f.rpc("create", ["agent": "codex", "resume_session": id, "allow_background_server": true]))
        opener.waitUntilExit()
        try require(next["resumed_from"] as? String == id, "续接本身成功")
        try require(try f.tm(["list-windows", "-t", "=" + tmuxName(id)]).out.split(separator: "\n").count == 2 && row(f, id) != nil, "旧会话和新窗口都还在")
    }

    test("0.28.0 继续哪段对话：后看到的算数，退出画面说的不一样就不猜；两台手机同时继续只成一个", requiresTmux: true) {
        let f = try Fixture()
        f.env["VIBETERM_TEST_RESUME_MS"] = "1500"
        let a = "0000abcd-1234-7000-8abc-000000000009", b = "0000abcd-1234-7000-8abc-00000000000a", c = "0000abcd-1234-7000-8abc-00000000000b"
        let sessions = f.home + "/.codex/sessions", script = f.root + "/agent", args = f.root + "/args"
        try FileManager.default.createDirectory(atPath: sessions, withIntermediateDirectories: true)
        // Holds a rollout open as Codex does: A, then (told to) B, as /resume does it, with no hook at all.
        try "#!/bin/sh\n[ \"$1\" = resume ] && { echo \"$2\" >> '\(args)'; exec cat; }\nexec 7>>'\(sessions)/rollout-1-\(a).jsonl'\nread x\nexec 7>>'\(sessions)/rollout-2-\(b).jsonl'\nread y\n[ -n \"$y\" ] && echo \"To continue this session, run codex resume $y\"\nexit 0\n"
            .write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755); f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
        @MainActor func ended(_ word: String) throws -> String {
            let id = try f.create("codex")["id"] as! String, target = "=" + tmuxName(id) + ":"
            try hook(f, id, "codex", "UserPromptSubmit", ["session_id": a, "prompt": "x"])
            usleep(1_200_000)   // the note and the file seen open less than 1 s apart count for nothing
            // The phone reads the transcript now and then; the helper then knows which file is open.
            func reads(_ conversation: String) throws -> Bool {
                _ = try f.rpc("transcript", ["id": id])
                return (try? String(contentsOfFile: f.root + "/state/transcripts/" + id + ".json", encoding: .utf8))?.contains(conversation) == true
            }
            try require(try waitFor { try reads(a) }, "先是第一段")
            _ = try f.tm(["send-keys", "-t", target, "Enter"])
            try require(try waitFor { try reads(b) }, "切换后是新的一段")
            _ = try f.tm(["send-keys", "-t", target, word, "Enter"])
            for _ in 0..<30 where try row(f, id)?["state"] as? String == "running" { usleep(200_000) }
            try require(try row(f, id)?["state"] as? String == "exited", "已退出")
            return id
        }
        let request: (String) -> [String: Any] = { ["agent": "codex", "resume_session": $0, "allow_background_server": true] }
        let unknown = try ended(c)
        try require(f.error(try f.rpc("create", request(unknown))) == "resume_unavailable", "退出画面说的是没见过的对话：不猜")
        let first = try ended(b), second = try ended("")
        // Two rows, one conversation, two phones at once.
        let group = DispatchGroup(), host = f.host, env = f.env
        nonisolated(unsafe) var replies = ["", ""]
        for (i, id) in [first, second].enumerated() {
            let input = try encoded(["v": 1, "op": "create", "params": request(id)])
            DispatchQueue.global().async(group: group) { replies[i] = (try? run(host, ["rpc"], env: env, input: input).out) ?? "" }
        }
        group.wait()
        let ok = replies.filter { $0.contains("\"ok\":true") || $0.contains("\"ok\" : true") }
        try require(ok.count == 1 && replies.contains { $0.contains("resume_busy") || $0.contains("conversation_open") }, "\(replies)")
        let resumed = try String(contentsOfFile: args, encoding: .utf8)
        try require(resumed == b + "\n", "只开了一次，是后来切到的那段：\(resumed)")
    }

    test("0.28.0 会话服务的连接文件不见了：不说停止、不另起一个、不能继续；启动时接回原来的", requiresTmux: true) {
        let f = try Fixture()
        let id = try f.create("claude")["id"] as! String
        let pid = try f.tm(["display-message", "-p", "#{pid}"]).out
        try require(unlink(f.socket) == 0, "删掉连接文件")
        let server = try f.result(f.rpc("hello"))["server"] as? [String: Any]
        try require(server?["running"] as? Bool == false && server?["status"] as? String == "failed" && server?["error_code"] as? String == "server_unreachable", "\(server ?? [:])")
        for (op, params) in [("list", [:]), ("create", ["agent": "claude", "allow_background_server": true]),
                             ("create", ["agent": "claude", "resume_session": id, "allow_background_server": true])] as [(String, [String: Any])] {
            try require(f.error(try f.rpc(op, params)) == "server_unreachable", "\(op)")
        }
        try require(try run(f.host, ["stop-server"], env: f.env).code != 0, "连不上就不能说停了")
        try require(try run(f.host, ["server-start"], env: f.env).code == 0, "启动")
        try require(try f.tm(["display-message", "-p", "#{pid}"]).out == pid && row(f, id)?["state"] as? String == "running", "还是原来的服务和会话")
    }

    test("0.28.0 主人停止服务：已经停着也记下；自动启动不违背它；有人要用才启动并清掉", requiresTmux: true) {
        let f = try Fixture()
        let state = f.root + "/state"
        try require(try run(f.host, ["server-start"], env: f.env).code == 0, "启动")
        _ = try f.tm(["kill-server"]); usleep(300_000)
        try require(!ServiceStart.stoppedByOwner(state: state), "崩溃不是主人停的")
        try require(try run(f.host, ["stop-server"], env: f.env).code == 0 && ServiceStart.stoppedByOwner(state: state), "停着时再停也记下")
        var automatic = f.env; automatic["VIBETERM_AUTOMATIC_START"] = "1"
        let left = try run(f.host, ["start"], env: automatic)
        try require(left.code == 0 && left.out.contains("vibeterm start") && (try f.result(f.rpc("hello"))["server"] as? [String: Any])?["running"] as? Bool == false && ServiceStart.stoppedByOwner(state: state), "登录项不启动它：\(left.out)")
        try require(try run(f.host, ["start"], env: f.env).code == 0 && !ServiceStart.stoppedByOwner(state: state), "明确启动后清掉")
        // The note cannot be written: nothing is stopped.
        try FileManager.default.createDirectory(atPath: state + "/service-stopped/x", withIntermediateDirectories: true)
        try require(try run(f.host, ["stop-server"], env: f.env).code != 0, "记不下就不停")
        try FileManager.default.removeItem(atPath: state + "/service-stopped")
        try require((f.result(f.rpc("hello"))["server"] as? [String: Any])?["running"] as? Bool == true, "服务还在")
    }

    test("0.28.0 service_start：没有 App 直说；请求只认本机新请求；主动停止后不自己拉起", requiresTmux: true) {
        let f = try Fixture()
        let host = try f.result(f.rpc("hello"))["host_id"] as! String
        for bad: [String: Any] in [[:], ["host_id": "x"], ["host_id": host, "path": "/tmp/x"]] {
            try require(f.error(try f.rpc("service_start", bad)) == "bad_request", "被接受：\(bad)")
        }
        f.env["VIBETERM_TEST_APP_URL"] = "-"
        try require(try f.result(f.rpc("service_start", ["host_id": host]))["outcome"] as? String == "no_app", "没有 App")
        // The App, as a bundle the helper recorded: `open` is a stub that starts the service as the App would.
        let app = f.home + "/Applications/KiteFake.app", state = f.root + "/state"
        try FileManager.default.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: CommandLine.arguments[0], toPath: app + "/Contents/MacOS/KiteFake")
        let info: [String: Any] = ["CFBundleIdentifier": "sh.kitestring.tests.service", "CFBundleExecutable": "KiteFake"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
        Installer(home: f.home).recordApp(bundle: app)
        let open = f.root + "/open", log = f.root + "/open.log"
        try "#!/bin/sh\necho \"$@\" >> '\(log)'\n[ -e '\(state)/service-start-v1' ] || exit 1\n[ \"$KITE_STUB_IDLE\" = next ] && echo newer > '\(state)/service-start-v1'\n[ -n \"$KITE_STUB_IDLE\" ] && exit 0\nexec '\(f.host)' server-start\n".write(toFile: open, atomically: true, encoding: .utf8)
        _ = chmod(open, 0o755)
        f.env["VIBETERM_TEST_OPEN_BIN"] = open; f.env["VIBETERM_TEST_SERVICE_WAIT_MS"] = "600"
        f.env["KITE_STUB_IDLE"] = "1"
        try require(try f.result(f.rpc("service_start", ["host_id": host]))["outcome"] as? String == "unconfirmed", "App 没有动")
        try require(access(state + "/service-start-v1", F_OK) != 0, "没人接的请求不留下")
        f.env["KITE_STUB_IDLE"] = "next"
        try require(try f.result(f.rpc("service_start", ["host_id": host]))["outcome"] as? String == "unconfirmed", "前一个请求超时")
        try require(try String(contentsOfFile: state + "/service-start-v1", encoding: .utf8) == "newer\n", "前一个请求超时不能撤掉后一个请求")
        // Overlap two real RPCs. Leave the second request available for the App to take
        // after the first times out, then start the test server while the second caller waits.
        _ = unlink(state + "/service-start-v1")
        let pending = DispatchGroup(), exe = f.host, input = try encoded(["v":1,"op":"service_start","params":["host_id":host]])
        let env1 = f.env.merging(["KITE_STUB_IDLE":"1","VIBETERM_TEST_SERVICE_WAIT_MS":"1250"]) { _,v in v }
        let env2 = env1.merging(["VIBETERM_TEST_SERVICE_WAIT_MS":"6000"]) { _,v in v }
        let early = DispatchGroup()
        nonisolated(unsafe) var reply1 = "", reply2 = ""
        DispatchQueue.global().async(group: early) { reply1 = (try? run(exe, ["rpc"], env: env1, input: input).out) ?? "" }
        for _ in 0..<100 where access(state + "/service-start-v1", F_OK) != 0 { usleep(10_000) }
        let ticket = try String(contentsOfFile: state + "/service-start-v1", encoding: .utf8)
        DispatchQueue.global().async(group: pending) { reply2 = (try? run(exe, ["rpc"], env: env2, input: input).out) ?? "" }
        early.wait()
        let next = try? String(contentsOfFile: state + "/service-start-v1", encoding: .utf8)
        let received = ServiceStart.take(state: state)
        let launch = try run(f.host, ["server-start"], env: f.env)
        pending.wait()
        try require(reply1.contains("unconfirmed") && next != nil && next != ticket && received && launch.code == 0 && reply2.contains("started"), "第二个请求应能启动")
        try require(try run(f.host, ["stop-server"], env: f.env).code == 0, "先停下来")
        f.env["KITE_STUB_IDLE"] = nil; f.env["VIBETERM_TEST_SERVICE_WAIT_MS"] = "8000"
        let started = try f.result(f.rpc("service_start", ["host_id": host]))["outcome"] as? String
        try require(started == "started", "启动：\(started ?? "nil")")
        let lines = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n")
        try require(lines.count == 5 && lines.allSatisfy { $0 == "-g \(app) --args \(ServiceStart.launchArgument)" }, "\(lines)")
        try require(try f.result(f.rpc("service_start", ["host_id": host]))["outcome"] as? String == "running", "已在运行")
        try require(!ServiceStart.stoppedByOwner(state: state), "没有停止标记")
        try require(try run(f.host, ["stop-server"], env: f.env).code == 0 && ServiceStart.stoppedByOwner(state: state), "主动停止留下标记")
        try require(try run(f.host, ["server-start"], env: f.env).code == 0 && !ServiceStart.stoppedByOwner(state: state), "再次启动清掉标记")
        // The App's side: once per request, never an old one or a link.
        let request = state + "/service-start-v1"
        try "1".write(toFile: request, atomically: true, encoding: .utf8)
        let race = DispatchGroup()
        nonisolated(unsafe) var accepted = false
        DispatchQueue.global().async(group: race) { accepted = ServiceStart.take(state: state) }
        let second = ServiceStart.take(state: state)
        race.wait()
        try require(accepted != second && !ServiceStart.take(state: state), "一个请求只接一次")
        try "1".write(toFile: request, atomically: true, encoding: .utf8)
        try require(!ServiceStart.take(state: state, now: Date().addingTimeInterval(60)), "过期的请求不接")
        // Stopped by the owner after it was asked for: the stop holds; asked again after that: it starts.
        try "1".write(toFile: request, atomically: true, encoding: .utf8)
        let asked = ServiceStart.taken(state: state)
        try require(asked != nil && !ServiceStart.stopped(since: asked!, state: state), "没有停止")
        usleep(20_000)
        try require(try run(f.host, ["stop-server"], env: f.env).code == 0 && ServiceStart.stopped(since: asked!, state: state), "之后停的，仍然停着")
        usleep(20_000)
        try "1".write(toFile: request, atomically: true, encoding: .utf8)
        try require(ServiceStart.taken(state: state).map { !ServiceStart.stopped(since: $0, state: state) } == true, "停了以后再要的，照做")
        try require(symlink(log, request) == 0 && !ServiceStart.take(state: state), "不跟符号链接")
        _ = unlink(request)
    }

    test("会话服务：登录项没接上时限次补启动，慢响应不重启，主动停止优先") {
        var keeper = ServiceKeeper()
        func ask(_ status: String, _ at: Double, stopped: Bool = false, socket: Bool = false) -> Bool {
            keeper.shouldStart(status: status, installed: true, stoppedByOwner: stopped, socketMissing: socket, uptime: at)
        }
        keeper.awaitingStartup(deferred: true, uptime: 0)
        try require(!ask("stopped", 89) && !ask("timed_out", 91) && !ask("failed", 92), "过早或误重启")
        try require(ask("stopped", 93) && !ask("stopped", 94) && !ask("stopped", 110, stopped: true) && !ask("stopped", 111), "尊重停止与限次")
        keeper.awaitingStartup(deferred: false, uptime: 120)
        try require(!ask("stopped", 134) && ask("stopped", 135), "第一次启动失败后能恢复")
        keeper = ServiceKeeper()
        try require(!ask("failed", 1, stopped: true, socket: true) && ask("failed", 5, socket: true) && !ask("failed", 6, socket: true), "只修已知的连接文件丢失")
    }
    test("会话服务：停止超时后才退出也要保持停止", requiresTmux: true) {
        let f = try Fixture(), state = f.root + "/state", proxy = f.root + "/tmux-stop"
        try require(try run(f.host, ["server-start"], env: f.env).code == 0, "启动")
        try writeText(proxy, "#!/bin/sh\ncase \" $* \" in *' kill-server '*) exec /bin/sleep 8;; esac\nexec '\(f.tmux)' \"$@\"\n")
        _ = chmod(proxy, 0o700)
        f.env["VIBETERM_TMUX_BIN"] = proxy
        try require(try run(f.host, ["stop-server"], env: f.env).code != 0 && ServiceStart.stoppedByOwner(state: state), "停止未确认应保留标记")
        _ = try f.tm(["kill-server"])
        f.env["VIBETERM_AUTOMATIC_START"] = "1"
        try require(try run(f.host, ["start"], env: f.env).code == 0 && ServiceStart.stoppedByOwner(state: state), "迟到的停止保持有效")
    }
    test("会话服务：首次启动已返回进程号但客户端超时，需要再次核对且只启动一次", requiresTmux: true) {
        let f = try Fixture(), proxy = f.root + "/tmux-proxy", calls = f.root + "/launches"
        try writeText(proxy, """
        #!/bin/sh
        case " $* " in
        *' start-server '*)
          echo start >> '\(calls)'
          '\(f.tmux)' "$@" || exit 1
          exec /bin/sleep 9 ;;
        esac
        exec '\(f.tmux)' "$@"
        """)
        _ = chmod(proxy, 0o700)
        f.env["VIBETERM_TMUX_BIN"] = proxy
        _ = try run(proxy, ["-V"], env: f.env)
        let start = try run(f.host, ["server-start"], env: f.env)
        try require(start.code == 0, "二次核对后应成功")
        let s = try f.result(f.rpc("hello"))["server"] as? [String: Any]
        try require(s?["origin"] as? String == "local-terminal" && s?["status"] as? String == "running", "核实到实际运行的服务")
        try require(try String(contentsOfFile: calls, encoding: .utf8) == "start\n", "没有二次启动")
    }

    test("会话服务：启动后第一次探测无结果，第二次同号就接回，不会再启动", requiresTmux: true) {
        let f = try Fixture(), proxy = f.root + "/tmux-proxy", calls = f.root + "/attempts"
        try writeText(proxy, """
        #!/bin/sh
        case " $* " in
        *' start-server '*) echo start >> '\(calls)' ;;
        *' show-options '*)
          if test -f '\(calls)'; then
            echo probe >> '\(calls)'
            if /bin/mkdir '\(calls).once' 2>/dev/null; then exit 1; fi
          fi ;;
        esac
        exec '\(f.tmux)' "$@"
        """)
        _ = chmod(proxy, 0o700)
        f.env["VIBETERM_TMUX_BIN"] = proxy
        _ = try run(proxy, ["-V"], env: f.env)
        try require(try run(f.host, ["server-start"], env: f.env).code == 0, "再次核对应成功")
        let lines = try String(contentsOfFile: calls, encoding: .utf8).split(separator: "\n")
        try require(lines.prefix(3) == ["start", "probe", "probe"] && lines.filter { $0 == "start" }.count == 1, "只有探测重试")
        let server = try f.result(f.rpc("hello"))["server"] as? [String:Any]
        try require(server?["origin"] as? String == "local-terminal", "恢复后来源已确认")
    }

    test("会话服务：启动命令无进程号、独立查询换号、超时无回包时都不写来源", requiresTmux: true) {
        for mode in ["empty", "mismatch", "timeout"] {
            let f = try Fixture(), proxy = f.root + "/tmux-proxy", calls = f.root + "/attempts"
            try writeText(proxy, """
            #!/bin/sh
            case " $* " in
            *' start-server '*)
              echo start >> '\(calls)'
              case "$MODE" in
                empty) exit 0 ;;
                timeout) '\(f.tmux)' "$@" >/dev/null || exit 1; exec /bin/sleep 9 ;;
                mismatch) exec '\(f.tmux)' "$@" ;;
              esac ;;
            *' show-options '*) if test "$MODE" = mismatch; then echo off; echo "2147483647 3.6a"; exit 0; fi ;;
            esac
            exec '\(f.tmux)' "$@"
            """)
            _ = chmod(proxy, 0o700)
            f.env["VIBETERM_TMUX_BIN"] = proxy; f.env["MODE"] = mode
            _ = try run(proxy, ["-V"], env: f.env)
            let then = ProcessInfo.processInfo.systemUptime
            try require(try run(f.host, ["server-start"], env: f.env).code != 0, "启动未证实：\(mode)")
            if mode == "timeout" {
                try require(ProcessInfo.processInfo.systemUptime - then >= 6.5, "确实等到了启动期限")
                let server = try f.result(f.rpc("hello"))["server"] as? [String:Any]
                try require(server?["running"] as? Bool == true && server?["origin"] as? String == "unknown", "服务已在，来源未知")
                try require(try run(f.host, ["server-start"], env: f.env).code == 0, "接回原服务")
                let after = try f.result(f.rpc("hello"))["server"] as? [String:Any]
                guard let pid = server?["pid"] as? Int, pid > 1, after?["pid"] as? Int == pid else { throw Failure("接回服务进程号改变") }
            }
            try require(access(f.root + "/state/server-origin.json", F_OK) != 0, "无来源：\(mode)")
            try require(try String(contentsOfFile: calls, encoding: .utf8) == "start\n", "只请求一次：\(mode)")
        }
    }

    test("会话服务：探测成功退出却没有完整回复，禁止报运行或另起服务", requiresTmux: true) {
        let f = try Fixture(), stub = f.root + "/tmux-proxy", calls = f.root + "/launches"
        try writeText(stub, """
        #!/bin/sh
        case " $* " in
        *' start-server '*) echo start >> '\(calls)'; exit 0 ;;
        *' show-options '*) echo off; exit 0 ;;
        esac
        exec '\(f.tmux)' "$@"
        """)
        _ = chmod(stub, 0o700)
        f.env["VIBETERM_TMUX_BIN"] = stub
        _ = try run(stub, ["-V"], env: f.env)
        try writeText(f.socket, "stub")
        let server = try f.result(f.rpc("hello"))["server"] as? [String:Any]
        try require(server?["status"] as? String == "failed" && server?["running"] as? Bool == false, "残缺结果不能判绿")
        try require(try run(f.host, ["server-start"], env: f.env).code != 0 && access(calls, F_OK) != 0, "不能再起一个")
    }

    test("会话服务：只有本机有效的停止记录才能在 doctor 写明主动停止") {
        let f = try Fixture(), marker = f.root + "/state/service-stopped"
        f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
        func check(_ lang: String) throws -> [String:Any] {
            let rows = try f.result(f.rpc("doctor", ["lang":lang]))["checks"] as? [[String:Any]]
            return rows?.first(where: { $0["id"] as? String == "server_origin" }) ?? [:]
        }
        try FileManager.default.createDirectory(atPath: marker, withIntermediateDirectories: true)
        try require(try check("zh-Hans")["status"] as? String == "warn", "状态记录异常")
        try FileManager.default.removeItem(atPath: marker)
        try writeText(marker, "1\n")
        for lang in ["zh-Hans", "en", "es"] {
            let item = try check(lang)
            try require(item["status"] as? String == "info" && (item["message"] as? String)?.contains("vibeterm start") == true, "提供手动恢复命令")
        }
        try writeText(f.socket, "stub")
        f.env["VIBETERM_TMUX_BIN"] = "/usr/bin/false"
        try require(try check("zh-Hans")["status"] as? String == "warn", "探测失败优先")
    }

    test("会话服务：进程编号已复用时不认成原先的服务", requiresTmux: true) {
        let f = try Fixture(), record = f.root + "/state/server-origin.json"
        try require(try run(f.host, ["server-start"], env: f.env).code == 0, "启动")
        var row = try json(String(contentsOfFile: record, encoding: .utf8))
        guard let micro = row["process_micro"] as? Int else { throw Failure("启动时间") }
        row["process_micro"] = micro + 1
        try writeText(record, try encoded(row))
        let reused = try f.result(f.rpc("hello"))["server"] as? [String:Any]
        try require(reused?["running"] as? Bool == true && reused?["origin"] as? String == "unknown", "同秒进程也不能沿用来源")
        row["process_micro"] = nil
        row["process_start"] = nil
        try writeText(record, try encoded(row))
        let legacy = try f.result(f.rpc("hello"))["server"] as? [String:Any]
        try require(legacy?["origin"] as? String == "local-terminal", "旧版有效来源可继续使用")
        row["started_at"] = "2000-01-01T00:00:00Z"
        try writeText(record, try encoded(row))
        let socket = f.socket + ".original"
        try require(rename(f.socket, socket) == 0, "只在隔离目录暂移连接文件")
        defer { _ = rename(socket, f.socket) }
        let s = try f.result(f.rpc("hello"))["server"] as? [String:Any]
        try require(s?["status"] as? String == "stopped", "不能接入后来才开始的同号进程")
    }

    test("会话服务：重启后遗留的异常进程编号不使助手退出") {
        let f = try Fixture(), record = f.root + "/state/server-origin.json"
        try writeText(record, try encoded(["server_pid":Int.max, "origin":"local-terminal", "started_at":"2026-12-27T00:00:00Z"]))
        f.env.removeValue(forKey: "VIBETERM_TMUX_BIN")
        let s = try f.result(f.rpc("hello"))["server"] as? [String:Any]
        try require(s?["running"] as? Bool == false, "PID 已失效")
    }

    test("0.28.0 会话服务自己停了：App 只重启见过在跑、没被主动停止的，10 分钟最多 3 次") {
        var keeper = ServiceKeeper()
        func ask(_ status: String, _ at: Double, installed: Bool = true, stopped: Bool = false) -> Bool {
            keeper.shouldStart(status: status, installed: installed, stoppedByOwner: stopped, uptime: at)
        }
        try require(!ask("stopped", 0), "没见过它在跑（例如留给终端登录项）")
        try require(!ask("running", 1) && !ask("timed_out", 2) && !ask("failed", 3), "慢或读不到不是停止")
        try require(!ask("stopped", 4, stopped: true) && !ask("stopped", 5, installed: false), "主动停止 / 没装好")
        try require(ask("stopped", 6) && ask("stopped", 50) && ask("stopped", 100) && !ask("stopped", 150), "最多 3 次")
        try require(ask("stopped", 700), "过了 10 分钟再试")
    }
}
