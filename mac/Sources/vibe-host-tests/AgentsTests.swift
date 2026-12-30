import Foundation
import Darwin
import VibeHostCore

// Kimi Code and MiniMax Code (helper 0.33.0). The records have the shapes of real Kimi Code 2.11.0
// and MiniMax Code 0.9.2 files (captured 2026-12-27 against a local stand-in for the model); the
// screens are theirs (KimiMiniMaxScreens.swift). The end-to-end cases run fakes that leave the
// same files and call the hooks the helper installed. No real account was used.

private let kimiID = "session_0000abcd-1234-4000-8abc-000000000001"
private let kimiOther = "session_0000abcd-1234-4000-8abc-000000000002"
private let minimaxID = "mvs_47878806370a4ce3b1cd58079e162b2c"
private let minimaxOther = "mvs_a44127f862444a82986011216f77cbee"

private func lines(_ records: [[String: Any]]) throws -> String {
    try records.map { try encoded($0) }.joined(separator: "\n") + "\n"
}
private func kimiRecords(_ prompt: String = "看看有哪些文件") -> [[String: Any]] {
    func event(_ e: [String: Any], _ t: Int) -> [String: Any] { ["type": "context.append_loop_event", "agentId": "main", "event": e, "time": 1_798_309_183_000 + t] }
    return [
        ["type": "metadata", "protocol_version": "1.5"],
        ["type": "context.append_message", "agentId": "main", "time": 1_798_309_179_308,
         "message": ["role": "user", "content": [["type": "text", "text": prompt]], "toolCalls": [], "origin": ["kind": "user"]]],
        ["type": "context.append_message", "agentId": "main", "time": 1_798_309_179_309,
         "message": ["role": "user", "content": [["type": "text", "text": "<system-reminder>\nToday's date\n</system-reminder>"]], "origin": ["kind": "injection"]]],
        event(["type": "step.begin", "step": 1], 1),
        event(["type": "content.part", "part": ["type": "think", "think": "先列文件"]], 2),
        event(["type": "content.part", "part": ["type": "text", "text": "我来处理。"]], 3),
        event(["type": "tool.call", "toolCallId": "call_14", "name": "Bash", "args": ["command": "ls", "description": "List"]], 4),
        event(["type": "tool.result", "toolCallId": "call_14", "result": ["output": "hello.txt\n", "isError": false]], 5),
        event(["type": "tool.call", "toolCallId": "call_15", "name": "AskUserQuestion", "args": ["questions": [
            ["question": "用哪种颜色？", "header": "颜色", "options": [["label": "红色", "description": "暖"], ["label": "蓝色", "description": "冷"]]]]]], 6),
        event(["type": "tool.result", "toolCallId": "call_15", "result": ["output": "{\"answers\":{\"用哪种颜色？\":\"蓝色\"}}", "isError": false]], 7),
        ["type": "context.append_loop_event", "agentId": "sub-1", "event": ["type": "content.part", "part": ["type": "text", "text": "子任务的话"]], "time": 1_798_309_183_008],
        event(["type": "content.part", "part": ["type": "text", "text": "好了。"]], 9),
        ["type": "turn.ended", "agentId": "main", "turnId": 0, "reason": "completed", "time": 1_798_309_183_872],
        ["type": "turn.ended", "agentId": "main", "turnId": 1, "reason": "failed", "error": ["message": "quota exceeded"], "time": 1_798_309_183_900],
    ]
}
private func minimaxRecords(_ prompt: String = "看看有哪些文件") -> [[String: Any]] {
    let front = "<system-reminder>\n<agent-context>\n  sessionId: x\n</agent-context>\n</system-reminder>\n\n"
    func say(_ m: [String: Any], _ t: Int) -> [String: Any] { ["message_id": "m\(t)", "message": m.merging(["timestamp": 1_798_309_219_000 + t]) { $1 }] }
    return [
        say(["role": "user", "content": [["type": "text", "text": front + prompt]],
             "canonicalTextRange": ["startOffset": front.utf16.count, "endOffset": front.utf16.count + prompt.utf16.count]], 1),
        say(["role": "assistant", "content": [["type": "thinking", "thinking": "先列文件"], ["type": "text", "text": "我来处理。"],
             ["type": "toolCall", "id": "call_1", "name": "run_code", "arguments": ["code": "await bash({command: 'ls'})", "description": "List"]]]], 2),
        say(["role": "toolResult", "toolCallId": "call_1", "toolName": "run_code",
             "content": [["type": "text", "text": "{\"status\":\"ok\",\"output\":\"hello.txt\"}"]]], 3),
        say(["role": "assistant", "content": [["type": "toolCall", "id": "call_2", "name": "ask_user", "arguments": ["title": "颜色", "steps": [
             ["id": "c", "question": "用哪种颜色？", "type": "single_select", "options": [["label": "红色", "value": "red"], ["label": "蓝色", "value": "blue"]]]]]]]], 4),
        say(["role": "user", "content": [["type": "text", "text": front + "<questionnaire-response>\n  <mode>questionnaire</mode>\n</questionnaire-response>\n\nQ: 用哪种颜色？  \nA: 蓝色"]],
             "canonicalTextRange": ["startOffset": 504, "endOffset": 504]], 5),
        say(["role": "assistant", "content": [["type": "text", "text": "好了。"]], "stopReason": "error", "errorMessage": "quota exceeded"], 6),
    ]
}
private func roles(_ messages: [[String: Any]]) -> [String] { messages.map { $0["role"] as? String ?? "" } }
private func text(_ message: [String: Any]?) -> String { message?["text"] as? String ?? "" }

