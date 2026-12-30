import Foundation
import Darwin
import VibeHostCore

// Google Antigravity CLI (`agy`, helper 0.18.0). The transcript records below follow the shapes of
// real agy 1.1.14 / 1.0.x captures published by open-source integrations (MIT: autonomous-ai/
// openharness `cli/src/lib/__fixtures__/agy-session.jsonl`, entireio/cli
// `agent/antigravity/testdata/transcript_sample.jsonl`), with our own synthetic content. The end-to-end
// case runs a fake agy that holds its presence lock the way the real one does.

private let agyConversation = "0000abcd-1234-4000-8abc-000000000003"

private func agyRecords(compact: Bool = false) -> [[String: Any]] {
    // The compact transcript.jsonl re-quotes every argument value; transcript_full.jsonl does not.
    func q(_ s: String) -> String { compact ? "\"" + s.replacingOccurrences(of: "\"", with: "\\\"") + "\"" : s }
    return [
        ["step_index": 0, "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "created_at": "2026-11-26T10:00:00Z",
         "content": "<USER_REQUEST>\n列出文件，然后问我喜欢哪个颜色\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-11-26T18:00:00+08:00.\n</ADDITIONAL_METADATA>"],
        ["step_index": 1, "source": "SYSTEM", "type": "CONVERSATION_HISTORY", "status": "DONE", "created_at": "2026-11-26T10:00:00Z"],
        ["step_index": 2, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-11-26T10:00:01Z",
         "thinking": "**Listing files**\n\nFirst the directory.",
         "tool_calls": [["name": "run_command", "args": ["CommandLine": q("ls -la"), "Cwd": q("/Users/dev/proj"), "toolAction": q("Listing files"), "toolSummary": q("List")]],
                        ["name": "view_file", "args": ["AbsolutePath": q("/Users/dev/proj/README.md"), "toolAction": q("Reading README")]]]],
        ["step_index": 3, "source": "MODEL", "type": "RUN_COMMAND", "status": "DONE", "exit_code": 0, "created_at": "2026-11-26T10:00:02Z",
         "content": "Created At: 2026-11-26T18:00:02+08:00\nCompleted At: 2026-11-26T18:00:02+08:00\n\nThe command exited with code 0.\nOutput:\nREADME.md\n"],
        ["step_index": 4, "source": "MODEL", "type": "ERROR_MESSAGE", "status": "DONE", "created_at": "2026-11-26T10:00:02Z",
         "content": "Created At: 2026-11-26T18:00:02+08:00\nCompleted At: 2026-11-26T18:00:02+08:00\nPermission denied for read_file."],
        ["step_index": 5, "source": "SYSTEM", "type": "CHECKPOINT", "status": "DONE", "created_at": "2026-11-26T10:00:03Z",
         "content": "{{ CHECKPOINT 0 }}\n **The earlier parts of this conversation have been truncated…**"],
        ["step_index": 6, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-11-26T10:00:04Z",
         "tool_calls": [["name": "ask_question", "args": ["questions": [["is_multi_select": false, "options": ["Red", "Green", "Blue"], "question": "Which colour do you prefer?"]],
                                                         "toolAction": q("Asking")]]]],
        ["step_index": 7, "source": "MODEL", "type": "ASK_QUESTION", "status": "DONE", "created_at": "2026-11-26T10:00:20Z",
         "content": "Created At: 2026-11-26T18:00:04+08:00\nCompleted At: 2026-11-26T18:00:20+08:00\nA1: Blue"],
        ["step_index": 8, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-11-26T10:00:21Z", "content": "你选了 **Blue**。"],
        ["step_index": 9, "source": "SYSTEM", "type": "SYSTEM_MESSAGE", "status": "DONE", "created_at": "2026-11-26T10:00:22Z",
         "content": "The following is a <SYSTEM_MESSAGE> not actually sent by the user."],
        ["step_index": 10, "source": "SYSTEM", "type": "CHECKPOINT", "status": "DONE", "created_at": "2026-11-26T10:05:00Z",
         "content": "{{ CHECKPOINT 1 }}\n summary"],
    ]
}

private func jsonl(_ records: [[String: Any]]) throws -> String {
    try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) }.joined(separator: "\n") + "\n"
}

