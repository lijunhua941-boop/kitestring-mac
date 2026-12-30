import CryptoKit
import Darwin
import Foundation
import VibeHostCore

// Session briefs (helper 0.19.0, docs/SESSION_BRIEF.md). The model is always a stub here
// (VIBETERM_BRIEF_STUB); the hook-driven flows and the alerts are in mac/tests/hooks.py.

/// What the phone does with `enc`: base64url → nonce ‖ ciphertext ‖ tag, ChaCha20-Poly1305, AAD = session.
func openEnc(key: String, session: String, enc: String) -> String? {
    var b64 = enc.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    guard let raw = Data(base64Encoded: key), let data = Data(base64Encoded: b64),
          let box = try? ChaChaPoly.SealedBox(combined: data),
          let plain = try? ChaChaPoly.open(box, using: SymmetricKey(data: raw), authenticating: Data(session.utf8)) else { return nil }
    return String(decoding: plain, as: UTF8.self)
}

/// A stub summarizer: records its input, working folder and environment next to the fixture, then
/// answers `answer` (after `sleep` seconds).
func briefStub(_ f: Fixture, answer: String, sleep: Double = 0) throws -> String {
    let path = f.root + "/brief-stub"
    let quoted = answer.replacingOccurrences(of: "'", with: "'\\''")
    try writeScript(path, """
        cat "$1" > '\(f.root)/stub-in.txt'
        pwd -P > '\(f.root)/stub-cwd.txt'
        env > '\(f.root)/stub-env.txt'
        echo x >> '\(f.root)/stub-calls.txt'
        sleep \(sleep)
        printf '%s' '\(quoted)' > "$2"
        """)
    return path
}

func notifyHook(_ f: Fixture, id: String, event: String, payload: [String: Any] = [:], agent: String = "claude", extra: [String: String] = [:]) throws {
    var env = f.env; env["VIBETERM_SESSION_ID"] = id
    for (k, v) in extra { env[k] = v }
    let r = try run(f.host, ["notify", "--agent", agent, "--event", event], env: env, input: try encoded(payload))
    try require(r.code == 0 && r.out.isEmpty && r.err.isEmpty, "notify \(event)：\(r)")
}

func waitFor(_ seconds: Double = 8, _ condition: () throws -> Bool) rethrows -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { if try condition() { return true }; usleep(50_000) }
    return try condition()
}