/// A stand-in that does what the real program does around a conversation: read its hooks from its
/// own settings, keep its record, name itself as the holder, and run the hooks.
private func fakeAgent(_ agent: String, records: String) -> String {
    """
    #!/usr/bin/python3
    import base64, json, os, re, subprocess, sys, time
    agent, home = "\(agent)", os.path.expanduser("~")
    log = open(home + "/fake.log", "a"); log.write(json.dumps({"argv": sys.argv[1:], "keys": [k for k in os.environ if k.endswith("_API_KEY") or k.endswith("_BASE_URL")]}) + "\\n"); log.close()
    first = "\(agent == "kimi" ? kimiID : minimaxID)"
    cid = sys.argv[sys.argv.index("--session") + 1] if "--session" in sys.argv else first
    if os.path.exists(home + "/opens-another"): cid = first[:-1] + "0"
    body = open("\(records)").read()
    def hooks():
        if agent == "kimi":
            out = {}
            for part in open(home + "/.kimi-code/config.toml").read().split("[[hooks]]")[1:]:
                f = dict(re.findall(r'^(event|command) = (".*")$', part, re.M))
                out[json.loads(f["event"])] = json.loads(f["command"])
            return out
        d = json.load(open(home + "/.minimax/hooks.json"))
        return {k: v[-1]["hooks"][0]["command"] for k, v in d["hooks"].items()} if d["enabled"] is True else {}
    H = hooks()
    def fire(event, **more):
        body = {"hook_event_name": event, "session_id": cid, "cwd": os.getcwd(), **more}
        if agent == "kimi": body["agent_id"] = "main"
        r = subprocess.run(["/bin/sh", "-c", H[event]], input=json.dumps(body), text=True, capture_output=True,
            env=None if agent == "kimi" else {k: os.environ[k] for k in ("HOME", "PATH")})   # MiniMax Code passes no session variables on
        if r.returncode or r.stdout: open(home + "/fake.log", "a").write("HOOK %s %r\\n" % (event, (r.returncode, r.stdout, r.stderr)))
    held = None
    def begin(name):
        global cid, held; cid = name
        if agent == "kimi":
            d = home + "/.kimi-code/sessions/wd_x_61696d245823/" + cid
            os.makedirs(d + "/agents/main", exist_ok=True); os.makedirs(d + "/presence", exist_ok=True)
            if held: os.unlink(held)
            held = d + "/presence/%d-1.json" % os.getpid(); open(held, "w").write("{}")
            path = d + "/agents/main/wire.jsonl"
        else:
            data = home + "/.minimax/v2"
            d = data + "/sessions/2026/12/27/02-20-19-443-session_" + base64.b64encode(cid.encode()).decode()
            os.makedirs(d, exist_ok=True); path = d + "/messages.jsonl"
            if not held:   # as the real one: its database stays open
                os.makedirs(data + "/sqlite", exist_ok=True)
                held = open(data + "/sqlite/runtime-state.sqlite", "a")
        if not os.path.exists(path): open(path, "w").write(body)
        fire("SessionStart", source="startup")
    begin(cid); print("fake ready", flush=True)
    def draw(name): print("\\033[2J\\033[H" + open(os.path.dirname("\(records)") + "/" + name).read(), end="", flush=True)
    prompt = lambda t: [{"type": "text", "text": t}] if agent == "kimi" else t
    for line in sys.stdin:
        line = line.strip()
        if line == "work": fire("UserPromptSubmit", prompt=prompt("work"))
        elif line == "approve": fire("PermissionRequest", tool_name="Bash", tool_input={"command": "ls"}); draw("approval"); continue
        elif line == "ask": fire("PreToolUse", tool_name="AskUserQuestion" if agent == "kimi" else "ask_user", tool_input={}); draw("question"); continue
        elif line == "stop": fire("Stop", response_text="做完了", last_assistant_message="做完了")
        elif line == "interrupt":
            if agent == "kimi": fire("Interrupt")
            else: print("\\033]2;Stopped | proj | MCode\\007", end="", flush=True)
        elif line == "nested":
            # The same program run by the agent itself: its hooks are not this session's.
            mine, cid = cid, first[:-1] + "1"
            code = "import subprocess,sys; subprocess.run(['/bin/sh','-c',sys.argv[1]], input=sys.argv[2], text=True)"
            for event in ("SessionStart", "Stop"):
                subprocess.run([sys.executable, "-c", code, H[event], json.dumps({"session_id": cid, "hook_event_name": event, "source": "startup", "cwd": os.getcwd()})])
            cid = mine
        elif line == "new": begin("\(agent == "kimi" ? kimiOther : minimaxOther)"); fire("UserPromptSubmit", prompt=prompt("new"))
        elif line == "quit": break
        print("\\033[2J\\033[Hdone " + line, flush=True)
    if agent == "kimi": os.unlink(held)
    """
}

