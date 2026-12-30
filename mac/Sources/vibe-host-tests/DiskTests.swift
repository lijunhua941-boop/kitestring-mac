import Foundation
import VibeHostCore

// Helper 0.35.0 (docs/DISK.md): `disk`, in fixture homes only. What must stay is checked more than what goes.

private func rows(_ r: [String: Any]) -> [[String: Any]] { (r["plan"] as? [String: Any])?["items"] as? [[String: Any]] ?? [] }
private func names(_ r: [String: Any]) -> Set<String> { Set(rows(r).compactMap { $0["path"] as? String }) }
private let mb = 1_048_576
private func put(_ f: Fixture, _ rel: String, _ size: Int = 2 * mb, days: Double = 0, byte: UInt8? = nil) throws {
    let path = f.home + "/" + rel, dir = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    var data = Data(count: size); if let byte { data = Data(repeating: byte, count: size) } else { data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, size) } }
    try data.write(to: URL(fileURLWithPath: path))
    if days > 0 { try age(f, rel, days) }
}
private func age(_ f: Fixture, _ rel: String, _ days: Double) throws {
    let base = f.home + "/" + rel, at = Date(timeIntervalSinceNow: -days * 86400)
    for p in ((try? FileManager.default.subpathsOfDirectory(atPath: base)) ?? []).map({ base + "/" + $0 }) + [base] { try FileManager.default.setAttributes([.modificationDate: at], ofItemAtPath: p) }
}
private func finish(_ f: Fixture) throws -> [String: Any] {
    for _ in 0..<600 { let r = try f.result(f.rpc("disk")); if r["running"] as? Bool == false { return r }; usleep(100_000) }
    throw Failure("一直没做完")
}
private func look(_ f: Fixture) throws -> [String: Any] { _ = try f.result(f.rpc("disk", ["action": "scan"])); return try finish(f) }
private func clean(_ f: Fixture, _ r: [String: Any], _ paths: Set<String>) throws -> [String: Any] {
    let ids = rows(r).filter { paths.contains($0["path"] as? String ?? "") }.compactMap { $0["id"] as? String }
    _ = try f.result(f.rpc("disk", ["action": "clean", "plan": (r["plan"] as? [String: Any])?["id"] as Any, "ids": ids])); return try finish(f)
}
private func there(_ f: Fixture, _ rel: String) -> Bool { FileManager.default.fileExists(atPath: f.home + "/" + rel) }

private func home() throws -> Fixture { let f = try Fixture(); f.env["VIBETERM_HELPER_BIN"] = f.host; return f }