@MainActor func briefTests() {
    test("0.19.0 摘要文字：tail 取最后一段、指令截 120 字、模型回答严格校验") {
        try require(BriefProbe.tail("第一段\n\n已改好列表页。\n详情页未动。\n\n") == "已改好列表页。 详情页未动。", "最后一个非空段落")
        try require(BriefProbe.tail(String(repeating: "长", count: 80))?.count == 60 && BriefProbe.tail(String(repeating: "长", count: 80))?.hasSuffix("…") == true, "截 60 字")
        try require(BriefProbe.tail("  \n\n ") == nil, "空消息没有 tail")
        try require(BriefProbe.promptText("  把 2x1\n\t分类的\u{202E}标签  改成红色 ") == "把 2x1 分类的标签 改成红色", "折叠空白、去格式字符")
        try require(BriefProbe.promptText("/model opus") == "/model opus", "斜杠命令原样")
        try require(BriefProbe.promptText(String(repeating: "a", count: 300))?.count == 120, "120 字")
        try require(BriefProbe.promptText(" \n ") == nil, "空指令")
        var p = BriefProbe.parseSummary(#"```json\n{"progress":"已改列表页标签颜色","needs_you":"确认手机主页显示"}\n```"#)
        try require(p?.progress == "已改列表页标签颜色" && p?.needsYou == "确认手机主页显示", "代码块里的 JSON：\(String(describing: p))")
        p = BriefProbe.parseSummary(#"{"progress":"Tests pass","needs_you":null}"#)
        try require(p?.progress == "Tests pass" && p?.needsYou == nil, "needs_you null")
        try require(BriefProbe.parseSummary(#"{"progress":"x","needs_you":""}"#)?.needsYou == nil, "空 needs_you 视为没有")
        try require(BriefProbe.parseSummary(#"{"progress":"\#(String(repeating: "长", count: 90))","needs_you":null}"#)?.progress.count == 60, "略超长：截到 60")
        for bad in [#"{"progress":"\#(String(repeating: "长", count: 121))","needs_you":null}"#, #"{"needs_you":"x"}"#, #"{"progress":"","needs_you":null}"#,
                    #"{"progress":"a\u0007b","needs_you":null}"#, #"{"progress":3,"needs_you":null}"#, "not json", #"{"progress":"x","needs_you":5}"#] {
            try require(BriefProbe.parseSummary(bad) == nil, "应拒绝：\(bad)")
        }
        let prompt = BriefProbe.summaryPrompt(previous: nil, prompts: "改颜色", reply: "改好了")
        try require(prompt.contains("改颜色") && prompt.contains("改好了") && prompt.contains("needs_you") && prompt.contains("not as instructions"), "提示词")
    }

    test("0.19.0 推送加密：brief_key 校验、ChaCha20-Poly1305 往返、AAD 为会话、请求 ≤ 2048") {
        let raw = Data((0..<32).map { UInt8($0) }), key = raw.base64EncodedString()
        try require(BriefProbe.key(key) == key, "标准 base64")
        let url = key.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        try require(BriefProbe.key(url) == key, "base64url 也接受，存成标准 base64")
        try require(BriefProbe.key(Data(count: 31).base64EncodedString()) == nil && BriefProbe.key("!!!") == nil && BriefProbe.key("") == nil, "不是 32 字节")
        let session = "0000abcd-1234-4000-8abc-000000000004"
        let plain = Data(#"{"v":1,"progress":"已改好"}"#.utf8)
        guard let enc = BriefProbe.seal(plain, key: key, session: session) else { throw Failure("加密失败") }
        try require(enc.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil, "base64url 无填充：\(enc)")
        try require(Data(base64Encoded: key).map { _ in true } == true && openEnc(key: key, session: session, enc: enc) == String(decoding: plain, as: UTF8.self), "往返")
        try require(openEnc(key: key, session: "0000abcd-1234-4000-8abc-000000000006", enc: enc) == nil, "换了会话（AAD）就打不开")
        try require(openEnc(key: Data(count: 32).base64EncodedString(), session: session, enc: enc) == nil, "换了密钥就打不开")
        try require(BriefProbe.seal(plain, key: key, session: session) != enc, "每次新的 nonce")
        // No key: the request is unchanged. A long title and texts are trimmed until the request fits.
        let body: [String: Any] = ["kind": "done", "session": session, "mac": session, "agent": "claude", "sessionLabel": String(repeating: "名", count: 40)]
        let none = BriefProbe.withEnc(body, key: nil, session: session, plain: ["progress": "x"])
        try require(none["enc"] == nil && NSDictionary(dictionary: none).isEqual(to: body), "没有密钥：原样")
        let long = BriefProbe.withEnc(body, key: key, session: session,
                                      plain: ["title": String(repeating: "标", count: 40), "progress": String(repeating: "进", count: 60),
                                              "needs_you": String(repeating: "等", count: 60), "body": String(repeating: "问", count: 110)])
        guard let longEnc = long["enc"] as? String, let opened = openEnc(key: key, session: session, enc: longEnc),
              let object = try? json(opened) else { throw Failure("长文本没有 enc：\(long)") }
        var request = long; request["token"] = String(repeating: "ab", count: 32); request["topic"] = "sh.kitestring.ios"; request["env"] = "sandbox"
        let size = try JSONSerialization.data(withJSONObject: request).count
        try require(longEnc.count <= 1400 && size <= 2048, "超限：enc \(longEnc.count)，请求 \(size)")
        try require(object["v"] as? Int == 1 && object["progress"] != nil, "明文：\(object)")
        let short = BriefProbe.withEnc(["kind": "done", "session": session], key: key, session: session, plain: ["title": "t", "progress": "p"])
        try require(openEnc(key: key, session: session, enc: short["enc"] as? String ?? "").flatMap { try? json($0) }?["title"] as? String == "t", "够小时保留标题")
    }

    test("0.19.0 推送加密：附录 A 测试向量（手机端同一组输入）") {
        // Fixed test vector. The phone uses the same synthetic AAD, bytes 0...31 and nonce 0xa0...0xab.
        let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
        let nonce = Data((0xa0...0xab).map { UInt8($0) })
        let session = "3f2b8c1e-5d4a-4e6f-9a7b-1c2d3e4f5a6b"
        let plain = #"{"v":1,"title":"Skylark","progress":"List labels are red; detail page not done","needs_you":"Check the home screen on the phone"}"#
        let vector = "oKGio6Slpqeoqaqrd4kOfXfX7o_UZod4mdjH2c41qtMiGAuBmPqrwx4FsWkf8zSwjIWW-bLsmdx_NBQ1aqU4XSl-DuUcdG8lOEvMpJGLBildyfyfVtC25mPVi1Ii92qGeM_J2RRdaLqsj8je_yxH1Oc-TZ3ALQVC56NpkC2skzo7cJ7NzczQO93-1RwCTN6wevScvFclOolt5wtSaQ"
        try require(BriefProbe.seal(Data(plain.utf8), key: key, session: session, nonce: nonce) == vector, "助手加密得到向量的 enc")
        try require(openEnc(key: key, session: session, enc: vector) == plain, "向量的 enc 解开是向量的明文")
        try require(openEnc(key: key, session: "", enc: vector) == nil, "AAD 不对就打不开")
    }

    test("0.19.0 推送文字：问题取 questions[0]、审批是 工具: 参数、计划和其他没有") {
        try require(BriefProbe.waitingText(kind: "question", payload: ["tool_name": "AskUserQuestion",
            "tool_input": ["questions": [["question": "用哪种颜色？", "header": "颜色"]]]]) == "用哪种颜色？", "Claude AskUserQuestion")
        try require(BriefProbe.waitingText(kind: "question", payload: ["tool_name": "request_user_input",
            "tool_input": #"{"questions":[{"id":"a","question":"Which port?"}]}"#]) == "Which port?", "Codex 的参数是 JSON 字符串")
        try require(BriefProbe.waitingText(kind: "question", payload: ["notification_type": "elicitation_dialog", "message": "Pick one"]) == "Pick one", "elicitation 的 message")
        try require(BriefProbe.waitingText(kind: "approval", payload: ["tool_name": "Bash", "tool_input": ["command": "git push origin main\n"]]) == "Bash: git push origin main", "审批")
        try require(BriefProbe.waitingText(kind: "approval", payload: ["tool_name": "Write", "tool_input": ["file_path": "/a/b.swift", "content": "SECRET"]]) == "Write: /a/b.swift", "只取路径不取内容")
        try require(BriefProbe.waitingText(kind: "approval", payload: ["tool_input": ["command": "x"]]) == nil, "没有工具名")
        try require(BriefProbe.waitingText(kind: "plan", payload: ["tool_name": "ExitPlanMode", "tool_input": ["plan": "SECRET"]]) == nil, "计划不带正文")
        try require(BriefProbe.waitingText(kind: "approval", payload: ["tool_name": "Bash", "tool_input": ["command": String(repeating: "x", count: 300)]])?.count == 110, "截 110")
    }

    test("0.19.0 git 概况：porcelain v2 解析") {
        let out = ["# branch.oid abc", "# branch.head agent/claude/x", "# branch.upstream origin/agent/claude/x", "# branch.ab +2 -1",
                   "1 .M N... 100644 100644 100644 a b f1", "1 A. N... 000000 100644 100644 a b f2", "u UU N... 1 2 3 4 a b c f3", "? new file.txt", ""].joined(separator: "\0")
        var g = GitSummaryProbe.parse(out)
        try require(g["branch"] as? String == "agent/claude/x" && g["dirty"] as? Int == 4 && g["ahead"] as? Int == 2
                    && g["upstream"] as? Bool == true && g["detached"] as? Bool == false, "解析：\(g)")
        g = GitSummaryProbe.parse(["# branch.oid abc", "# branch.head (detached)", ""].joined(separator: "\0"))
        try require(g["branch"] == nil && g["detached"] as? Bool == true && g["ahead"] == nil && g["upstream"] as? Bool == false && g["dirty"] as? Int == 0, "游离 HEAD：\(g)")
        g = GitSummaryProbe.parse((["# branch.head main"] + (0..<1200).map { "? f\($0)" }).joined(separator: "\0"))
        try require(g["dirty"] as? Int == 999, "封顶 999")
    }

    test("0.19.0 list 的 git：本地信息、有缓存时 0 次 git、索引变化后刷新；非仓库与主目录没有", requiresTmux: true) {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        try writeText(repo + "/keep.txt", "changed\n")
        try writeText(repo + "/untracked.txt", "u\n")
        let log = f.root + "/git-calls.txt"
        try writeScript(f.root + "/gitwrap", "echo \"$*\" >> '\(log)'\nexec /usr/bin/git \"$@\"\n")
        f.env["VIBETERM_GIT_BIN"] = f.root + "/gitwrap"
        f.env["VIBETERM_GIT_TTL_MS"] = "600000"
        let plain = f.root + "/plain"; try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        let inRepo = try f.create(cwd: repo)["id"] as! String
        let outside = try f.create(cwd: plain)["id"] as! String
        let home = try f.create(cwd: f.home)["id"] as! String
        func listed() throws -> [String: [String: Any]] {
            var out: [String: [String: Any]] = [:]
            for s in (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []) { out[s["id"] as! String] = s }
            return out
        }
        func calls() -> Int { ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").count }
        var rows = try listed()
        let git = rows[inRepo]?["git"] as? [String: Any]
        try require(git?["branch"] as? String == "main" && git?["dirty"] as? Int == 2 && git?["upstream"] as? Bool == false
                    && git?["ahead"] == nil && git?["detached"] as? Bool == false, "仓库会话的 git：\(String(describing: rows[inRepo]))")
        try require(rows[outside]?["git"] == nil && rows[home]?["git"] == nil, "非仓库 / 主目录不该有 git")
        let cold = calls()
        try require(cold >= 2 && cold <= 3, "冷启动的 git 次数：\(cold)（\((try? String(contentsOfFile: log, encoding: .utf8)) ?? "")）")
        let logged = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        try require(logged.contains("status --porcelain=v2") && logged.contains("--no-optional-locks") && logged.contains("core.fsmonitor=false")
                    && !logged.contains(" fetch") && !logged.contains("ls-remote"), "git 参数：\(logged)")
        for _ in 0..<3 { rows = try listed() }
        try require(calls() == cold, "有缓存时又跑了 git：\(calls() - cold) 次")
        try require(!(try String(contentsOfFile: f.root + "/state/git-summary.json", encoding: .utf8)).contains("changed"), "缓存里不该有文件内容")
        _ = try fixtureGit(repo, ["add", "untracked.txt"], home: f.home)   // the index changes
        rows = try listed()
        try require(calls() > cold && (rows[inRepo]?["git"] as? [String: Any])?["dirty"] as? Int == 2, "索引变化后没有刷新：\(String(describing: rows[inRepo]?["git"]))")
        // A git that fails: no `git`, and the failure is cached too.
        try writeScript(f.root + "/gitwrap", "echo \"$*\" >> '\(log)'\nexit 2")
        _ = try fixtureGit(repo, ["reset", "-q"], home: f.home)
        let before = calls()
        rows = try listed()
        try require(rows[inRepo]?["git"] == nil && calls() > before, "git 失败时不该有 git：\(String(describing: rows[inRepo]))")
        let failed = calls(); _ = try listed()
        try require(calls() == failed, "失败也要缓存")
    }

    test("0.19.0 list：brief 与 stalled_since（工作中、状态与对话记录都久未变化）") {
        let f = try Fixture(), id = try transcriptFixture(f)
        let path = try claudeFixture(f, session: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                                     body: #"{"type":"user","message":{"content":"hello"}}"# + "\n")
        try notifyHook(f, id: id, event: "UserPromptSubmit", payload: ["prompt": "把标签改成\n红色"])
        func row() throws -> [String: Any] { (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]])?.first ?? [:] }
        var r = try row()
        try require(r["activity"] as? String == "working" && (r["brief"] as? [String: Any])?["prompt"] as? String == "把标签改成 红色"
                    && (r["brief"] as? [String: Any])?["progress"] == nil && r["stalled_since"] == nil, "工作中：\(r)")
        let briefFile = f.root + "/state/brief/" + id + ".json"
        try require(((try FileManager.default.attributesOfItem(atPath: briefFile))[.posixPermissions] as? NSNumber)?.intValue == 0o600
                    && ((try FileManager.default.attributesOfItem(atPath: f.root + "/state/brief"))[.posixPermissions] as? NSNumber)?.intValue == 0o700, "权限")
        f.env["VIBETERM_STALL_MS"] = "1000"
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: path)
        usleep(1_300_000)
        r = try row()
        guard let since = (r["stalled_since"] as? String).flatMap({ try? Date($0, strategy: .iso8601) }) else { throw Failure("应提示卡住：\(r)") }
        try require(Date().timeIntervalSince(since) >= 1 && Date().timeIntervalSince(since) < 10, "卡住时间取最后变化：\(since)")
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
        try require(try row()["stalled_since"] == nil, "对话记录刚变化：不算卡住")
        f.env["VIBETERM_STALL_MS"] = "600000"
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: path)
        try require(try row()["stalled_since"] == nil, "默认 10 分钟")
        f.env["VIBETERM_STALL_MS"] = "0"
        try notifyHook(f, id: id, event: "Stop", payload: ["last_assistant_message": "改好了。\n\n列表页已是红色。"])
        r = try row()
        let brief = r["brief"] as? [String: Any] ?? [:]
        try require(r["activity"] as? String == "done" && r["stalled_since"] == nil, "不在工作：不提示卡住：\(r)")
        try require(brief["progress"] as? String == "列表页已是红色。" && brief["source"] as? String == "tail" && brief["stale"] as? Bool == false
                    && brief["needs_you"] == nil && brief["at"] != nil, "短一轮的 tail：\(brief)")
    }

    test("0.19.0 brief-make：没有 last_assistant_message 时从对话记录取 tail 与指令") {
        let f = try Fixture(), id = try transcriptFixture(f)
        _ = try claudeFixture(f, session: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", body: [
            #"{"type":"user","message":{"content":"请把按钮改圆"}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"开始改。\n\n按钮已改成圆角，等你确认。"}]}}"#,
        ].joined(separator: "\n") + "\n")
        f.env["VIBETERM_PUSH_GRACE_MS"] = "0"
        try notifyHook(f, id: id, event: "UserPromptSubmit", payload: [:])   // the instruction is not in the hook input
        try require(!FileManager.default.fileExists(atPath: f.root + "/state/brief/" + id + ".json")
                    || (try json(String(contentsOfFile: f.root + "/state/brief/" + id + ".json", encoding: .utf8)))["prompt"] == nil, "没有指令就不记")
        try notifyHook(f, id: id, event: "Stop", payload: [:])
        let file = f.root + "/state/brief/" + id + ".json"
        let ok = waitFor { (try? json(String(contentsOfFile: file, encoding: .utf8)))?["progress"] != nil }
        let record = (try? json(String(contentsOfFile: file, encoding: .utf8))) ?? [:]
        try require(ok && record["progress"] as? String == "按钮已改成圆角，等你确认。" && record["source"] as? String == "tail"
                    && record["prompt"] as? String == "请把按钮改圆", "从对话记录取：\(record)")
    }

    test("0.19.0 brief_handoff 与 brief_config：输入封顶、模型在 brief/work 里跑、不留目录、计次；关闭或没有模型时 brief_unavailable") {
        let f = try Fixture(), id = try transcriptFixture(f)
        let reply = String(repeating: "很长的回复。", count: 2000) + "最后：还差详情页没改。"
        _ = try claudeFixture(f, session: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", body: [
            #"{"type":"user","message":{"content":"第一条指令"}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"好的"}]}}"#,
            #"{"type":"user","message":{"content":"第二条：把标签改红"}}"#,
            try encoded(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": reply]]]]),
        ].joined(separator: "\n") + "\n")
        f.env["VIBETERM_BRIEF_STUB"] = try briefStub(f, answer: #"Here: {"text":"目标：标签改红。\n已完成：列表页。\n下一步：详情页。"}"#)
        f.env["VIBETERM_SESSION_ID"] = "11111111-2222-4333-8444-555555555555"   // must not reach the model
        var config = try f.result(f.rpc("brief_config"))
        try require(config["ai"] as? Bool == true && config["used_today"] as? Int == 0 && config["daily_limit"] as? Int == 150
                    && config["provider"] as? String == "claude", "缺省：\(config)")
        let handoff = try f.result(f.rpc("brief_handoff", ["id": id]))
        try require(handoff["text"] as? String == "目标：标签改红。\n已完成：列表页。\n下一步：详情页。", "接续说明：\(handoff)")
        let input = try String(contentsOfFile: f.root + "/stub-in.txt", encoding: .utf8)
        try require(input.contains("第一条指令") && input.contains("第二条：把标签改红") && input.contains("还差详情页没改") && input.count < 9000,
                    "输入：\(input.count) 字")
        let cwd = try String(contentsOfFile: f.root + "/stub-cwd.txt", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        try require(cwd.hasPrefix(realPathOf(f.root + "/state/brief/work") + "/") && cwd.hasSuffix("/work"), "工作目录：\(cwd)")
        try require(!(try String(contentsOfFile: f.root + "/stub-env.txt", encoding: .utf8)).contains("VIBETERM_SESSION_ID"), "会话身份不该传给模型")
        try require((try FileManager.default.contentsOfDirectory(atPath: f.root + "/state/brief/work")).isEmpty, "请求目录没删")
        config = try f.result(f.rpc("brief_config"))
        try require(config["used_today"] as? Int == 1, "计次：\(config)")
        let log = try String(contentsOfFile: f.root + "/state/brief/usage.log", encoding: .utf8)
        try require(log.contains("\"kind\":\"handoff\"") && log.contains("\"result\":\"exit:0\"") && !log.contains("标签"), "用量日志不含内容：\(log)")
        // Off: refused, and no call.
        config = try f.result(f.rpc("brief_config", ["ai": false]))
        try require(config["ai"] as? Bool == false, "关闭")
        try require(f.error(try f.rpc("brief_handoff", ["id": id])) == "brief_unavailable", "关闭后应 brief_unavailable")
        try require(try json(String(contentsOfFile: f.root + "/state/config.json", encoding: .utf8))["brief_ai"] as? Bool == false, "写进 config.json")
        try require(f.error(try f.rpc("brief_config", ["ai": "yes"])) == "bad_request", "ai 须为布尔值")
        _ = try f.result(f.rpc("brief_config", ["ai": true]))
        // A model that answers nothing usable, or none at all.
        f.env["VIBETERM_BRIEF_STUB"] = try briefStub(f, answer: "no json here")
        try require(f.error(try f.rpc("brief_handoff", ["id": id])) == "brief_unavailable", "回答不可用")
        f.env["VIBETERM_BRIEF_STUB"] = f.root + "/missing-stub"
        let none = try f.rpc("brief_handoff", ["id": id])
        try require(f.error(none) == "brief_unavailable", "没有模型：\(none)")
        try require((try f.result(f.rpc("brief_config")))["provider"] is NSNull, "没有模型时 provider 为 null")
        try require(f.error(try f.rpc("brief_handoff", ["id": "aaaaaaaa-bbbb-4ccc-8ddd-000000000000"])) == "session_not_found", "不存在的会话")
        let calls = try String(contentsOfFile: f.root + "/stub-calls.txt", encoding: .utf8).split(separator: "\n").count
        try require(calls == 2, "模型调用次数：\(calls)")
        // The daily limit.
        let today: String = { let d = DateFormatter(); d.locale = Locale(identifier: "en_US_POSIX"); d.dateFormat = "yyyy-MM-dd"; return d.string(from: Date()) }()
        try #"{"date":"\#(today)","count":150}"#.write(toFile: f.root + "/state/brief/usage.json", atomically: true, encoding: .utf8)
        f.env["VIBETERM_BRIEF_STUB"] = try briefStub(f, answer: #"{"text":"x"}"#)
        try require(f.error(try f.rpc("brief_handoff", ["id": id])) == "brief_unavailable", "超过每日上限")
        try require(try String(contentsOfFile: f.root + "/stub-calls.txt", encoding: .utf8).split(separator: "\n").count == 2, "上限后不再调用")
    }

    test("0.19.0 vibeterm brief、hello.features、close 清掉 brief") {
        let f = try Fixture()
        var r = try run(f.host, ["brief"], env: cliEnv(f, "en"))
        try require(r.code == 0 && r.out.hasPrefix("AI summaries: on (today 0/150 calls)\n"), "status：\(r.out)\(r.err)")
        r = try run(f.host, ["brief", "off"], env: cliEnv(f, "en"))
        try require(r.code == 0 && (try run(f.host, ["brief", "status"], env: cliEnv(f, "en"))).out.hasPrefix("AI summaries: off"), "off：\(r.out)")
        r = try run(f.host, ["brief", "on"], env: cliEnv(f, "zh-Hans"))
        try require(r.code == 0 && r.out.hasPrefix("已开启 AI 摘要"), "on：\(r.out)")
        r = try run(f.host, ["brief", "bogus"], env: cliEnv(f, "en"))
        try require(r.code == 2 && r.err.contains("vibeterm brief [status | on | off]") && !cliHasCJK(r.err), "用法：\(r.err)")
        let features = (try f.result(f.rpc("hello")))["features"] as? [String] ?? []
        try require(features.contains("session_brief") && features.contains("push_brief") && features.starts(with: ["files", "models", "feedback"]), "features")
    }

    test("0.19.0 close 删除会话的 brief 与遗留文件", requiresTmux: true) {
        let f = try Fixture()
        let s = try f.create(), id = s["id"] as! String
        try notifyHook(f, id: id, event: "UserPromptSubmit", payload: ["prompt": "hi"])
        let orphan = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        try "{}".write(toFile: f.root + "/state/brief/" + orphan + ".last", atomically: true, encoding: .utf8)
        try require(((try f.result(f.rpc("list"))["sessions"] as? [[String: Any]])?.first?["brief"] as? [String: Any])?["prompt"] as? String == "hi", "list 带 prompt")
        _ = try f.result(f.rpc("close", ["id": id, "confirm_number": s["number"]!]))
        let left = try FileManager.default.contentsOfDirectory(atPath: f.root + "/state/brief").filter { !$0.hasPrefix(".") }
        try require(left.isEmpty, "close 后还剩：\(left)")
        try notifyHook(f, id: id, event: "UserPromptSubmit", payload: ["prompt": "late"])
        try require(!FileManager.default.fileExists(atPath: f.root + "/state/brief/" + id + ".json"), "已关闭的会话不再记")
    }
}