@MainActor func agentsTests() {
    test("0.33.0 启动命令：原有三种不变，Kimi / MiniMax 清掉别家的密钥，未知工具不启动") {
        for login in [false, true] {
            try require(agentLaunchCommand(agent: "claude", login: login).contains("claude"), "claude")
            for (agent, binary) in [("kimi", "kimi"), ("minimax", "mcode")] {
                let c = agentLaunchCommand(agent: agent, login: login)
                try require(c.hasPrefix("unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL CLAUDE_CODE_OAUTH_TOKEN OPENAI_API_KEY ")
                            && c.contains(agent == "kimi" ? " MINIMAX_API_KEY" : " KIMI_API_KEY MOONSHOT_API_KEY") && c.hasSuffix("exec \(binary) \"$@\""), "\(agent)：\(c)")
            }
        }
        try require(agentLaunchCommand(agent: "claude", login: false) == "exec claude \"$@\"", "Claude 启动命令被改动")
        try require(agentLaunchCommand(agent: "codex", login: false) == "exec codex --no-alt-screen \"$@\"", "Codex 启动命令被改动")
        try require(agentLaunchCommand(agent: "codex", login: true) == "exec codex login --device-auth \"$@\"", "Codex 登录命令被改动")
        try require(!agentLaunchCommand(agent: "nope", login: false).contains("codex"), "未知工具不能落到 Codex")
        let f = try Fixture()
        try require(f.error(try f.rpc("create", ["agent": "nope", "cwd": f.home, "allow_background_server": true])) == "invalid_agent", "未知工具应拒绝")
    }

    test("0.33.0 Kimi 对话记录：完整与精简两种模式") {
        let jsonl = try lines(kimiRecords())
        let detail = TranscriptProbe.parse(agent: "kimi", jsonl: jsonl, detail: true)
        try require(roles(detail) == ["user", "thinking", "assistant", "tool", "result", "question", "result", "assistant", "note"], "\(roles(detail))")
        try require(text(detail[0]) == "看看有哪些文件" && text(detail[3]) == "Bash：ls" && text(detail[4]) == "hello.txt" && detail[4]["call"] as? String == detail[3]["call"] as? String, "\(detail[3...4])")
        let questions = detail[5]["questions"] as? [[String: Any]] ?? []
        try require(questions.first?["question"] as? String == "用哪种颜色？" && (questions.first?["options"] as? [Any])?.count == 2, "\(questions)")
        try require(text(detail[8]).contains("quota exceeded"), "失败原因要显示")
        let plain = TranscriptProbe.parse(agent: "kimi", jsonl: jsonl)
        try require(roles(plain) == ["user", "assistant", "tool", "question", "assistant", "note"], "\(roles(plain))")
        let ids = Dictionary(detail.map { ($0["id"] as? String ?? "", $0["role"] as? String ?? "") }, uniquingKeysWith: { a, _ in a })
        for m in plain { try require(ids[m["id"] as? String ?? "-"] == m["role"] as? String, "两种模式 id 相同") }
    }

    test("0.33.0 MiniMax 对话记录：只留用户自己的话，答题去掉内部表单") {
        let jsonl = try lines(minimaxRecords("看看 😀 有哪些文件"))
        let detail = TranscriptProbe.parse(agent: "minimax", jsonl: jsonl, detail: true)
        try require(roles(detail) == ["user", "thinking", "assistant", "tool", "result", "question", "user", "assistant", "note"], "\(roles(detail))")
        try require(text(detail[0]) == "看看 😀 有哪些文件", text(detail[0]))
        try require(text(detail[4]) == "hello.txt" && (detail[3]["detail"] as? String ?? "").contains("await bash"), "\(detail[3...4])")
        try require(text(detail[6]).hasPrefix("Q: 用哪种颜色？") && !text(detail[6]).contains("<"), text(detail[6]))
        try require(text(detail[8]).contains("quota exceeded"), "失败原因要显示")
        try require(roles(TranscriptProbe.parse(agent: "minimax", jsonl: jsonl)) == ["user", "assistant", "tool", "question", "user", "assistant", "note"], "精简模式")
        try require(TranscriptProbe.parse(agent: "nope", jsonl: jsonl).isEmpty, "未知工具不解析")
    }

    test("0.33.0 等待选择：真实屏幕（手机宽与电脑宽）") {
        typealias S = KimiMiniMaxScreens
        for (name, screen) in [("kimiApproval", S.kimiApproval), ("kimiApprovalNarrow", S.kimiApprovalNarrow), ("kimiQuestion", S.kimiQuestion), ("kimiReview", S.kimiReview),
                               ("minimaxApproval", S.minimaxApproval), ("minimaxApprovalNarrow", S.minimaxApprovalNarrow), ("minimaxDeny", S.minimaxDeny),
                               ("minimaxQuestion", S.minimaxQuestion), ("minimaxQuestionWide", S.minimaxQuestionWide)] {
            try require(ScreenProbe.choiceFooterVisible(screen), "应识别 \(name)")
            try require(!ScreenProbe.choiceFooterVisible(screen + "\n" + String(repeating: "  后来的输出\n", count: 5)), "只看屏幕末尾：\(name)")
        }
        for screen in [S.kimiIdle, S.minimaxIdle] { try require(!ScreenProbe.choiceFooterVisible(screen), "空闲画面不算等待") }
    }

    test("0.33.0 hook 文件：只加自己的，保留用户内容，重复执行不变，写法不认识就不动") {
        let home = "/Users/dev"
        let mine = "# my settings\ndefault_model = \"kimi-code/k2\"\n\n[providers.kimi]\ntype = \"kimi\"\n\n[[hooks]]\nevent = \"Stop\"\ncommand = \"say done\"\n"
        guard let one = AgentHookProbe.kimi(mine, home: home) else { throw Failure("应写入") }
        try require(one.hasPrefix(mine) && one.components(separatedBy: "[[hooks]]").count == 11, "保留原文并加 9 条：\(one)")
        try require(AgentHookProbe.kimi(one, home: home) == nil, "第二次不变")
        try require(AgentHookProbe.kimi("", home: home)?.contains("notify --agent kimi --event Interrupt") == true, "空文件")
        for odd in ["hooks = []\n", "[hooks]\nx = 1\n", "\"hooks\" = [{event = \"Stop\"}]\n", "hooks.x = 1\n", "\"\\u0068ooks\" = []\n"] { try require(AgentHookProbe.kimi(odd, home: home) == nil, "不动：\(odd)") }

        guard let fresh = AgentHookProbe.minimax("", home: home) else { throw Failure("应写入") }
        let f = try json(fresh)
        try require(f["enabled"] as? Bool == true && (f["hooks"] as? [String: Any])?.count == 6, fresh)
        try require(AgentHookProbe.minimax(fresh, home: home) == nil, "第二次不变")
        let own = "{\"enabled\": true, \"other\": 3, \"hooks\": {\"Stop\": [{\"hooks\": [{\"type\": \"command\", \"command\": \"say done\"}]}]}}"
        let merged = try json(AgentHookProbe.minimax(own, home: home) ?? "{}")
        try require(merged["other"] as? Int == 3 && ((merged["hooks"] as? [String: Any])?["Stop"] as? [Any])?.count == 2, "\(merged)")
        for off in ["{\"enabled\": false, \"hooks\": {}}", "{\"hooks\": {\"Stop\": [{\"hooks\": []}]}}", "not json", "[]"] { try require(AgentHookProbe.minimax(off, home: home) == nil, "不动：\(off)") }
    }

    for agent in ["kimi", "minimax"] {
        test("0.33.0 \(agent)：新建、状态、对话、换对话、继续（假程序走完整流程）", requiresTmux: true) {
            let f = try Fixture()
            // An operator may have both CLIs on PATH already. Keep the "not installed"
            // half of this test in its empty home, then exercise the real installer paths.
            f.env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
            f.env["ZDOTDIR"] = f.home
            for key in ["KIMI_CODE_HOME", "MINIMAX_DATA_DIR"] { f.env.removeValue(forKey: key) }
            for file in [".zprofile", ".bash_profile", ".profile"] {
                try writeText(f.home + "/" + file, "export PATH=/usr/bin:/bin:/usr/sbin:/sbin\n")
            }
            try FileManager.default.createDirectory(atPath: f.home + "/.local/share/vibeterm/bin", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: f.home + "/.local/share/vibeterm/bin/vibe-host", withDestinationPath: f.host)
            let script = f.root + "/fake", records = f.root + "/records.jsonl"
            try lines(agent == "kimi" ? kimiRecords() : minimaxRecords()).write(toFile: records, atomically: true, encoding: .utf8)
            try fakeAgent(agent, records: records).write(toFile: script, atomically: true, encoding: .utf8); _ = chmod(script, 0o755)
            typealias S = KimiMiniMaxScreens
            for (name, screen) in [("approval", agent == "kimi" ? S.kimiApproval : S.minimaxApproval), ("question", agent == "kimi" ? S.kimiQuestion : S.minimaxQuestion)] {
                try screen.write(toFile: f.root + "/" + name, atomically: true, encoding: .utf8)
            }
            let bare = try f.result(f.rpc("hello")), found = (bare["agents"] as? [String: [String: Any]])?[agent]
            try require(found?["found"] as? Bool == false && (bare["features"] as? [String])?.contains(agent) == true, "没装时如实说：\(bare["agents"] ?? "")")
            // Where the official installer puts it: found, started and resumed by the real command line.
            let bin = f.home + (agent == "kimi" ? "/.kimi-code/bin/kimi" : "/.minimax-code/bin/mcode")
            try FileManager.default.createDirectory(atPath: (bin as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: bin, withDestinationPath: script)
            try? FileManager.default.removeItem(atPath: f.root + "/state/agents.json")
            let there = (try f.result(f.rpc("hello"))["agents"] as? [String: [String: Any]])?[agent]
            try require(there?["found"] as? Bool == true, "装好后应找到：\(there ?? [:])")
            f.env["ANTHROPIC_API_KEY"] = "test-not-a-key"
            // The program's own folder keeps its permissions.
            let settings = f.home + (agent == "kimi" ? "/.kimi-code" : "/.minimax")
            try FileManager.default.createDirectory(atPath: settings, withIntermediateDirectories: true); _ = chmod(settings, 0o755)
            let made = try f.create(agent), id = made["id"] as! String
            try require((try FileManager.default.attributesOfItem(atPath: settings)[.posixPermissions] as? Int) == 0o755, "不改目录权限")
            func session() throws -> [String: Any] {
                (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []).first { $0["id"] as? String == id } ?? [:]
            }
            func until(_ what: String, _ check: () throws -> Bool) throws {
                for _ in 0..<80 { if try check() { return }; usleep(100_000) }
                throw Failure("\(what)：\(try session()) \((try? String(contentsOfFile: f.home + "/fake.log", encoding: .utf8)) ?? "")")
            }
            func type(_ line: String) throws { _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "-l", line]); _ = try f.tm(["send-keys", "-t", "=" + tmuxName(id) + ":", "Enter"]) }
            func conversation() throws -> [String: Any]? { let r = try f.rpc("transcript", ["id": id, "detail": true]); return r["ok"] as? Bool == true ? try f.result(r) : nil }
            try until("读到对话") { try conversation() != nil }
            let first = try conversation()!
            try require(first["agent"] as? String == agent && text((first["messages"] as? [[String: Any]])?.first) == "看看有哪些文件", "\(first)")
            try type("work"); try until("在工作") { try session()["activity"] as? String == "working" }
            try type("nested"); try until("嵌套运行结束") { try f.tm(["capture-pane", "-p", "-t", "=" + tmuxName(id) + ":"]).out.contains("done nested") }
            try require(try session()["activity"] as? String == "working", "嵌套运行不改这个会话的状态")
            // Nor one in another pane of the session.
            let payload = f.root + "/pane.json"
            try encoded(["session_id": agent == "kimi" ? kimiID : minimaxID, "hook_event_name": "Stop"]).write(toFile: payload, atomically: true, encoding: .utf8)
            _ = try f.tm(["split-window", "-d", "-t", "=" + tmuxName(id) + ":", "/bin/sh", "-c", "'\(f.host)' notify --agent \(agent) --event Stop < \(payload); echo $? > \(f.root)/pane.done; sleep 1"])
            try until("分屏里的运行结束") { FileManager.default.fileExists(atPath: f.root + "/pane.done") }
            try require(try session()["activity"] as? String == "working", "分屏里的另一个实例不改这个会话的状态")
            try until("分屏关闭") { try session()["panes"] as? Int == 1 || (try f.tm(["list-panes", "-t", "=" + tmuxName(id) + ":"]).out.split(separator: "\n").count == 1) || (try f.tm(["kill-pane", "-t", "=" + tmuxName(id) + ":.1"]).code == 0) }
            // Nor may one that runs inside another agent's session.
            let claude = try f.create("claude")["id"] as! String
            var inside = f.env; inside["VIBETERM_SESSION_ID"] = claude
            _ = try run(f.host, ["notify", "--agent", agent, "--event", "UserPromptSubmit"], env: inside, input: try encoded(["session_id": agent == "kimi" ? kimiID : minimaxID, "prompt": "x"]))
            try require(!FileManager.default.fileExists(atPath: f.root + "/state/conversations/" + claude + ".json"), "别的工具的会话不受影响")
            try type("approve"); try until("等批准") { try session()["activity"] as? String == "waiting" }
            try type("stop"); try until("完成") { try session()["activity"] as? String == "done" }
            try type("ask"); try until("在提问") { try session()["activity"] as? String == "waiting" }
            try type("work"); try until("又在工作") { try session()["activity"] as? String == "working" }
            try type("interrupt"); try until("中断后不再显示正在做") { try session()["activity"] == nil }
            // /new inside the program: the page follows it to the other conversation.
            try lines(agent == "kimi" ? kimiRecords("第二个对话") : minimaxRecords("第二个对话")).write(toFile: records, atomically: true, encoding: .utf8)
            try type("new"); try until("跟到新对话") { try conversation() != nil && (try String(contentsOfFile: f.home + "/fake.log", encoding: .utf8)).isEmpty == false && (try f.tm(["capture-pane", "-p", "-t", "=" + tmuxName(id) + ":"]).out.contains("done new")) }
            let folder = agent == "kimi" ? f.home + "/.kimi-code/sessions/wd_x_61696d245823/" + kimiOther + "/agents/main/wire.jsonl"
                : f.home + "/.minimax/v2/sessions/2026/12/27/02-20-19-443-session_" + Data(minimaxOther.utf8).base64EncodedString() + "/messages.jsonl"
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: folder)); try h.seekToEnd()
            let more: [String: Any] = agent == "kimi"
                ? ["type": "context.append_loop_event", "agentId": "main", "time": 1_798_309_190_000, "event": ["type": "content.part", "part": ["type": "text", "text": "只在新对话里"]]]
                : ["message_id": "z", "message": ["role": "assistant", "timestamp": 1_798_309_230_000, "content": [["type": "text", "text": "只在新对话里"]]]]
            try h.write(contentsOf: Data(try lines([more]).utf8)); try h.close()
            try until("新对话的内容") { text((try conversation()?["messages"] as? [[String: Any]])?.last) == "只在新对话里" }
            try type("quit"); try until("退出") { try session()["state"] as? String == "exited" }
            // Long ago: the record is older than the program that goes on with it.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: folder)
            // Another conversation opened instead: said so, and the ended session stays.
            FileManager.default.createFile(atPath: f.home + "/opens-another", contents: nil)
            try require(f.error(try f.rpc("create", ["agent": agent, "resume_session": id, "allow_background_server": true])) == "resume_failed", "开成别的对话不算继续")
            try FileManager.default.removeItem(atPath: f.home + "/opens-another")
            try require(try session()["state"] as? String == "exited", "原来的会话还在")
            // 继续: the new session is started on that conversation, by its own flag.
            let next = try f.result(f.rpc("create", ["agent": agent, "resume_session": id, "allow_background_server": true]))
            try require(next["agent"] as? String == agent, "\(next)")
            let log = try String(contentsOfFile: f.home + "/fake.log", encoding: .utf8)
            try until("带着对话编号启动") { try String(contentsOfFile: f.home + "/fake.log", encoding: .utf8).contains("\"--session\", \"\(agent == "kimi" ? kimiOther : minimaxOther)\"") }
            let resumed = next["id"] as? String ?? ""
            try until("继续后马上看到以前的内容") {
                let r = try f.rpc("transcript", ["id": resumed]); guard r["ok"] as? Bool == true else { return false }
                return text((try f.result(r)["messages"] as? [[String: Any]])?.last) == "只在新对话里"
            }
            try require(!log.contains("ANTHROPIC") && !log.contains("HOOK"), "别家密钥不进环境、hook 无输出：\(log)")
        }
    }
}