@MainActor func diskTests() {
    test("disk：受保护的废纸篓与项目目录不进入，无权限也能检查缓存") {
        let f = try home()
        try put(f, ".Trash/keep")
        try put(f, "Library/Caches/pip/test")
        try put(f, "Downloads/keep.dmg", days: 120)
        let r = try look(f)
        try require(names(r) == ["~/Library/Caches/pip"] && (r["plan"] as? [String: Any])?["limited"] as? Bool == true, "\(names(r))")
    }
    test("disk：损坏的计量、重复项目与容量未知都不能产生清理授权") {
        let f = try home()
        try put(f, "Library/Caches/pip/test")
        try put(f, "Library/Caches/uv/test")
        let before = try look(f), path = f.root + "/state/disk-plan.json"
        var plan = try json(String(contentsOfFile: path, encoding: .utf8))
        guard var items = plan["items"] as? [[String:Any]], items.count >= 1 else { throw Failure("缺少候选项") }
        let original = plan, target = items[0]
        var extra = target; extra["id"] = "other"; extra["bytes"] = 1
        items[0]["bytes"] = Int.max
        var negative = target; negative["bytes"] = -1
        for rows in [[target, target], [items[0], extra], [negative]] {
            plan["items"] = rows
            try writeText(path, try encoded(plan))
            let status = try f.result(f.rpc("disk"))
            try require(status["plan"] == nil, "异常清单不可显示")
            let response = try f.rpc("disk", ["action":"clean", "plan":plan["id"] as Any, "ids":[target["id"] as Any]])
            try require(f.error(response) == "plan_changed", "不能执行异常清单")
        }
        try require((before["plan"] as? [String:Any]) != nil && there(f, "Library/Caches/pip/test"), "目录还在")
        let days = f.root + "/state/disk-days.json"
        try writeText(days, #"[{"free":-1,"at":-9223372036854775808}]"#)
        let fixed = try f.result(f.rpc("disk"))
        try require((fixed["days"] as? [[String:Any]])?.count == 1, "只保留有效读数")
        try writeText(days, "[]")
        let future = Int(Date().timeIntervalSince1970) + 86400
        try writeText(days, String(decoding: try JSONEncoder().encode([["at": future, "free": 321]]), as: UTF8.self))
        let trend = try f.result(f.rpc("disk"))
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: days))) as? [[String: Any]]
        try require(saved?.count == 2 && saved?.first?["free"] as? Int == 321 && (trend["days"] as? [[String: Any]])?.count == 1, "未来读数保留但不可用")
        try writeText(path, try encoded(original))
        try require(try f.result(f.rpc("disk"))["plan"] != nil, "先恢复有效清单")
        try writeText(days, "[]")
        let old = try Data(contentsOf: URL(fileURLWithPath: days))
        f.env["HOME"] = f.root + "/missing"
        let missing = try f.result(f.rpc("disk"))
        try require(missing["issue"] as? String == "unknown" && missing["plan"] == nil, "容量不可用")
        try require(try Data(contentsOf: URL(fileURLWithPath: days)) == old, "不记虚假的零读数")
        let response = try f.rpc("disk", ["action":"clean", "plan":original["id"] as Any, "ids":[target["id"] as Any]])
        try require(f.error(response) == "plan_changed" && there(f, "Library/Caches/pip/test"), "容量不可用时不能清理")
    }
    test("disk：启动失败不谎报成功，过期的接单凭据不可重用") {
        let f = try home()
        f.env["VIBETERM_HELPER_BIN"] = "/usr/bin/true"
        let r = try f.rpc("disk", ["action": "scan"])
        try require(!f.error(r).isEmpty && !FileManager.default.fileExists(atPath: f.root + "/state/disk-request.json"), "\(r)")
        let result = try run(f.host, ["disk-runner", "clean", UUID().uuidString], env: f.env)
        try require(result.code != 0 && !FileManager.default.fileExists(atPath: f.root + "/state/disk-run.json"), "凭空启动")
    }
    test("disk：卡住、进程退出与重启后，旧清单不表示成功，未完成的日志只归档一次") {
        let f = try home()
        try put(f, "Library/Caches/pip/test")
        let old = try look(f), p = f.root + "/state/disk-", job = UUID().uuidString
        let progress: [String: Any] = ["job":job, "mode":"scan", "state":"active", "at": Int(Date().timeIntervalSince1970) - 700, "done":0, "count":3]
        try writeText(p + "run.json", try encoded(progress))
        try writeText(p + "partial.json", try encoded(["job":job,"partial":true,"at":123,"before":2,"after":3,"freed":1,"auto":false,"items":[["name":"one","rule":"log","state":"done","bytes":1]]]))
        let fd = open(f.root + "/state/disk.lock", O_RDWR)
        try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "测试锁")
        defer { close(fd) }
        let stuck = try f.result(f.rpc("disk"))
        var moving = progress
        moving["at"] = Int(Date().timeIntervalSince1970)
        try writeText(p + "run.json", try encoded(moving))
        let recent = try f.result(f.rpc("disk"))
        try require(recent["running"] as? Bool == true && recent["issue"] == nil, "慢但仍在前进")
        try require(DiskProbe.pulse([0, 0.1, 14, 15, 17, 599, 600, 620]) == [0, 15, 599, 620], "只在推进时节流更新")
        moving = progress
        moving["mode"] = "clean"
        try writeText(p + "run.json", try encoded(moving))
        try require(try f.result(f.rpc("disk"))["issue"] as? String == "slow", "删除久不能推断卡死")
        try writeText(p + "run.json", try encoded(progress))
        try require(stuck["issue"] as? String == "stalled" && stuck["running"] as? Bool == true && stuck["plan"] == nil, "\(stuck)")
        try require(!f.error(try f.rpc("disk", ["action":"scan"])).isEmpty, "并发启动")
        flock(fd, LOCK_UN)
        let stopped = try f.result(f.rpc("disk"))
        try require(stopped["issue"] as? String == "interrupted" && stopped["plan"] == nil && stopped["running"] as? Bool == false, "\(stopped)")
        let reply = try f.rpc("disk", ["action":"clean", "plan": (old["plan"] as! [String:Any])["id"]!, "ids":[rows(old)[0]["id"]!]])
        try require(f.error(reply) == "plan_changed", "不再展示的旧清单也不能确认")
        _ = try look(f)
        let fresh = try look(f), log = fresh["log"] as? [[String:Any]] ?? []
        try require(fresh["issue"] == nil && log.count == 1 && log.first?["partial"] as? Bool == true && there(f,"Library/Caches/pip/test"), "\(fresh)")
    }
    test("disk：自动清理只等扫描重试，删除中断不重做，完成后才计一周") {
        let f = try home(), p = f.root + "/state/disk-"
        try put(f, "Library/Caches/pip/test")
        try put(f, ".Trash/stays")
        _ = try f.result(f.rpc("disk", ["action": "auto", "on": true]))
        func launch() throws -> Int32 {
            let id = UUID().uuidString.lowercased()
            try writeText(p + "request.json", try encoded(["id":id,"mode":"auto"]))
            return try run(f.host, ["disk-runner","auto",id], env:f.env).code
        }
        let night = Int(Date().timeIntervalSince1970) - 8 * 3600
        for (cleaning, failures, at) in [(true, 0, night), (false, 3, night), (false, 1, night + 7 * 3600)] {
            try writeText(p + "auto-attempt.json", try encoded(["at":at,"cleaning":cleaning,"failures":failures]))
            try require(try launch() != 0 && there(f, "Library/Caches/pip/test") && !FileManager.default.fileExists(atPath: p + "auto-last.json"), "不应重试")
        }
        try writeText(p + "auto-attempt.json", try encoded(["at":night, "cleaning":false,"failures":1]))
        try require(try launch() == 0 && !there(f, "Library/Caches/pip/test") && there(f,".Trash/stays"), "安全清理")
        let report = try f.result(f.rpc("disk"))
        try require(report["issue"] == nil && (report["log"] as? [[String: Any]])?.first?["auto"] as? Bool == true && FileManager.default.fileExists(atPath:p + "auto-last.json"), "\(report)")
        try put(f, "Library/Caches/pip/next")
        try require(try launch() != 0 && there(f,"Library/Caches/pip/next"), "一周内执行了两遍")
    }
    test("disk：至少留多少（0.36.0）：不够时才多清测试文件，够了就停；项目目录和废纸篓不动") {
        let f = try home(), p = f.root + "/state/disk-"
        try put(f, "Library/Caches/pip/test")
        try put(f, "Library/Developer/Xcode/DerivedData/Old-abcdefghijklmnopqrstuvwxyzab/x"); try age(f, "Library/Developer/Xcode/DerivedData/Old-abcdefghijklmnopqrstuvwxyzab", 4)
        try put(f, "Library/Developer/Xcode/DerivedData/New-abcdefghijklmnopqrstuvwxyzab/x"); try age(f, "Library/Developer/Xcode/DerivedData/New-abcdefghijklmnopqrstuvwxyzab", 1)
        try put(f, ".Trash/stays", days: 30)
        func launch() throws -> Int32 {
            let id = UUID().uuidString.lowercased()
            try writeText(p + "request.json", try encoded(["id":id,"mode":"auto"]))
            return try run(f.host, ["disk-runner","auto",id], env:f.env).code
        }
        try require(try f.result(f.rpc("disk"))["keep"] as? Int == 0, "默认不设")
        for bad in [-1, 5, 5000] { try require(f.error(try f.rpc("disk", ["action":"keep","gb":bad])) == "bad_request", "\(bad)") }
        let set = try f.result(f.rpc("disk", ["action":"keep","gb":20]))
        try require(set["keep"] as? Int == 20 && set["auto"] as? Bool == true, "\(set)")
        // Enough room: the weekly round, as ever.
        try require(try launch() == 0 && !there(f,"Library/Caches/pip/test") && there(f,"Library/Developer/Xcode/DerivedData/Old-abcdefghijklmnopqrstuvwxyzab/x"), "够用时")
        let free = set["free"] as? Int ?? 0, total = set["total"] as? Int ?? 0, least = free / 1_000_000_000 + 60
        guard least <= 1000, least * 1_000_000_000 < total else { return }
        _ = try f.result(f.rpc("disk", ["action":"keep","gb":least]))
        try require(try launch() != 0, "刚清理过，不到一小时")
        func anHourLater() throws {
            let then = Int(Date().timeIntervalSince1970) - 3600
            try writeText(p + "auto-last.json", try encoded(["at": then])); try writeText(p + "auto-attempt.json", try encoded(["at": then, "cleaning": true, "failures": 0]))
        }
        try anHourLater()
        // A folder the owner named stays, however old.
        try FileManager.default.createDirectory(atPath: f.home + "/.config/kitestring", withIntermediateDirectories: true)
        try writeText(f.home + "/.config/kitestring/disk-protect", "# mine\n~/Library/Developer/Xcode/DerivedData/Old-abcdefghijklmnopqrstuvwxyzab/x\n")
        try require(try launch() == 0 && there(f,"Library/Developer/Xcode/DerivedData/Old-abcdefghijklmnopqrstuvwxyzab/x"), "名单里的不动")
        try FileManager.default.removeItem(atPath: f.home + "/.config/kitestring/disk-protect")
        try anHourLater()
        try require(try launch() == 0, "不够时一小时后可以再清")
        try require(!there(f,"Library/Developer/Xcode/DerivedData/Old-abcdefghijklmnopqrstuvwxyzab/x") && there(f,"Library/Developer/Xcode/DerivedData/New-abcdefghijklmnopqrstuvwxyzab/x") && there(f,".Trash/stays"), "不够时")
        _ = try f.result(f.rpc("disk", ["action":"keep","gb":0]))
        try require(try launch() != 0, "关掉后回到每周一次")
    }
    // By hand only: shuts the simulators that run on this Mac while nothing tests on them.
    if ProcessInfo.processInfo.environment["KITE_REST_SIMULATORS"] == "1" { test("disk：关闭空转的模拟器（手动）") { DiskProbe.restSimulators() } }
    test("disk：分级和清理后的服务核对（0.36.1）") {
        let g: Int64 = 1_000_000_000
        try require([120, 100, 99, 60, 59, 30, 29, 0].map { DiskProbe.level(Int64($0) * g, 100 * g) } == [0, 0, 1, 1, 2, 2, 3, 3] && DiskProbe.level(1, 0) == 0, "分级")
        try require(DiskProbe.touches("/a/b", ["/a/b/c"]) && DiskProbe.touches("/a/b/c", ["/a/b"]) && !DiskProbe.touches("/a/bc", ["/a/b"]), "名单")
        try require(DiskProbe.testing("/bin/zsh\n/X/usr/bin/xcodebuild") && DiskProbe.testing("/D/data/App-Runner.app/App-Runner") && !DiskProbe.testing("/bin/zsh\n/X/Simulator.app/Contents/MacOS/Simulator"), "有没有测试在用模拟器")
        let own: Set<String> = ["x.main", "x.daily", "x.line"]
        let before = "PID\tStatus\tLabel\n10\t0\tx.main\n11\t0\tx.daily\n12\t0\tx.line\n13\t0\tcom.apple.z"
        try require(DiskProbe.fallen(before, before, own: own).isEmpty, "没变")
        try require(DiskProbe.fallen(before, "10\t0\tx.main\n-\t0\tx.daily\n12\t0\tx.line", own: own).isEmpty, "每天的任务正常做完不算")
        try require(DiskProbe.fallen(before, "20\t-15\tx.main\n11\t0\tx.daily\n12\t1\tx.line", own: own).isEmpty, "更新时重启的、以前失败过但没动的不算")
        try require(DiskProbe.fallen(before, "-\t1\tx.main\n11\t0\tx.daily\n99\t1\tx.line", own: own) == ["x.line", "x.main"], "倒了和重启过的")
        let f = try home()
        try require(try run(f.host, ["disk", "room"], env: f.env).code == 0, "没设底线都可以开工")
        let status = try f.result(f.rpc("disk")), free = status["free"] as? Int ?? 0, total = status["total"] as? Int ?? 0
        try require(status["level"] as? Int == 0 && status["stopped"] == nil, "\(status)")
        let least = free / 600_000_000 + 5
        if least <= 1000, least * 1_000_000_000 < total {
            _ = try f.result(f.rpc("disk", ["action":"keep","gb":least]))
            try require(try run(f.host, ["disk", "room"], env: f.env).code == 75, "不足六成不开工")
        }
        // A service was down after a cleaning: off until the owner turns it on again.
        try writeText(f.root + "/state/disk-guard.json", try encoded(["at": 5, "services": ["x.main"]]))
        try require(try f.result(f.rpc("disk"))["stopped"] as? [String] == ["x.main"], "写明哪个停了")
        try require(try f.result(f.rpc("disk", ["action":"auto","on":true]))["stopped"] == nil, "重新打开后不再提")
    }
    test("disk：测试留下的小文件夹成批清掉，只认机主登记的开头（0.36.1）") {
        let f = try home(), real = URL(fileURLWithPath: f.home).path.withCString { p in Darwin.realpath(p, nil).map { r in defer { free(r) }; return String(cString: r) } } ?? f.home, t = real + "/T"
        for n in ["mytest-old", "mytest-open", "mytest-repo", "other-old"] { try put(f, "T/\(n)/x", 1000) }
        try put(f, "T/mytest-repo/.git/HEAD", 10)
        try put(f, "T/mytest-new/x", 1000); try age(f, "T/mytest-new", -4)   // the probe looks four days from now
        try require(DiskProbe.crumbs(real, temp: t, open: ["/x"]) == 0, "没登记就不动")
        try FileManager.default.createDirectory(atPath: f.home + "/.config/kitestring", withIntermediateDirectories: true)
        try writeText(f.home + "/.config/kitestring/disk-temp", "# tests\nmytest-\noth\ncom.apple-\n")
        try require(DiskProbe.crumbs(real, temp: t, open: nil) == 0, "看不到谁在用就不动")
        try require(DiskProbe.crumbs(real, temp: t, open: [t + "/mytest-open/x"]) == 1 && !there(f, "T/mytest-old"), "只清一个")
        for n in ["mytest-open", "mytest-repo", "other-old", "mytest-new"] { try require(there(f, "T/\(n)/x"), n) }
    }
    test("disk：接单超时后迟到的清理不会执行，同时启动一律返回 busy") {
        let f = try home()
        try put(f, "Library/Caches/pip/test")
        let old = try look(f)
        let script = f.root + "/late"
        try writeText(script, "#!/bin/sh\n/bin/sleep 5\nexec \"\(f.host)\" \"$@\"\n")
        try require(chmod(script, 0o700) == 0, "脚本")
        f.env["VIBETERM_HELPER_BIN"] = script
        let order: [String:Any] = ["action":"clean", "plan":(old["plan"] as! [String:Any])["id"]!, "ids":[rows(old)[0]["id"]!]]
        let p = Process(), out = Pipe(), input = Pipe()
        p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["rpc"]; p.environment = f.env
        p.standardInput = input; p.standardOutput = out
        try p.run()
        try input.fileHandleForWriting.write(contentsOf: Data(try encoded(["v":1,"op":"disk","params":order]).utf8))
        try input.fileHandleForWriting.close()
        for _ in 0..<100 where !FileManager.default.fileExists(atPath:f.root + "/state/disk-request.json") { usleep(10_000) }
        try require(f.error(try f.rpc("disk", ["action":"scan"])) == "busy", "没有拒绝并发请求")
        p.waitUntilExit()
        let reply = try json(String(decoding:out.fileHandleForReading.readDataToEndOfFile(), as:UTF8.self))
        try require(!f.error(reply).isEmpty, "没有接单却报告成功")
        usleep(3_450_000)
        let after = try f.result(f.rpc("disk"))
        try require(there(f,"Library/Caches/pip/test") && after["log"] == nil && after["running"] as? Bool == false, "迟到后删除")
    }
    test("disk：只停止夹具中正在清理的子进程，重读已记下的逐项结果，不能重放") {
        let f = try home(), p = f.root + "/state/disk-"
        for n in 0..<50 { try put(f, "Library/Logs/test-\(n)", 1_200_000, days: 60, byte: UInt8(n)) }
        let old = try look(f), id = UUID().uuidString.lowercased()
        let order: [String:Any] = ["plan":(old["plan"] as! [String:Any])["id"]!, "ids":rows(old).map { $0["id"]! }]
        try require(rows(old).count == 50,"夹具")
        try writeText(p + "request.json", try encoded(["id":id,"mode":"clean","order":order]))
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath:f.host); worker.arguments = ["disk-runner","clean",id]; worker.environment = f.env
        try worker.run()
        for _ in 0..<10000 {
            if !worker.isRunning { break }
            if let d = try? Data(contentsOf:URL(fileURLWithPath:p + "partial.json")), d.count > 250 {
                worker.terminate()
                break
            }
            usleep(1_000)
        }
        worker.waitUntilExit()
        let report = try f.result(f.rpc("disk")), log = report["log"] as? [[String:Any]]
        try require(report["issue"] as? String == "interrupted" && report["plan"] == nil && log?.first?["partial"] as? Bool == true && (log?.first?["freed"] as? Int ?? 0) > 0, "没有保留部分记录")
        let before = try FileManager.default.contentsOfDirectory(atPath:f.home + "/Library/Logs").sorted()
        let replay = try run(f.host, ["disk-runner","clean",id],env:f.env)
        try require(replay.code != 0 && !before.isEmpty && (try FileManager.default.contentsOfDirectory(atPath:f.home + "/Library/Logs")).sorted() == before, "重放了已中断的清理")
    }
    test("disk：缓存里的仓库、读不全的目录和重新使用的缓存都留下") {
        let f = try home(), base = "Library/Caches/"
        try put(f, base + "pip/keep")
        try put(f, base + "Homebrew/.git/config")
        try put(f, base + "Yarn/denied/x")
        let dir = f.home + "/" + base + "Yarn/denied"
        try require(chmod(dir, 0) == 0, "夹具权限")
        defer { chmod(dir, 0o700) }
        let r = try look(f)
        try require(names(r) == ["~/Library/Caches/pip"], "\(names(r))")
        try put(f, base + "pip/keep")
        let after = try clean(f,r,names(r))
        try require(there(f, base + "pip/keep") && there(f,base + "Homebrew/.git/config") && ((after["log"] as? [[String:Any]])?.first?["freed"] as? Int) == 0, "覆盖文件后仍删")
        let files = ["/x/abc", "/x/ab-1", "/x/ab/one\ntwo", "/目录/工具/文件", "/x/zz"]
        try require(DiskProbe.busy("/x/ab",files) && !DiskProbe.busy("/x/a",files) && DiskProbe.busy("/目录/工具",files) && DiskProbe.busy("/x/ab/one\ntwo",files), "打开的路径")
    }
    test("disk：空语言环境下真实打开的中文文件、控制字符、uv 占位文件和老清单") {
        let f = try home(), file = "Library/Logs/正在使用.log", uv = ".cache/uv/sdists-v6/"
        f.env = f.env.filter { $0.key != "LANG" && !$0.key.hasPrefix("LC_") }
        try put(f, file, days: 60)
        try put(f, "Library/Logs/a\nb", days: 60)
        try put(f, "Library/Logs/a\\b", days: 60)
        try put(f, uv + "pkg")
        try writeText(f.home + "/" + uv + ".git", "")
        let shown = try look(f)
        try require(names(shown) == ["~/" + file, "~/.cache/uv"], "\(names(shown))")
        let plan = f.root + "/state/disk-plan.json"
        var old = try json(String(contentsOfFile: plan, encoding: .utf8))
        old["v"] = 1
        try writeText(plan, try encoded(old))
        try require(try f.result(f.rpc("disk"))["plan"] == nil, "没有纳秒信息的清单应重查")
        let r = try f.rpc("disk", ["action":"clean", "plan":old["id"]!, "ids":[rows(shown)[0]["id"]!]])
        try require(f.error(r) == "plan_changed", "接受了过时的清单")
        let next = try look(f)
        let hold = Process(); hold.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        hold.arguments = ["-f", f.home + "/" + file]; hold.standardOutput = FileHandle.nullDevice
        try hold.run(); defer { hold.terminate() }; usleep(300_000)
        let finished = try clean(f, next, ["~/" + file])
        let outcomes = (finished["log"] as? [[String:Any]])?.first?["items"] as? [[String:Any]]
        try require(outcomes?.first?["state"] as? String == "in_use" && there(f,file), "中文路径的占用被漏掉")
    }
    test("0.35.0 disk：没看过时只报空间；清单过期、编造的编号一律不清") {
        let f = try home(), r = try f.result(f.rpc("disk"))
        try require(r["plan"] == nil && r["running"] as? Bool == false && r["auto"] as? Bool == false && (r["free"] as? Int ?? 0) > 0, "\(r)")
        try require(f.error(try f.rpc("disk", ["action": "clean", "plan": "x", "ids": ["1"]])) == "plan_changed", "没有清单也清了")
        try put(f, "Library/Caches/pip/a"); let seen = try look(f)
        let id = (seen["plan"] as? [String: Any])?["id"] as! String
        for ids in [["nope"], [rows(seen)[0]["id"] as! String, "/etc"]] { try require(f.error(try f.rpc("disk", ["action": "clean", "plan": id, "ids": ids])) == "plan_changed", "认了编造的编号") }
        try require(f.error(try f.rpc("disk", ["action": "clean", "plan": id, "ids": [String]()])) == "bad_request" && there(f, "Library/Caches/pip/a"), "空清单")
    }
    test("0.35.0 disk：能重建的列为建议；正在用的、新的、同步盘和链接不列") {
        let f = try home(), dd = "Library/Developer/Xcode/DerivedData/"
        try put(f, dd + "Old-abcdefghijklmnopqrstuvwxyzab/x", days: 20); try age(f, dd + "Old-abcdefghijklmnopqrstuvwxyzab", 20)
        try put(f, dd + "New/x"); try put(f, dd + "Mixed/old", days: 20); try put(f, dd + "Mixed/deep/new"); try age(f, dd + "Mixed/old", 20)
        try put(f, "Example 亿方云/装机.dmg", days: 200); try put(f, "Downloads/tool.dmg", days: 90)
        try put(f, dd + "Mine/tool/x", days: 20); _ = try run("/usr/bin/git", ["-C", f.home + "/" + dd + "Mine/tool", "init", "-q", "."], env: f.env); try age(f, dd + "Mine", 20)
        // Dropbox's own settings in the home folder do not make all of it a synced one.
        try writeText(f.home + "/.dropbox/info.txt", "")
        try put(f, "Precious/x"); try FileManager.default.createDirectory(atPath: f.home + "/Library/Caches", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: f.home + "/Library/Caches/pip", withDestinationPath: f.home + "/Precious")
        try FileManager.default.createSymbolicLink(atPath: f.home + "/" + dd + "Link", withDestinationPath: f.home + "/Precious")
        let r = try look(f)
        try require(names(r) == ["~/" + dd + "Old-abcdefghijklmnopqrstuvwxyzab"], "\(names(r))")
        try require(rows(r)[0]["safe"] as? Bool == true && rows(r)[0]["pick"] as? Bool == true && rows(r)[0]["name"] as? String == "Old", "\(rows(r))")
        let after = try clean(f, r, names(r)), log = (after["log"] as? [[String: Any]])?.first
        try require(!there(f, dd + "Old-abcdefghijklmnopqrstuvwxyzab") && there(f, dd + "New/x") && there(f, dd + "Mixed/old") && there(f, "Precious/x") && there(f, "Example 亿方云/装机.dmg"), "删错了")
        try require((log?["freed"] as? Int ?? 0) >= 2 * mb && rows(after).isEmpty, "\(log ?? [:])")
    }
    test("0.35.0 disk：看过之后又用了、换了、正开着的，确认了也不删") {
        let f = try home(), dd = "Library/Developer/Xcode/DerivedData/"
        for n in ["Used", "Swapped", "Open", "Gone"] { try put(f, dd + n + "/x", days: 20); try age(f, dd + n, 20) }
        let r = try look(f); try require(rows(r).count == 4, "\(names(r))")
        try put(f, dd + "Used/new")
        try FileManager.default.removeItem(atPath: f.home + "/" + dd + "Swapped"); try put(f, dd + "Swapped/y", days: 20); try age(f, dd + "Swapped", 20)
        let hold = Process(); hold.executableURL = URL(fileURLWithPath: "/usr/bin/tail"); hold.arguments = ["-f", f.home + "/" + dd + "Open/x"]; hold.standardOutput = FileHandle.nullDevice
        try hold.run(); defer { hold.terminate() }; usleep(300_000)
        let after = try clean(f, r, names(r))
        let states = Dictionary(((after["log"] as? [[String: Any]])?.first?["items"] as? [[String: Any]] ?? []).map { ($0["name"] as! String, $0["state"] as! String) }, uniquingKeysWith: { a, _ in a })
        try require(states == ["Used": "changed", "Swapped": "changed", "Open": "in_use", "Gone": "done"], "\(states)")
        try require(there(f, dd + "Used/x") && there(f, dd + "Swapped/y") && there(f, dd + "Open/x") && !there(f, dd + "Gone"), "删错了")
    }
    test("0.35.0 disk：项目里只碰 Git 忽略的旧构建；含安装包的不建议；废纸篓一周后才建议；重复文件留一份") {
        let f = try home(), root = f.home + "/Projects/app"
        try put(f, "Projects/app/build/old/a", days: 40); try put(f, "Projects/app/build/release/App.ipa", days: 40); try put(f, "Projects/app/node_modules/m", days: 40)
        try put(f, "Projects/app/dist/kept", days: 40); try put(f, "Projects/app/src/target/data", days: 40)
        try writeText(root + "/.gitignore", "build/\nnode_modules/\n")
        for a in [["init", "-q", "."], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "x"]] { _ = try run("/usr/bin/git", ["-C", root] + a, env: f.env) }
        try put(f, "Library/Application Support/com.apple.TCC/TCC.db", 10) // simulated grant in a fixture home
        try put(f, ".Trash/old.zip"); try put(f, "big/movie.bin", 60 * mb, byte: 7); try put(f, "Downloads/movie (1).bin", 60 * mb, byte: 7); try put(f, "big/other.bin", 60 * mb, byte: 8)
        let r = try look(f)
        // Files made a moment ago count as new, whatever date they carry: nothing of the project yet.
        try require(!names(r).contains { $0.contains("Projects/app") }, "刚放进来的就要删：\(names(r))")
        let trash = rows(r).first { $0["path"] as? String == "~/.Trash/old.zip" }
        try require(trash?["pick"] as? Bool == false && trash?["why"] as? String == "trash_new", "\(trash ?? [:])")
        let after = try clean(f, r, ["~/.Trash/old.zip"]); try require(!there(f, ".Trash/old.zip") && there(f, "Projects/app/build/old/a"), "\(names(after))")
        // With the simulated grant the duplicate in Downloads is visible.
        let copies = rows(r).filter { $0["rule"] as? String == "same" }
        try require(copies.count == 1 && !names(r).contains("~/big/movie.bin") && !names(r).contains("~/big/other.bin"), "\(copies)")
    }
    test("0.35.0 disk：重复文件留下的那份没了或变了，就不删") {
        let f = try home()
        try put(f, "a/film.bin", 60 * mb, byte: 1); try put(f, "a/film copy.bin", 60 * mb, byte: 1); try put(f, "b/set.bin", 60 * mb, byte: 2); try put(f, "b/set copy.bin", 60 * mb, byte: 2)
        let r = try look(f), found = rows(r).filter { $0["rule"] as? String == "same" }
        try require(Set(found.compactMap { $0["path"] as? String }) == ["~/a/film copy.bin", "~/b/set copy.bin"] && found.allSatisfy { $0["pick"] as? Bool == true }, "\(found)")
        try put(f, "a/film.bin", 60 * mb, byte: 3)
        _ = try clean(f, r, ["~/a/film copy.bin", "~/b/set copy.bin"])
        try require(there(f, "a/film copy.bin") && there(f, "a/film.bin") && there(f, "b/set.bin") && !there(f, "b/set copy.bin"), "留错了")
    }
    test("0.35.0 disk：工作副本只有全部推送、没有别的东西、没上锁才建议，由 Git 自己删") {
        let f = try home(), app = f.home + "/Projects/app"
        func git(_ dir: String, _ args: [String]) throws { let r = try run("/usr/bin/git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com"] + args, env: f.env); try require(r.code == 0, "git \(args)：\(r.err)") }
        try put(f, "Projects/app/code.bin"); try put(f, "Projects/app/film.bin", 60 * mb, byte: 5); try writeText(app + "/.gitignore", "build/\nnotes/\n")
        try git(app, ["init", "-q", "."]); try git(app, ["add", "."]); try git(app, ["commit", "-qm", "x"])
        try git(f.home, ["init", "-q", "--bare", f.home + "/.far.git"]); try git(app, ["remote", "add", "origin", f.home + "/.far.git"]); try git(app, ["push", "-q", "origin", "HEAD:main"]); try git(app, ["fetch", "-q"])
        for n in ["done", "ahead", "notes", "locked", "nested", "late", "keys"] { try git(app, ["worktree", "add", "-q", "-b", n, f.home + "/work/" + n]) }
        try writeText(f.home + "/work/ahead/new", "x"); try git(f.home + "/work/ahead", ["add", "."]); try git(f.home + "/work/ahead", ["commit", "-qm", "only here"])
        try put(f, "work/notes/notes/plan.txt", 100); try git(app, ["worktree", "lock", f.home + "/work/locked"])
        try put(f, "work/nested/build/idea/a"); try git(f.home + "/work/nested/build/idea", ["init", "-q", "."]); try put(f, "work/done/build/x"); try put(f, "work/keys/build/signing.key", 100)
        try put(f, "work/film copy.bin", 60 * mb, byte: 5)
        for n in ["done", "ahead", "notes", "locked", "nested", "late", "keys"] { try age(f, "work/" + n, 40) }
        let r = try look(f), trees = rows(r).filter { $0["rule"] as? String == "worktree" }
        try require(Set(trees.compactMap { $0["path"] as? String }) == ["~/work/done", "~/work/late", "~/work/keys"] && trees.allSatisfy { $0["pick"] as? Bool == ($0["path"] as? String != "~/work/keys") }, "\(trees)")
        try writeText(f.home + "/work/late/new", "x")
        // The copy's other half lies in what goes: then the copy stays.
        let copy = rows(r).first { $0["rule"] as? String == "same" }
        try require(copy?["path"] as? String == "~/work/film copy.bin", "\(copy ?? [:])")
        let after = try clean(f, r, ["~/work/done", "~/work/late", "~/work/film copy.bin"])
        try require(!there(f, "work/done") && there(f, "work/late/new") && there(f, "Projects/app/film.bin"), "\(after["log"] ?? "")")
        let list = try run("/usr/bin/git", ["-C", app, "worktree", "list"], env: f.env).out
        try require(!list.contains("work/done") && list.contains("work/late"), list)
    }
    test("0.35.0 disk：重复文件留下的那份也在清理之列，副本就留着；没删成的不再替机主勾上") {
        let f = try home()
        try put(f, "one/film.bin", 60 * mb, byte: 4); try put(f, "one/film copy.bin", 60 * mb, byte: 4); try put(f, "one/film 2.bin", 60 * mb, byte: 4)
        let r = try look(f), copies = rows(r).filter { $0["rule"] as? String == "same" }
        try require(copies.count == 2 && copies.allSatisfy { $0["note"] as? String == "~/one/film.bin" }, "\(copies)")
        let hold = Process(); hold.executableURL = URL(fileURLWithPath: "/usr/bin/tail"); hold.arguments = ["-f", f.home + "/one/film copy.bin"]; hold.standardOutput = FileHandle.nullDevice
        try hold.run(); defer { hold.terminate() }; usleep(300_000)
        let after = try clean(f, r, names(r))
        try require(there(f, "one/film.bin") && there(f, "one/film copy.bin") && !there(f, "one/film 2.bin"), "留错了")
        try require(rows(after).count == 1 && rows(after)[0]["pick"] as? Bool == false, "\(rows(after))")
        try require(DiskProbe.keeps("/a/build/film.bin", leaving: ["/a/film copy.bin", "/a/build"]) == false && DiskProbe.keeps("/a/b/film.bin", leaving: ["/a/film copy.bin", "/a/bu"]), "留下的那份")
    }
    test("0.35.0 disk：废纸篓里又改过的、同步程序管着的文件夹，不删") {
        let f = try home()
        try put(f, "Library/Application Support/com.apple.TCC/TCC.db", 10) // simulated grant in a fixture home
        try put(f, ".Trash/plan/a/note", 1000); try put(f, ".Trash/plain/a", 1000)
        try put(f, "Team/clip.bin", 60 * mb, byte: 9); try put(f, "Team/clip copy.bin", 60 * mb, byte: 9); try writeText(f.home + "/Team/.stfolder", "")
        let r = try look(f)
        try require(names(r) == ["~/.Trash/plan", "~/.Trash/plain"] && DiskProbe.synced(f.home + "/Team/clip copy.bin"), "\(names(r))")
        usleep(1_200_000); try writeText(f.home + "/.Trash/plan/a/note", "改过")
        _ = try clean(f, r, names(r)); try require(there(f, ".Trash/plan/a/note") && !there(f, ".Trash/plain"), "废纸篓")
    }
    test("0.35.0 disk：不用问就能清的临时文件，只有认得的几种") {
        for n in ["flutter_tools.rqP4MM", "CFNetworkDownload_8m3UVJ.tmp", ".com.openai.codex.1EsNzm", "vt-test.Ab12Cd"] { try require(DiskProbe.rubbish(n), n) }
        for n in ["prototype", "kite-compat131.x", "review.tmp", "tmp.3scCtmyhHG", "claude-501", "my flutter_tools"] { try require(!DiskProbe.rubbish(n), n) }
    }
    test("0.35.1 disk：没有完全磁盘访问时，不碰会弹授权窗口的文件夹；缓存和项目照看") {
        for p in ["Music", "Documents", "Library/Calendars", "Library/Containers", "Library/Application Support/AddressBook", "Library/Application Support/com.apple.MediaPlayer", "Library/Caches/com.apple.Music", "Work/a.photoslibrary"] { try require(DiskProbe.asksFirst(p), p) }
        for p in ["Projects", "Projects/Music", "Library", "Library/Caches", "Library/Caches/Homebrew", "Library/Developer", "Library/Application Support", "Library/Application Support/Google"] { try require(!DiskProbe.asksFirst(p), p) }
    }
    test("0.35.0 disk：同步盘的名字，和占用的判断") {
        for p in ["/Users/a/Example 亿方云/x", "/Users/a/Dropbox/x", "/Users/a/Library/CloudStorage/OneDrive-x/y", "/Users/a/Library/Mobile Documents/x"] { try require(DiskProbe.synced(p), p) }
        try require(!DiskProbe.synced("/Users/a/Projects/x") && DiskProbe.busy("/a/b", ["/a/b/c"]) && DiskProbe.busy("/a/b", ["/a/b"]) && !DiskProbe.busy("/a/b", ["/a/bc"]), "判断")
    }
}
