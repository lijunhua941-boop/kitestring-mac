import Foundation
import VibeHostCore

// Helper 0.29.0 (docs/MULTI_MAC.md): `machine_status` and `projects`, in fixture homes only.

private func millis(_ offset: Double = 0) -> Int { Int((Date().timeIntervalSince1970 + offset) * 1000) }
private func record(_ name: String, _ extra: [String: Any] = [:]) -> [String: Any] {
    ["id": UUID().uuidString.lowercased(), "name": name, "updated_at": millis()].merging(extra) { $1 }
}
/// A repository under the fixture's home with a commit on each of `days` (days ago).
private func datedRepo(_ f: Fixture, _ rel: String, days: [Int], remote: String? = nil) throws -> String {
    let path = f.home + "/" + rel
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    _ = try fixtureGit(path, ["init", "-q", "."], home: f.home)
    if let remote { _ = try fixtureGit(path, ["remote", "add", "origin", remote], home: f.home) }
    for d in days {
        let at = "\(Int(Date().timeIntervalSince1970) - d * 86400) +0000"
        var env = f.env; env["GIT_AUTHOR_DATE"] = at; env["GIT_COMMITTER_DATE"] = at; env["GIT_CONFIG_NOSYSTEM"] = "1"
        let r = try boundedGit(["-C", path, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                                "commit", "-q", "--allow-empty", "-m", "d\(d)"], env: env)
        try require(r.code == 0, r.err)
    }
    return realPathOf(path)
}
private func rows(_ r: [String: Any], _ key: String) -> [[String: Any]] { r[key] as? [[String: Any]] ?? [] }