@MainActor func agyTests() {
    test("0.18.0 agy：hello 带 agy 功能与 agents.agy，create 收 agy") {
        let f = try Fixture()
        let hello = try f.result(f.rpc("hello"))
        try require((hello["features"] as? [String] ?? []).contains("agy"), "hello.features 缺 agy")
        try require((hello["agents"] as? [String: Any])?["agy"] is [String: Any], "hello.agents 缺 agy：\(hello["agents"] ?? "")")
        try require(((hello["agents"] as? [String: Any])?["claude"] as? [String: Any])?["found"] is Bool, "旧的 agents.claude 照旧")
        try require(f.error(try f.rpc("create", ["agent": "gemini", "allow_background_server": true])) == "invalid_agent", "未知工具照旧拒绝")
    }

    test("0.18.0 agy：官方安装脚本的 ~/.local/bin/agy 不在登录 shell 的 PATH 里也算装了，且不多跑交互 shell") {
        let f = try Fixture()
        try FileManager.default.createDirectory(atPath: f.home + "/.local/bin", withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(toFile: f.home + "/.local/bin/agy", atomically: true, encoding: .utf8)
        _ = chmod(f.home + "/.local/bin/agy", 0o755)
        let agy = (try f.result(f.rpc("hello"))["agents"] as? [String: [String: Any]])?["agy"]
        try require(agy?["found"] as? Bool == true && agy?["via"] as? String == "path", "按安装位置找到：\(agy ?? [:])")
    }

    test("0.18.0 agy：transcript_full 的步骤读成对话（用户、思考、工具、结果按位置配对、提问、压缩）") {
        let text = try jsonl(agyRecords())
        let detail = TranscriptProbe.parse(agent: "agy", jsonl: text, detail: true)
        let roles = detail.map { $0["role"] as? String ?? "" }
        try require(roles == ["user", "thinking", "tool", "tool", "result", "result", "question", "result", "assistant", "note"], "角色序列：\(roles)")
        try require(detail[0]["text"] as? String == "列出文件，然后问我喜欢哪个颜色", "只取 <USER_REQUEST>：\(detail[0])")
        try require(detail[2]["text"] as? String == "Bash：ls -la" && detail[2]["tool"] as? String == "run_command", "命令行：\(detail[2])")
        try require(detail[3]["text"] as? String == "Read：/Users/dev/proj/README.md" && detail[3]["files"] as? [String] == ["/Users/dev/proj/README.md"], "读文件带路径：\(detail[3])")
        try require(detail[4]["call"] as? String == detail[2]["call"] as? String && (detail[4]["text"] as? String)?.hasPrefix("The command exited with code 0.") == true,
                    "第一个结果配第一个调用、去掉 Created At：\(detail[4])")
        try require(detail[5]["call"] as? String == detail[3]["call"] as? String && detail[5]["error"] as? Bool == true, "ERROR_MESSAGE 配第二个调用并标错：\(detail[5])")
        let questions = detail[6]["questions"] as? [[String: Any]]
        try require(detail[6]["text"] as? String == "Which colour do you prefer?" && (questions?.first?["options"] as? [[String: Any]])?.compactMap { $0["label"] as? String } == ["Red", "Green", "Blue"],
                    "ask_question 与 AskUserQuestion 同形：\(detail[6])")
        try require(detail[7]["text"] as? String == "A1: Blue", "回答：\(detail[7])")
        try require(detail[8]["text"] as? String == "你选了 **Blue**。", "回复：\(detail[8])")
        try require(detail[9]["text"] as? String == "对话已压缩（上文仍可查看）", "CHECKPOINT 0 不算压缩，1 才算：\(detail[9])")
        let ids = detail.compactMap { $0["id"] as? String }
        try require(Set(ids).count == ids.count, "id 不重复：\(ids)")

        let plain = TranscriptProbe.parse(agent: "agy", jsonl: text)
        try require(plain.map { $0["role"] as? String ?? "" } == ["user", "tool", "tool", "question", "assistant", "note"], "不带 detail：\(plain.map { $0["role"] as? String ?? "" })")
        // An entry keeps its id with and without detail (the phone keys its rows on it).
        let detailIDs = Dictionary(detail.compactMap { m in (m["id"] as? String).map { ($0, m["role"] as? String ?? "") } }, uniquingKeysWith: { a, _ in a })
        for m in plain { try require(detailIDs[m["id"] as? String ?? ""] == m["role"] as? String, "同一条在两种模式下 id 相同：\(m)") }

        let compact = TranscriptProbe.parse(agent: "agy", jsonl: try jsonl(agyRecords(compact: true)), detail: true)
        try require(compact[2]["text"] as? String == "Bash：ls -la" && compact[3]["files"] as? [String] == ["/Users/dev/proj/README.md"], "精简文件的双重引号参数：\(compact[2])")
        let merged = TranscriptProbe.merged(agent: "agy", jsonl: text)
        try require(merged.first(where: { $0["role"] as? String == "tool" })?["text"] as? String == "Bash：ls -la\nRead：/Users/dev/proj/README.md", "相邻工具合成一条：\(merged)")
    }

    test("0.18.0 agy：会话里的 agy 进程握着 presence 锁 → transcript 读它的对话") {
        let f = try Fixture()
        let script = f.root + "/fake-agy"
        // Like the real agy: flock <home>/presence/<id>.lock for the life of the conversation and
        // write brain/<id>/.system_generated/logs/transcript_full.jsonl.
        let records = try jsonl(agyRecords())
        try """
        #!/usr/bin/python3
        import fcntl, os, sys, time
        home = os.path.expanduser("~/.gemini/antigravity-cli")
        cid = "\(agyConversation)"
        os.makedirs(home + "/presence", exist_ok=True)
        other = open(home + "/presence/00000000-0000-4000-8000-000000000000.lock.tmp", "w")
        lock = open(home + "/presence/" + cid + ".lock", "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
        logs = home + "/brain/" + cid + "/.system_generated/logs"
        os.makedirs(logs, exist_ok=True)
        if os.environ.get("AGY_TEST_WRITE", "1") == "1":
            with open(logs + "/transcript_full.jsonl", "w") as out:
                out.write(sys.stdin.read() if False else open(os.environ["AGY_TEST_RECORDS"]).read())
        print("Antigravity CLI (fake)", flush=True)
        time.sleep(600)
        """.write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755)
        try records.write(toFile: f.root + "/records.jsonl", atomically: true, encoding: .utf8)
        f.env["AGY_TEST_RECORDS"] = f.root + "/records.jsonl"
        f.env["VIBETERM_AGENT_OVERRIDE_agy"] = script
        let made = try f.create("agy")
        try require(made["agent"] as? String == "agy", "会话的 agent 是 agy：\(made)")
        let id = made["id"] as! String
        var reply: [String: Any] = [:]
        for _ in 0..<50 {
            let r = try f.rpc("transcript", ["id": id, "detail": true])
            if r["ok"] as? Bool == true { reply = try f.result(r); break }
            usleep(100_000)
        }
        try require(reply["agent"] as? String == "agy", "transcript 的 agent：\(reply)")
        let messages = reply["messages"] as? [[String: Any]] ?? []
        try require(messages.first?["text"] as? String == "列出文件，然后问我喜欢哪个颜色" && messages.last?["role"] as? String == "note", "读到对话：\(messages.map { $0["role"] ?? "" })")
        // The delta cursor works as for the others: nothing new → unchanged.
        if let cursor = reply["cursor"] as? String {
            let again = try f.result(f.rpc("transcript", ["id": id, "detail": true, "since": cursor]))
            try require((again["messages"] as? [[String: Any]] ?? []).isEmpty, "没有新内容时增量为空：\(again)")
            // 0.18.1: a command still running when the phone polls: its result comes in a later
            // delta that holds only the result line, and must still be paired with that call.
            let file = f.root + "/h/.gemini/antigravity-cli/brain/" + agyConversation + "/.system_generated/logs/transcript_full.jsonl"
            func append(_ record: [String: Any]) throws {
                let h = try FileHandle(forWritingTo: URL(fileURLWithPath: file)); defer { try? h.close() }
                try h.seekToEnd(); try h.write(contentsOf: Data(try jsonl([record]).utf8))
            }
            try append(["step_index": 11, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-11-26T10:06:00Z",
                        "tool_calls": [["name": "run_command", "args": ["CommandLine": "sleep 30 && make"]]]])
            let call = try f.result(f.rpc("transcript", ["id": id, "detail": true, "since": again["cursor"] as? String ?? cursor]))
            let tool = (call["messages"] as? [[String: Any]] ?? []).first { $0["role"] as? String == "tool" }
            try require(tool?["call"] is String, "增量里有这次调用：\(call)")
            try append(["step_index": 12, "source": "MODEL", "type": "RUN_COMMAND", "status": "DONE", "created_at": "2026-11-26T10:06:30Z",
                        "content": "The command exited with code 0.\nOutput:\nbuilt\n"])
            let late = try f.result(f.rpc("transcript", ["id": id, "detail": true, "since": call["cursor"] as! String]))
            let results = (late["messages"] as? [[String: Any]] ?? [])
            try require(results.count == 1 && results[0]["role"] as? String == "result" && results[0]["call"] as? String == tool?["call"] as? String
                        && (results[0]["text"] as? String ?? "").contains("built"), "后到的结果配上原来的调用、且不重复旧条目：\(results)")
        }

        // Before the first prompt there is no transcript: unavailable, as for Claude Code.
        f.env["AGY_TEST_WRITE"] = "0"
        let fresh = f.root + "/h/.gemini/antigravity-cli/brain/" + agyConversation
        try? FileManager.default.removeItem(atPath: fresh)
        let quiet = try f.create("agy")
        usleep(800_000)
        try require(f.error(try f.rpc("transcript", ["id": quiet["id"] as! String])) == "transcript_unavailable", "还没说话：transcript_unavailable")
    }
}