@MainActor func projectsTests() {
    test("0.29.0 machine_status：CPU、内存、硬盘和占用者，数值合理") {
        let f = try Fixture(), r = try f.result(f.rpc("machine_status"))
        let memory = r["memory"] as? [String: Any] ?? [:], disk = r["disk"] as? [String: Any] ?? [:]
        let total = memory["total"] as? Int ?? 0, used = memory["used"] as? Int ?? 0
        try require(total == Int(ProcessInfo.processInfo.physicalMemory) && used > total / 20 && used <= total, "内存：\(memory)")
        try require((r["cores"] as? Int) == ProcessInfo.processInfo.processorCount, "核数：\(r)")
        // Something is really running: the envelope drops fractions, so a share must come as an integer.
        let spin = Process(); spin.executableURL = URL(fileURLWithPath: "/usr/bin/yes"); spin.standardOutput = FileHandle.nullDevice
        try spin.run(); defer { spin.terminate() }
        let busy = try f.result(f.rpc("machine_status"))
        let one = 1000 / ProcessInfo.processInfo.processorCount
        try require((busy["cpu_permille"] as? Int).map { ($0 >= one / 2) && $0 <= 1000 } == true && (busy["load_x100"] as? [Int])?.count == 3, "CPU：\(busy)")
        try require(rows(busy, "top").contains { ($0["cpu_permille"] as? Int ?? 0) >= one / 3 }, "占用者的 CPU：\(busy)")
        try require((disk["free"] as? Int ?? 0) > 0 && (disk["free"] as? Int ?? 0) <= (disk["total"] as? Int ?? 0), "硬盘：\(disk)")
        let top = rows(r, "top")
        try require(!top.isEmpty && top.count <= 6 && top.allSatisfy { !(($0["name"] as? String ?? "").contains("/")) }, "占用者：\(top)")
        try require(r["alerts"] is [String] && r["host_id"] is String, "\(r)")
    }
    test("0.36.0 machine_status：外接硬盘和共享盘") {
        let f = try Fixture(), r = try f.result(f.rpc("machine_status"))
        try require(r["drives"] is [[String: Any]] && r["linked"] is [String], "字段：\(r)")
        try require(rows(r, "drives").allSatisfy { ($0["total"] as? Int ?? 0) > 0 && !(($0["name"] as? String ?? "/").contains("/")) && $0["path"] == nil }, "不带路径：\(r)")
        let apfs = "41504653-0000-11AA-AA11-00306543ECAC", efi = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
        let media: [ExternalDrivesProbe.Row] = [
            ("disk12", "SSD", "GUID_partition_scheme", true, false, false, [], true), ("disk12s1", "EFI", efi, false, true, false, [], true),
            ("disk12s2", "store", "7C3457EF-0000-11AA-AA11-00306543ECAC", false, false, false, [], true),
            ("disk13s1", "Backup", apfs, false, true, true, [], true), ("disk13s2", "Preboot", apfs, false, true, false, ["Preboot"], true),
            ("disk14", "New", "", true, true, false, [], true), ("disk15s1", "Stick", "Windows_NTFS", false, true, false, [], true),
            ("disk3s5", "Data", apfs, false, true, true, ["Data"], false)]
        let away = ExternalDrivesProbe.drives(media, mounted: [:], free: 0, total: 0)
        try require(away.map { $0.name + ":" + $0.state } == ["Backup:locked", "New:blank", "Stick:unmounted"] && away.allSatisfy { $0.free == nil && $0.total == 500 }, "没挂载：\(away)")
        let here = ExternalDrivesProbe.drives(media, mounted: ["disk13s1": "/Volumes/Example", "disk3s5": "/System/Volumes/Data"], free: 40, total: 400)
        try require(here.first?.state == "ready" && here.first?.free == 40 && here.first?.total == 400 && here.count == 3, "已挂载：\(here)")
        try require(ExternalDrivesProbe.drives(media, mounted: ["disk13s1": "/Volumes/Example"], free: 9, total: 4).first?.free == nil, "读数不合理就不报")
        let home = "/Users/x/Library/Application Support/MacHome/Mounts/"
        try require(ExternalDrivesProbe.links([(home + "mini · Backup · db30df54", "webdav"), (home + "mini · 个人目录 · 1", "webdav"), ("/Volumes/share", "smbfs"), ("/Volumes/USB", "exfat")]) == ["Backup", "share"], "共享盘")
        let q = ExternalDrivesProbe.quota("<D:quota-available-bytes>30</D:quota-available-bytes><D:quota-used-bytes>12</D:quota-used-bytes>")
        try require(q?.total == 42 && q?.free == 30 && ExternalDrivesProbe.quota("<a/>") == nil, "容量")
    }
    test("0.29.0 machine_status：告急门槛，会话的子进程合成一行") {
        try require(!MachineStatusProbe.diskLow(40_000_000_000, 228_000_000_000) && MachineStatusProbe.diskLow(20_000_000_000, 228_000_000_000)
                    && MachineStatusProbe.diskLow(14_000_000_000, 100_000_000_000) && !MachineStatusProbe.diskLow(100_000_000_000, 1_800_000_000_000), "硬盘门槛")
        try require(MachineStatusProbe.cpuBusy(0.9, 30) && !MachineStatusProbe.cpuBusy(0.89, 120) && !MachineStatusProbe.cpuBusy(1, 29), "CPU 门槛")
        try require(MachineStatusProbe.name("/Applications/A b.app/Contents/Frameworks/H.app/Contents/MacOS/H") == "A b"
                    && MachineStatusProbe.name("/usr/bin/swift") == "swift", "名称")
        let bundled = "/archive/Kitestring.app/Contents/Resources/Dictation/"
        try require(MachineStatusProbe.name(bundled + "bin/whisper-server") == "Kitestring · Whisper" &&
                    MachineStatusProbe.name(bundled + "bin/node") == "Kitestring · Dictation" &&
                    MachineStatusProbe.name(bundled + "python/bin/python3.11") == "Kitestring · ASR2" &&
                    MachineStatusProbe.name("/Kitestring.app/Contents/MacOS/Kitestring") == "Kitestring", "听写引擎不算入界面")
        let list: [(pid: Int32, parent: Int32, name: String, cpu: Double, memory: UInt64)] = [
            (10, 1, "zsh", 0, 1), (11, 10, "node", 0.1, 50), (12, 11, "clang", 0.4, 100), (20, 1, "Mail", 0, 60), (21, 1, "Mail", 0, 60), (30, 31, "a", 0.3, 1), (31, 30, "b", 0, 1)]
        let out = MachineStatusProbe.rows(list, sessions: [10: "S"])
        try require(out.first?.session == "S" && out.first?.memory == 151 && abs((out.first?.cpu ?? 0) - 0.5) < 1e-9, "会话：\(out)")
        try require(out.contains { $0.name == "Mail" && $0.memory == 120 } && out.contains { $0.name == "a" }, "其余：\(out)")
    }
    test("0.34.0 machine_status：CPU 是两分钟的真实使用率，不看平均负载；重启和回绕不算错") {
        // 100 ticks a second on one core; `busy` of them in use.
        func run(_ parts: [(seconds: Double, busy: Double)], from: UInt32 = 0, boot: Int = 1) -> [(at: Double, boot: Int, busy: UInt32, idle: UInt32)] {
            var at = 1000.0, b = from, i = from, out = [(at: at, boot: boot, busy: b, idle: i)]
            for p in parts { for _ in 0..<Int(p.seconds / 5) { at += 5; b = b &+ UInt32(500 * p.busy); i = i &+ UInt32(500 * (1 - p.busy)); out.append((at, boot, b, i)) } }
            return out
        }
        func share(_ s: [(at: Double, boot: Int, busy: UInt32, idle: UInt32)]) -> (Double, Int) { let a = CPUHistoryProbe.average(s); return (a?.share ?? -1, a?.seconds ?? -1) }
        let quiet = share(run([(60, 1), (300, 0.2)]))
        try require(abs(quiet.0 - 0.2) < 0.01 && (110...130).contains(quiet.1), "忙过之后两分钟就降下来：\(quiet)")
        let busy = share(run([(300, 0.95)])); try require(abs(busy.0 - 0.95) < 0.01, "\(busy)")
        let wrapped = share(run([(120, 0.5)], from: .max - 700)); try require(abs(wrapped.0 - 0.5) < 0.01, "计数回绕：\(wrapped)")
        try require(CPUHistoryProbe.average([(1000, 1, 5, 5)]) == nil && CPUHistoryProbe.average([(1000, 1, 5, 5), (1005, 9999, 9, 9)]) == nil, "没有可比的读数，或中间重启过")
        try require(CPUHistoryProbe.average([(1000, 1, 5, 5), (3000, 1, 900, 900)]) == nil, "很久以前的读数不算")
        try require(CPUHistoryProbe.average([(1, .min, 10, 10), (5, .max, 210, 210)]) == nil, "旧记录的开机时间越界")
        try require(CPUHistoryProbe.average([(1, 1, 10, 10), (5, 2, 210, 210)]) == nil, "旧记录没有开机标识时按开机时间保守判断")
        try require(CPUHistoryProbe.average([(1, 1, 100, 20), (5, 1, 3, 30)]) == nil, "损坏的计数不能当成正常回绕")
        // For real: two looks a moment apart, and the answer is a share of the Mac.
        let f = try Fixture(); _ = try f.result(f.rpc("list")); usleep(1_500_000)
        let r = try f.result(f.rpc("machine_status")), a = r["cpu_avg"] as? [String: Any]
        try require((a?["permille"] as? Int).map { (0...1000).contains($0) } == true && (a?["seconds"] as? Int ?? 0) >= 1, "\(r)")
        try require(!((r["alerts"] as? [String]) ?? []).contains("cpu"), "几秒的读数不告急")
    }
    test("0.29.0 projects：远端地址归一，不带用户名和密码；文件夹名") {
        for s in ["git@github.com:Me/App.git", "https://demo:fake@github.com/me/app.git/", "ssh://git@github.com:22/me/app", "https://github.com/me/app?x=1"] {
            try require(ProjectsProbe.normalized(s) == "github.com/me/app", "\(s) → \(ProjectsProbe.normalized(s) ?? "nil")")
        }
        for s in ["", "/srv/x.git", "../x", "file:///x"] { try require(ProjectsProbe.normalized(s) == nil, s) }
        try require(ProjectsProbe.folderName("ERP / 质量") == "ERP - 质量" && ProjectsProbe.folderName("..") == nil
                    && ProjectsProbe.folderName("-rf") == nil && ProjectsProbe.folderName("//") == nil, "文件夹名")
    }
    test("0.29.0 projects：保存、较新的为准、退出不复活、未知字段保留、坏记录拒绝") {
        let f = try Fixture()
        var a = record("甲", ["tier": "main", "owner": "公司", "future": ["x": 1]])
        try require(try f.result(f.rpc("projects", ["action": "save", "projects": [a]]))["saved"] as? Int == 1, "保存")
        var got = rows(try f.result(f.rpc("projects")), "projects")
        try require(got.count == 1 && got[0]["tier"] as? String == "main" && got[0]["state"] as? String == "active" && got[0]["future"] != nil, "\(got)")
        let old = a
        a["state"] = "removed"; a["updated_at"] = millis(1)
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [a]]))
        try require(try f.result(f.rpc("projects", ["action": "save", "projects": [old]]))["saved"] as? Int == 0, "旧记录不应生效")
        got = rows(try f.result(f.rpc("projects")), "projects")
        try require(got.count == 1 && got[0]["state"] as? String == "removed", "退出后复活：\(got)")
        for bad in [["tier": "x"], ["name": "  "], ["updated_at": millis(200_000)], ["updated_at": true], ["paths": ["h": "rel"]], ["id": "../x"], ["state": 3]] as [[String: Any]] {
            let r = try f.rpc("projects", ["action": "save", "projects": [record("好"), record("坏").merging(bad) { $1 }]])
            try require(r["ok"] as? Bool == false, "应拒绝：\(bad)")
        }
        try require(rows(try f.result(f.rpc("projects")), "projects").count == 1, "被拒的请求不应写入一部分")
    }
    test("0.34.0 projects：带上工具版本；别人能读的、链接和坏的不带，不认识的内容不外传") {
        let f = try Fixture(), dir = f.home + "/.local/state/kite-tools", file = dir + "/components.json"
        func tools() throws -> [String: Any]? { try f.result(f.rpc("projects"))["tools"] as? [String: Any] }
        try require(try tools() == nil, "没有工具箱时不应有")
        try require(try f.result(f.rpc("projects"))["tools_unverified"] == nil, "not installed")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let good = #"{"schema":"kite.components/1","at":"2026-01-02T03:04:05+00:00","secret":"x","rows":[{"id":"claude","name":"Claude Code","kind":"agent","version":"2.1","state":"behind","note":"n","on":{"A":{"state":"ok","version":"2.1","files":["/Users/me/x"]},"B":{"state":"odd","version":"2.0"}}},{"id":"","name":"bad","on":{"A":{}}},{"id":"b","name":"没有机器","on":{}}]}"#
        try writeText(file, good); chmod(file, 0o600)
        let got = try tools(), rows = got?["rows"] as? [[String: Any]]
        try require(got?["at"] as? Int == 1767323045 && rows?.count == 1 && Set(got?.keys.map { $0 } ?? []) == ["at", "rows", "verified", "reference_matched"] && got?["verified"] as? Bool == false, "内容不对：\(String(describing: got))")
        let on = rows?.first?["on"] as? [String: [String: Any]]
        try require(rows?.first?["kind"] as? String == "agent" && rows?.first?["note"] == nil && on?["A"]?["files"] == nil && on?["B"]?["state"] as? String == "unknown", "字段不对")
        chmod(file, 0o644); try require(try tools() == nil, "别人能读的文件不应采用")
        try require(try f.result(f.rpc("projects"))["tools_unverified"] as? Bool == true, "installed but unreadable")
        chmod(file, 0o600); try FileManager.default.moveItem(atPath: file, toPath: dir + "/real"); try FileManager.default.createSymbolicLink(atPath: file, withDestinationPath: dir + "/real")
        try require(try tools() == nil, "链接不应采用")
        try FileManager.default.removeItem(atPath: file)
        for bad in ["{", "[]", good.replacingOccurrences(of: "components/1", with: "components/2"), good.replacingOccurrences(of: "2026-01-02T", with: "x")] {
            try writeText(file, bad); chmod(file, 0o600); try require(try tools() == nil, "坏报告被采用了：\(bad.prefix(30))")
        }
    }
    test("projects：工具版本只认对应清单、逐格核实且不重复") {
        let f = try Fixture(), root = f.home + "/.local/"
        let release = root + "share/kite-toolbox/current/release.json", file = root + "state/kite-tools/components.json"
        for path in [release,file] { try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true) }
        try writeText(release, try encoded(["id":"active","components":[["id":"tool","only":"AB"]]]))
        chmod(release, 0o600)
        let on = ["A":["state":"ok"],"B":["state":"ok"],"C":["state":"none"]]
        var rows: [[String:Any]] = ["tool","machines","toolbox"].map { ["id":$0,"name":$0,"state":"ok","on":on] }
        var all = on
        all["C"] = ["state":"ok"]
        rows[1]["on"] = all; rows[2]["on"] = all
        func check(_ build: String = "active", unreachable: [String] = [], state: String = "ok") throws -> [String:Any]? {
            let report: [String:Any] = ["schema":"kite.components/1","at":Date().ISO8601Format(),"state":state,
                                        "unreachable":unreachable,"build":build,"rows":rows]
            try writeText(file, try encoded(report)); chmod(file,0o600)
            return try f.result(f.rpc("projects"))["tools"] as? [String:Any]
        }
        try require(try check()?["verified"] as? Bool == true, "current")
        rows[0]["name"] = "bad\u{200b}"
        let unreadable = try check()
        try require(unreadable?["verified"] as? Bool == false && (unreadable?["rows"] as? [[String:Any]])?.count == 2, "invisible name")
        rows[0]["name"] = "tool"
        try require(try check("old")?["verified"] as? Bool == false, "changed manifest")
        try require(try check("old")?["reference_matched"] as? Bool == false, "different reference")
        try require(try check(state: "attention")?["verified"] as? Bool == false, "attention contradicts cells")
        try require(try check(unreachable: ["C"])?["verified"] as? Bool == false, "a machine could not be reached")
        try require(ToolVersions.reportFile(file,home:f.home)?["state"] as? String == "unknown", "unreachable contradicts ok")
        chmod(release, 0o644)
        try require(try check()?["verified"] as? Bool == false, "reference permissions")
        try FileManager.default.removeItem(atPath:release)
        try require(try check()?["verified"] as? Bool == false, "no reference")
        try writeText(release, "{"); chmod(release,0o600)
        try require(try check()?["verified"] as? Bool == false, "bad reference")
        try writeText(release, try encoded(["id":"active","components":[["id":"tool","only":"AB"]]])); chmod(release,0o600)
        rows[0]["on"] = all
        try require(try check()?["verified"] as? Bool == false, "wrong target scope")
        var changed = on
        changed["A"] = ["state":"unexpected"]
        rows[0]["on"] = changed
        try require(try check()?["verified"] as? Bool == false, "unknown cell")
        changed["A"] = ["state":"behind"]
        rows[0]["on"] = changed
        try require(try check(state: "attention")?["verified"] as? Bool == true, "valid discrepancy")
        changed["B"] = ["state":"unknown"]
        rows[0]["on"] = changed
        let partial = try check(unreachable:["B"],state:"unknown")
        try require(partial?["verified"] as? Bool == false && partial?["reference_matched"] as? Bool == true, "partial but same reference")
        changed = on
        changed["A"] = ["state":"ahead"]
        rows[0]["on"] = changed
        let newer = try check()
        try require(newer?["verified"] as? Bool == true, "complete difference")
        try require((newer?["rows"] as? [[String:Any]])?.first?["state"] as? String == "ahead", "all newer is a discrepancy")
        rows.append(rows[0])
        try require(try check() == nil, "duplicate tool")
        rows.removeLast(2)
        try require(try check()?["verified"] as? Bool == false, "incomplete reference")
        try writeText(file,"{"); chmod(file,0o600)
        try require(try f.result(f.rpc("projects"))["tools_unverified"] as? Bool == true, "bad report flagged")
    }
    test("0.34.0 projects：第一天的新仓库、刚建还没提交的、会话所在的普通文件夹都能发现；拒绝后不再提") {
        let f = try Fixture()
        let one = try datedRepo(f, "Projects/one", days: [0]), base = (one as NSString).deletingLastPathComponent, empty = base + "/empty", plain = base + "/plain"
        for d in [empty, plain, f.home + "/Projects/idle", f.home + "/.hidden/x"] { try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true) }
        _ = try fixtureGit(empty, ["init", "-q"], home: f.home)
        let s = [plain, f.home + "/Projects", f.home + "/.hidden/x", one, f.home]
        let host = try f.result(f.rpc("projects"))["host_id"] as! String
        for cwd in s { _ = try f.result(f.rpc("create", ["agent": "shell", "cwd": cwd, "allow_background_server": true])) }
        func found() throws -> Set<String> { Set(try rows(f.result(f.rpc("projects", ["action": "scan"])), "found").compactMap { $0["path"] as? String }) }
        let first = try found(); try require(first == [one, empty, plain], "\(first)；应为 \([one, empty, plain])")
        for path in [one, plain] { _ = try f.result(f.rpc("projects", ["action": "save", "projects": [record("不要", ["state": "dismissed", "paths": [host: path]])]])) }
        let left = try found(); try require(left == [empty], "拒绝的又提了：\(left)")
        // It gets a remote later: a clone of it is the same one, refused too.
        _ = try fixtureGit(one, ["remote", "add", "origin", "git@github.com:me/one.git"], home: f.home); _ = try found()
        _ = try datedRepo(f, "Projects/clone", days: [0], remote: "https://github.com/me/one")
        let later = try found(); try require(later == [empty], "换个地方又提了：\(later)")
    }
    test("0.34.0 projects：Flutter 的版本写在 pubspec.yaml，Xcode 里的是占位") {
        let f = try Fixture(), dir = try datedRepo(f, "Projects/app", days: [1])
        try FileManager.default.createDirectory(atPath: dir + "/apps/one/ios", withIntermediateDirectories: true)
        try writeText(dir + "/apps/one/pubspec.yaml", "name: one\nversion: 1.0.16+17\n"); try writeText(dir + "/apps/one/ios/a.pbxproj", "MARKETING_VERSION = 3.0;\n")
        _ = try fixtureGit(dir, ["add", "."], home: f.home); _ = try fixtureGit(dir, ["commit", "-qm", "x"], home: f.home)
        let host = try f.result(f.rpc("projects"))["host_id"] as! String, p = record("应用", ["paths": [host: dir]])
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [p]]))
        let here = (try f.result(f.rpc("projects"))["here"] as? [String: [String: Any]])?[p["id"] as! String]
        try require((here?["version"] as? [String: Any])?["declared"] as? String == "1.0.16", "\(here ?? [:])")
    }
    test("0.29.0 projects：清单损坏时报错，不用空清单覆盖") {
        let f = try Fixture()
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [record("甲")]]))
        let state = f.env["VIBETERM_STATE_DIR"] ?? f.home + "/.local/state/vibeterm"
        try writeText(state + "/projects.json", "{broken")
        try require(try f.rpc("projects")["ok"] as? Bool == false, "读取应报错")
        try require(try f.rpc("projects", ["action": "save", "projects": [record("乙")]])["ok"] as? Bool == false, "保存应报错")
        try require(try String(contentsOfFile: state + "/projects.json", encoding: .utf8) == "{broken", "损坏的文件被改了")
    }
    test("0.29.0 projects：扫描只提活跃仓库，跳过工作树、依赖和隐私文件夹；加入后不再提") {
        let f = try Fixture()
        let live = try datedRepo(f, "Projects/live", days: [9, 5, 1], remote: "git@github.com:me/live.git")
        _ = try datedRepo(f, "Projects/quiet", days: [40])
        _ = try datedRepo(f, "Documents/private", days: [3, 2, 1])
        _ = try datedRepo(f, "Projects/node_modules/dep", days: [3, 2, 1])
        _ = try fixtureGit(live, ["worktree", "add", "-q", f.home + "/Projects/live-side"], home: f.home)
        var r = try f.result(f.rpc("projects", ["action": "scan"]))
        var found = rows(r, "found")
        try require(found.map { $0["path"] as? String } == [live] && found[0]["days"] as? Int == 3 && found[0]["remote"] as? String == "github.com/me/live", "\(found)")
        let p = record("活的", ["remote": "github.com/me/live"])   // registered on another Mac: no path here
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [p]]))
        r = try f.result(f.rpc("projects")); found = rows(r, "found")
        let here = (r["here"] as? [String: [String: Any]])?[p["id"] as! String]
        try require(found.isEmpty && here?["path"] as? String == live && (here?["last_commit"] as? Int ?? 0) > 1_700_000_000, "\(r)")
        try require((here?["git"] as? [String: Any])?["branch"] as? String == "main", "分支：\(here ?? [:])")
        // Worked on in a worktree (a `.git` file): the repository's own dates and remote.
        let side = record("旁支", ["paths": [r["host_id"] as! String: f.home + "/Projects/live-side"]])
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [side]]))
        let there = (try f.result(f.rpc("projects"))["here"] as? [String: [String: Any]])?[side["id"] as! String]
        try require(there?["remote"] as? Bool == true && there?["repository"] as? String == "github.com/me/live" && there?["last_commit"] is Int, "工作树：\(there ?? [:])")
    }
    test("0.29.0 projects：归档目录不算开发目录，改用在用的工作树；只拉取代码不算开发") {
        let f = try Fixture()
        let old = try datedRepo(f, "Projects/old", days: [5, 3, 1], remote: "git@github.com:me/old.git")
        _ = try fixtureGit(old, ["worktree", "add", "-q", f.home + "/Projects/current"], home: f.home)
        _ = try fixtureGit(f.home, ["clone", "-q", old, f.home + "/Projects/copy"], home: f.home)
        try writeText(old + "/ARCHIVED.md", "see current")
        var found = rows(try f.result(f.rpc("projects", ["action": "scan"])), "found")
        try require(found.map { $0["path"] as? String } == [realPathOf(f.home + "/Projects/current")], "\(found)")
        try FileManager.default.removeItem(atPath: f.home + "/Projects/current")
        found = rows(try f.result(f.rpc("projects", ["action": "scan"])), "found")
        try require(found.isEmpty, "只剩归档目录：\(found)")
    }
    test("0.29.0 projects：登记后才归档的目录换到在用的工作树；填错的字段拒绝；退出前重读 git") {
        let f = try Fixture()
        let old = try datedRepo(f, "Projects/was", days: [2, 1], remote: "git@github.com:me/was.git")
        let host = try f.result(f.rpc("projects"))["host_id"] as! String
        let r = record("归档", ["paths": [host: old]])
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [r]]))
        func here(_ params: [String: Any] = [:]) throws -> [String: Any]? { (try f.result(f.rpc("projects", params))["here"] as? [String: [String: Any]])?[r["id"] as! String] }
        try require(try here()?["path"] as? String == old, "归档前")
        // A new file changes nothing the cache looks at; a branch without an upstream has no `ahead`.
        try writeText(old + "/new.txt", "x")
        let git = try here(["fresh": true])?["git"] as? [String: Any]
        try require(git?["dirty"] as? Int == 1 && git?["ahead"] as? Int == 2, "重读：\(git ?? [:])")
        try writeText(old + "/ARCHIVED.md", "moved")
        try require(try here() == nil, "只剩归档目录时不给路径")
        _ = try fixtureGit(old, ["worktree", "add", "-q", f.home + "/Projects/now"], home: f.home)
        try require(try here()?["path"] as? String == realPathOf(f.home + "/Projects/now"), "换到工作树")
        for bad in [["goal": "a\tb"], ["owner": String(repeating: "长", count: 61)]] {
            let reply = try f.rpc("projects", ["action": "save", "projects": [record("坏字段", bad)]])
            try require(reply["ok"] as? Bool == false, "应拒绝：\(bad)")
        }
    }
    test("0.30.0 projects check：只列没进 Git 的配置文件名；另一台只答缺什么；不写不读内容") {
        let f = try Fixture()
        let root = try datedRepo(f, "Projects/app", days: [2, 1], remote: "git@github.com:me/app.git")
        for (path, text) in [(".env.local", "TOKEN=never-shown"), (".env.example", "x"), ("ios/Signing.xcconfig", "x"), ("deploy/prod/credentials.json", "x"), ("notes.log", "x"),
                             ("node_modules/a/.env", "x"), (".claude/settings.local.json", "x"), ("build/config.json", "x"), ("readme.txt", "x"), ("deploy/a/b/c/d/Deep.xcconfig", "x"), ("android/local.properties", "x"), ("ios/Generated.xcconfig", "x")] {
            try FileManager.default.createDirectory(atPath: ((root + "/" + path) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try writeText(root + "/" + path, text)
        }
        try writeText(root + "/.git/info/exclude", ".env*\ndeploy/\nnode_modules/\nbuild/\n")
        let host = try f.result(f.rpc("projects"))["host_id"] as! String
        let p = record("核对", ["paths": [host: root]]), id = p["id"] as! String
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [p, record("没有代码")]]))
        let has = try f.result(f.rpc("projects", ["action": "check", "id": id]))
        try require(has["files"] as? [String] == [".env.local", "deploy/a/b/c/d/Deep.xcconfig", "deploy/prod/credentials.json", "ios/Signing.xcconfig"], "\(has)")
        try require(has["place"] as? Bool == true && has["git"] as? Bool == true && has["ahead"] as? Int == 2 && (has["dirty"] as? Int ?? 0) > 0, "\(has)")
        try require(has["truncated"] == nil, "看全了")
        chmod(root + "/deploy/prod", 0); defer { chmod(root + "/deploy/prod", 0o755) }
        try require(try f.result(f.rpc("projects", ["action": "check", "id": id]))["truncated"] as? Bool == true, "打不开的文件夹要说没看全")
        chmod(root + "/deploy/prod", 0o755)
        try require(!"\(has)".contains("never-shown"), "内容不应出现")
        let head = has["head"] as? String ?? ""
        try require(head.count == 40, "提交：\(head)")
        func ask(_ have: String, _ files: [String]) throws -> [String: Any] { try f.result(f.rpc("projects", ["action": "check", "id": id, "have": have, "files": files])) }
        var lacks = try ask(head, [".env.local", "gone/.env"])
        try require(lacks["has"] as? Bool == true && lacks["missing"] as? [String] == ["gone/.env"] && lacks["files"] == nil, "\(lacks)")
        try FileManager.default.createSymbolicLink(atPath: root + "/dead.local", withDestinationPath: "/nowhere/x")
        try require(try ask(head, ["dead.local", "ios"])["missing"] as? [String] == ["dead.local", "ios"], "失效的链接和文件夹不算有")
        lacks = try ask(String(repeating: "a", count: 40), [])
        try require(lacks["has"] as? Bool == false && (lacks["missing"] as? [String])?.isEmpty == true, "没见过的提交：\(lacks)")
        for bad in [["files": ["../x"]], ["files": ["/etc/passwd"]], ["files": "x"], ["have": "--all"], ["have": "HEAD"], ["id": "x"]] as [[String: Any]] {
            try require(try f.rpc("projects", ["action": "check", "id": id].merging(bad) { $1 })["ok"] as? Bool == false, "应拒绝：\(bad)")
        }
        let secret = record("保密", ["paths": [host: root], "sensitivity": "local_only"])
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [secret]]))
        try require(try f.rpc("projects", ["action": "check", "id": secret["id"] as! String])["ok"] as? Bool == false, "资料不离开主力机的不核对")
        let other = rows(try f.result(f.rpc("projects")), "projects").first { $0["name"] as? String == "没有代码" }?["id"] as! String
        try require(try f.result(f.rpc("projects", ["action": "check", "id": other]))["place"] as? Bool == false, "没有文件夹")
    }
    test("0.30.0 machines：较新的标签为准；新会话的开头写明这台和其他几台；没有标签时钩子不出声") {
        let f = try Fixture()
        func start(_ source: String = "startup", agent: String = "claude", extra: String = "") throws -> String {
            var env = f.env; env["VIBETERM_SESSION_ID"] = UUID().uuidString.lowercased()
            return try run(f.host, ["notify", "--agent", agent, "--event", "SessionStart"], env: env, input: "{\"source\":\"\(source)\"\(extra)}").out
        }
        let own = try f.result(f.rpc("machines"))["host_id"] as! String, other = UUID().uuidString.lowercased()
        try require(try start().isEmpty, "没有标签时不应输出")
        func rec(_ id: String, _ label: String, _ name: String, _ at: Int) -> [String: Any] { ["id": id, "label": label, "name": name, "updated_at": at] }
        func save(_ list: [[String: Any]]) throws -> Int? { try f.result(f.rpc("machines", ["action": "save", "machines": list]))["saved"] as? Int }
        try require(try save([rec(own, "C", "example-app \"mini\"", 5), rec(other, "🍎A", "studio", 5)]) == 2 && save([rec(own, "旧", "x", 4)]) == 0, "较新的为准")
        for agent in ["claude", "codex"] {
            let said = (try json(start(agent: agent))["hookSpecificOutput"] as? [String: Any]) ?? [:], text = said["additionalContext"] as? String ?? ""
            try require(said["hookEventName"] as? String == "SessionStart" && text.contains("labelled \"C\" = \"example-app mini\"") && text.contains("\"🍎A\" = \"studio\""), text)
        }
        try require(try start("compact").isEmpty && start(extra: ",\"agent_id\":\"x\"").isEmpty, "压缩和子代理不重复说")
        var cli = f.env; cli["VIBETERM_LANG"] = "en"
        try require(try run(f.host, ["machines"], env: cli).out == "C  example-app \"mini\"  ← this Mac\n🍎A  studio\n", "命令行")
        try require(try save([rec(own, "", "", 9)]) == 1 && start().isEmpty, "去掉标签")
        for bad in [["label": "a\nb"], ["label": String(repeating: "长", count: 13)], ["id": "x"], ["updated_at": 0], ["name": "a\u{2028}b"]] as [[String: Any]] {
            try require(try f.rpc("machines", ["action": "save", "machines": [rec(own, "C", "n", 20).merging(bad) { $1 }]])["ok"] as? Bool == false, "应拒绝：\(bad)")
        }
    }
    test("0.31.0 projects 版本：标签的写法；同一产品取最新；停在旧版要说；文件里更高才算；脚手架的不算") {
        for (name, want) in [("kitestring-v1.0.25-b127-mac0.30.0", "kitestring|1.0.25|127"), ("v0.6.1", "|0.6.1|"), ("sample-project-2.4.0-12", "sample-project|2.4.0|12"),
                             ("v0.1.0-preview.1", "|0.1.0-preview.1|"), ("app/1.2", "app|1.2|"), ("kitestring-android-v0.2.0", "kitestring-android|0.2.0|")] {
            try require(ProjectFactsProbe.tag(name) == want, "\(name) → \(ProjectFactsProbe.tag(name) ?? "nil")")
        }
        for name in ["ceo-app-r4", "murmur-b14", "archive/v1.2.3", "v2", "release"] { try require(ProjectFactsProbe.tag(name) == nil, name) }
        let f = try Fixture()
        let root = try datedRepo(f, "Projects/app", days: [5, 4, 3], remote: "git@github.com:me/app.git")
        func git(_ a: String...) throws -> String { let r = try run("/usr/bin/git", ["-C", root, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"] + a, env: f.env); try require(r.code == 0, r.err); return r.out }
        let host = try f.result(f.rpc("projects"))["host_id"] as! String, p = record("版本", ["paths": [host: root]]), id = p["id"] as! String
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [p]]))
        func here() throws -> [String: Any] { (try f.result(f.rpc("projects", ["fresh": true]))["here"] as! [String: [String: Any]])[id]! }
        try writeText(root + "/package.json", "{\"version\":\"1.0.0\"}")
        var h = try here()
        try require(h["version"] == nil && h["remote"] as? Bool == true && (h["commit_at"] as? Int ?? 0) > 0, "没有标签：\(h)")
        try require((h["git"] as? [String: Any])?["ahead"] as? Int == 3, "没有上游也数得出没推送的：\(h)")
        _ = try git("tag", "v1.2.0", "HEAD~1"); _ = try git("tag", "other-v9.0.0", "HEAD~2"); _ = try git("tag", "nightly")
        h = try here(); var v = h["version"] as? [String: Any] ?? [:]
        try require(v["number"] as? String == "1.2.0" && v["since"] as? Int == 1 && v["checkout"] == nil && v["declared"] == nil, "\(v)")
        try writeText(root + "/package.json", "{\"version\":\"1.3.0\"}")
        try require((try here()["version"] as? [String: Any])?["declared"] as? String == "1.3.0", "文件里更高")
        let branch = try git("branch", "--show-current").trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git("checkout", "-q", "-b", "next"); try writeText(root + "/n", "n"); _ = try git("add", "n"); _ = try git("commit", "-qm", "第一行\t说明"); _ = try git("tag", "v2.0.0-b7")
        _ = try git("checkout", "-q", branch)
        v = try here()["version"] as? [String: Any] ?? [:]
        try require(v["number"] as? String == "2.0.0" && v["build"] as? String == "7" && v["checkout"] as? String == "1.2.0" && v["since"] == nil, "停在旧版：\(v)")
        try FileManager.default.createDirectory(atPath: root + "/ios", withIntermediateDirectories: true)
        try writeText(root + "/ios/Version.xcconfig", "MARKETING_VERSION = 2.4\n"); _ = try git("add", "ios")
        try require((try here()["version"] as? [String: Any])?["declared"] as? String == "2.4", "Xcode 工程的版本在子文件夹里")
        // 上游是本地分支时，“没有领先”不等于已推送。
        _ = try git("branch", "-u", "next"); h = try here()
        try require((h["git"] as? [String: Any])?["unpushed"] as? Int == 3 && h["repo"] as? Bool == true, "\(h)")
        // 推送只动远端那份分支：马上就算推完，不等缓存过期。
        _ = try git("update-ref", "refs/remotes/origin/" + branch, "HEAD"); h = try here()
        try require((h["git"] as? [String: Any])?["unpushed"] as? Int == 0, "推送以后：\(h)")
        let past = try f.result(f.rpc("projects", ["action": "history", "id": id]))
        try require(rows(past, "versions").compactMap { $0["number"] as? String } == ["2.0.0", "1.2.0"] && rows(past, "commits").count == 3, "\(past)")
    }
    test("0.31.0 projects 会话开头：说明项目、版本和默认提交；设为不用 Git 就不催；别的文件夹不说") {
        let f = try Fixture()
        let root = try datedRepo(f, "Projects/app", days: [2], remote: nil)
        let host = try f.result(f.rpc("projects"))["host_id"] as! String
        var p = record("账本 \"x\"", ["paths": [host: root]])
        func start(_ cwd: String) throws -> String {
            var env = f.env; env["VIBETERM_SESSION_ID"] = UUID().uuidString.lowercased()
            let out = try run(f.host, ["notify", "--agent", "codex", "--event", "SessionStart"], env: env, input: "{\"source\":\"startup\",\"cwd\":\"\(cwd)\"}").out
            return out.isEmpty ? "" : (try json(out)["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String ?? "?"
        }
        _ = try run("/usr/bin/git", ["-C", root, "-c", "tag.gpgsign=false", "tag", "v3.1.0"], env: f.env)
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [p]])); _ = try f.result(f.rpc("projects"))
        try FileManager.default.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        let said = try start(root + "/sub")
        try require(said.contains("project \"账本 x\", last tagged 3.1.0.") && said.contains("finished work is committed"), said)
        try require(try start(f.home).isEmpty, "不是项目的文件夹")
        p["vcs"] = "none"; p["updated_at"] = (p["updated_at"] as! Int) + 1
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [p]]))
        try require(try start(root).contains("without Git"), "不用 Git")
        // 旧手机改名时不带这个字段：设置还在。
        var old = p; old["vcs"] = nil; old["name"] = "新名"; old["updated_at"] = (p["updated_at"] as! Int) + 1
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [old]]))
        try require(try start(root).contains("\"新名\"") && start(root).contains("without Git"), "旧手机不会取消不用 Git")
        let made = try f.result(f.rpc("projects", ["action": "create", "project": record("素材", ["vcs": "none"])]))["project"] as! [String: Any]
        try require(!FileManager.default.fileExists(atPath: (made["paths"] as! [String: String])[host]! + "/.git"), "不用 Git 就不初始化")
        p["vcs"] = "svn"; p["updated_at"] = (p["updated_at"] as! Int) + 1; p["updated_at"] = (p["updated_at"] as! Int) + 1
        try require(try f.rpc("projects", ["action": "save", "projects": [p]])["ok"] as? Bool == false, "只有两种")
    }
    test("0.31.0 projects report：只收清单里、资料可以离开的项目；较新的为准；只留认识的字段") {
        let f = try Fixture()
        let own = try f.result(f.rpc("projects"))["host_id"] as! String, other = UUID().uuidString.lowercased()
        let a = record("甲"), b = record("乙", ["sensitivity": "local_only"]), now = Int(Date().timeIntervalSince1970)
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [a, b]]))
        let item: [String: Any] = ["version": ["number": "1.2", "x": "y"], "git": ["dirty": 3, "branch": "m\nb"], "path": "/secret/place"]
        func send(_ host: String, _ at: Int) throws -> Int? { try f.result(f.rpc("projects", ["action": "report", "reports": [["host": host, "at": at, "here": [a["id"] as! String: item, b["id"] as! String: item, "zz": item]]]]))["saved"] as? Int }
        try require(try send(other, now) == 1 && send(other, now - 5) == 0 && send(own, now) == 0 && send(other, now + 999_999) == 0, "较新的、别的 Mac 的才收")
        let file = f.env["VIBETERM_STATE_DIR"]! + "/project-reports.json", kept = try String(contentsOfFile: file, encoding: .utf8)
        try require(kept.contains("\"number\":\"1.2\"") && kept.contains("m b") && !kept.contains("secret") && !kept.contains(b["id"] as! String) && !kept.contains("zz"), kept)
        try require(f.error(try f.rpc("projects", ["action": "history", "id": b["id"] as! String])) == "forbidden", "资料不离开主力机的，提交记录也不给手机")
        var stays = a; stays["sensitivity"] = "local_only"; stays["updated_at"] = (a["updated_at"] as! Int) + 1
        _ = try f.result(f.rpc("projects", ["action": "save", "projects": [stays]]))
        try require(!(try String(contentsOfFile: file, encoding: .utf8)).contains(a["id"] as! String), "改为不离开后，存下的快照也清掉")
    }
    test("0.29.0 projects：新建文件夹、git 和 AGENTS.md；重发不重复，同名不覆盖") {
        let f = try Fixture()
        let p = record("新 App", ["goal": "做一个记账 App", "tier": "main"])
        let made = try f.result(f.rpc("projects", ["action": "create", "project": p]))
        let host = made["host_id"] as? String ?? "", project = made["project"] as? [String: Any] ?? [:]
        let path = (project["paths"] as? [String: String])?[host] ?? ""
        try require(path.hasSuffix("/Projects/新 App") && project["home"] as? String == host, "\(made)")
        try require(try String(contentsOfFile: path + "/AGENTS.md", encoding: .utf8) == "# 新 App\n\n做一个记账 App\n"
                    && String(contentsOfFile: path + "/CLAUDE.md", encoding: .utf8) == "@AGENTS.md\n"
                    && FileManager.default.fileExists(atPath: path + "/.git/HEAD"), "文件")
        try require(try f.rpc("projects", ["action": "create", "project": p])["ok"] as? Bool == true, "重发应得到同一个")
        try writeText(path + "/AGENTS.md", "mine")
        let again = try f.rpc("projects", ["action": "create", "project": record("新 App")])
        try require((again["error"] as? [String: Any])?["code"] as? String == "folder_exists", "\(again)")
        try require(try String(contentsOfFile: path + "/AGENTS.md", encoding: .utf8) == "mine", "已有文件被改")
        for lang in ["en", "es"] {
            for bad in [["name": "新 App"], ["name": ""], ["name": ".."], ["tier": "x"], ["paths": 3], ["updated_at": 0]] as [[String: Any]] {
                let request: [String: Any] = ["v": 1, "op": "projects", "lang": lang, "params": ["action": "create", "project": record("好").merging(bad) { $1 }]]
                let text = ((try f.raw(try encoded(request)))["error"] as? [String: Any])?["message"] as? String ?? ""
                try require(!text.isEmpty && !HostTextProbe.hasCJK(text), "\(lang) \(bad)：\(text)")
            }
        }
        try require(rows(try f.result(f.rpc("projects")), "projects").count == 1, "清单条数")
    }
}
