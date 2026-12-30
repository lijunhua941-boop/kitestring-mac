import AppKit
import SwiftUI
@testable import VibeHostCore
import XCTest

/// The main window's 「项目」, 「Mac」 and 「我的工具」 (App/Sources/Core/ProjectBoard.swift, MyTools.swift).
@MainActor
final class ProjectBoardTests: XCTestCase {
    func testCPUHistoryRejectsRebootsSleepCorruptionAndSubsecondRounding() {
        let id = UUID()
        func sample(_ t: Double, _ busy: UInt32, _ idle: UInt32, boot: Int = 1, session: UUID? = nil,
                    awake: Double? = nil) -> CPUHistory.Sample {
            .init(at: t, boot: boot, busy: [busy], idle: [idle], bootID: session ?? id, awake: awake ?? t)
        }
        let first = sample(1, 0, 0)
        XCTAssertNil(CPUHistory.average(sample(90, 1000, 1000, boot: 2, session: UUID()), [first]))
        XCTAssertNil(CPUHistory.average(sample(90, 1000, 1000, awake: 21), [first]))
        XCTAssertNil(CPUHistory.average(sample(100, 1, 2), [sample(50, 3, 2)]))
        XCTAssertNil(CPUHistory.average(sample(10, 900, 0), [sample(-1, 0, 0)]))
        var broken = first
        broken.boot = .min; broken.bootID = nil
        XCTAssertNil(CPUHistory.average(sample(3, 100, 100, boot: .max), [broken]))
        broken = first; broken.idle = []
        XCTAssertNil(CPUHistory.average(sample(10, 900, 0), [broken]))
        let almost = CPUHistory.average(sample(30.95, 2995, 0), [first])
        XCTAssertEqual(almost?.seconds, 29)
        XCTAssertFalse(MachineStatus.cpuBusy(almost))
        let current = sample(35, 3400, 0, boot: 2000)
        XCTAssertTrue(MachineStatus.cpuBusy(CPUHistory.average(current, [sample(10, 900, 0), first])))
        let past = (1...50).map { sample(Double($0), 1, 1) }
        XCTAssertLessThanOrEqual(CPUHistory.keep(sample(51, 50, 50), in: past).count, CPUHistory.limit)
    }

    func testCurrentAndLegacySamplesStaySeparate() throws {
        let actual = try XCTUnwrap(CPUHistory.now())
        XCTAssertNotNil(actual.bootID)
        XCTAssertNotNil(actual.awake)
        let old = try JSONDecoder().decode(CPUHistory.Sample.self,
            from: Data(#"{"at":1,"boot":2,"busy":[10],"idle":[90]}"#.utf8))
        let id = UUID()
        let one = CPUHistory.Sample(at: 2, boot: 2, busy: [20], idle: [180], bootID: id, awake: 2)
        let two = CPUHistory.Sample(at: 32, boot: 2, busy: [320], idle: [2880], bootID: id, awake: 32)
        let corrupt = CPUHistory.Sample(at: 1, boot: 2, busy: [500000], idle: [1], bootID: id, awake: 1)
        XCTAssertNil(CPUHistory.average(one, [old]))
        XCTAssertEqual(CPUHistory.average(two, [corrupt, old, one])?.seconds, 30)
        XCTAssertNil(MachineStatus.share([(12, 4)], [(11, 4)], seconds: 0.4))
    }

    func testMachinePerProcessIdentityMemoryAndDiskReadings() {
        let a = MachineStatus.Use(cpu: 100, memory: 1, start: 12, at: 1000)
        var b = MachineStatus.Use(cpu: 200, memory: 1, start: 12, at: 1200)
        XCTAssertEqual(b.share(since: a, cores: 2), 0.25)
        b.start = 13
        XCTAssertNil(b.share(since: a, cores: 2))
        b.start = 12; b.cpu = 99
        XCTAssertNil(b.share(since: a, cores: 2))
        b.cpu = 504
        XCTAssertEqual(b.share(since: a, cores: 2), 1)
        b.cpu = 600
        XCTAssertEqual(b.share(since: a, cores: 2), 1)
        b.cpu = 601
        XCTAssertNil(b.share(since: a, cores: 2))
        let partial = MachineStatus.rows([(10, 1, "parent", 0, 100), (11, 10, "child", 0.5, 120)],
                                         sessions: [10:"known"], incomplete: [10])
        XCTAssertEqual(partial.count, 1)
        XCTAssertEqual(partial.first?.memory, 220)
        XCTAssertEqual(partial.first?.complete, false)
        XCTAssertEqual(partial.first?.session, "known")
        b.cpu = 10000
        XCTAssertNil(b.share(since: a, cores: 2))
        XCTAssertNil(MachineStatus.memoryPermille(used: .max, total: 1))
        XCTAssertNil(MachineStatus.memoryPermille(used: 0, total: 10))
        XCTAssertEqual(MachineStatus.memoryPermille(used: 9, total: 10), 900)
        XCTAssertFalse(MachineStatus.diskLow(free: 15_000_000_000, total: 150_000_000_000))
        XCTAssertTrue(MachineStatus.diskLow(free: 15_000_000_000, total: 150_000_000_001))
        XCTAssertFalse(MachineStatus.diskLow(free: 40_000_000_000, total: .max))
        XCTAssertFalse(MachineStatus.diskLow(free: 0, total: 0))
        XCTAssertTrue(MachineStatus.diskLow(free: 0, total: .max))
        XCTAssertNil(MachineStatus.read(home: "/does-not-exist-" + UUID().uuidString, panes: [:])["disk"])
    }

    func testInvalidDiskMeasurementsAreNotAConfirmationList() throws {
        let bad = Data(#"{"total":0,"free":0,"running":false,"auto":false,"plan":{"id":"p1","at":1,"limited":false,"items":[]}}"#.utf8)
        var report = try JSONDecoder().decode(DiskReport.self, from: bad)
        let model = DiskViewModel()
        model.take(report)
        XCTAssertFalse(model.canChoose)
        XCTAssertNil(model.report?.plan)
        XCTAssertFalse(report.capacityKnown)
        report.total = 100
        let item = DiskReport.Item(id: "a", rule: "log", name: "a", path: "~/a", bytes: .max, used: 1, action: "delete", pick: true, why: "old")
        var another = item; another.id = "b"; another.bytes = 2
        report.plan?.items = [another]
        model.take(report)
        XCTAssertTrue(report.capacityKnown && model.canChoose)
        XCTAssertNotNil(model.offer)
        report.plan?.items = [item, another]
        model.take(report)
        XCTAssertFalse(model.canChoose); XCTAssertNil(model.offer)
        report.plan?.items = [another, another]
        model.take(report)
        XCTAssertFalse(model.canChoose); XCTAssertNil(model.offer)
    }

    func testLateDiskReadAndLostReply() async throws {
        let old = Data(#"{"total":9,"free":2,"running":false,"auto":false,"plan":{"id":"p1","at":1,"limited":false,"items":[{"id":"1","rule":"log","name":"cache","path":"~/cache","bytes":1,"used":1,"action":"delete","pick":true,"why":"remade"}]}}"#.utf8)
        let newer = Data(String(decoding: old, as: UTF8.self).replacingOccurrences(of: "p1", with: "p2").utf8)
        let started = expectation(description: "old poll started"), gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var calls: [String] = []
        let model = DiskViewModel { request in
            let n = lock.withLock { calls.append(request["action"] as! String); return calls.count }
            switch n {
            case 1: started.fulfill(); _ = gate.wait(timeout: .now() + 3); return old
            case 3, 4: throw URLError(.networkConnectionLost)
            default: return newer
            }
        }
        func until(_ ok: () -> Bool) async throws {
            for _ in 0..<100 where !ok() { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(ok())
        }
        model.call(["action":"status"])
        await fulfillment(of: [started], timeout: 2)
        model.call(["action":"scan"])
        try await until { !model.busy }
        gate.signal()
        try await until { !model.reading }
        let offer = try XCTUnwrap(model.offer)
        XCTAssertEqual(offer.plan, "p2")
        model.clean(offer)
        try await until { model.stale }
        XCTAssertNil(model.offer)
        model.clean(offer)
        model.call(["action":"status"])
        try await until { !model.reading }
        XCTAssertTrue(model.stale)
        model.call(["action":"status"])
        try await until { model.offer != nil }
        XCTAssertEqual(lock.withLock { calls }, ["status","scan","clean","status","status"])
    }
    func testInterruptedDiskHasNoConfirmation() throws {
        let model = DiskViewModel()
        var r = try JSONDecoder().decode(DiskReport.self, from: Data(#"{"total":9,"free":2,"auto":true,"running":false,"issue":"interrupted","log":[{"at":1,"auto":true,"freed":1,"items":[],"partial":true}]}"#.utf8))
        model.take(r)
        XCTAssertFalse(model.canChoose)
        XCTAssertEqual(model.report?.log?.first?.partial, true)
        r.issue = nil
        r.running = true
        model.take(r)
        XCTAssertFalse(model.canChoose)
        r.running = false
        model.take(r)
        XCTAssertTrue(model.canChoose)
    }
    private func overview() -> ProjectOverview {
        let now = Int(Date().timeIntervalSince1970)
        func p(_ id: String, _ name: String, _ owner: String, _ group: String?, _ tier: String = "regular", home: String = "c", extra: String = "") -> String {
            "{\"id\":\"\(id)\",\"name\":\"\(name)\",\"state\":\"active\",\"tier\":\"\(tier)\",\"owner\":\"\(owner)\",\(group.map { "\"group\":\"\($0)\"," } ?? "")\"home\":\"\(home)\"\(extra)}"
        }
        func g(_ dirty: Int, _ ahead: Int) -> String { "\"git\":{\"branch\":\"main\",\"dirty\":\(dirty),\"ahead\":\(ahead),\"upstream\":true,\"unpushed\":\(ahead)}" }
        let list = [p("1", "Ledger", "North Mill", "ERP", "main"), p("2", "Stock", "North Mill", "ERP", home: "a"), p("3", "Payroll", "North Mill", "ERP"), p("4", "Site", "North Mill", nil, "low"),
                    p("5", "Terminal", "Tools", nil, "main"), p("6", "Notes", "Tools", nil, extra: ",\"vcs\":\"none\""), p("7", "Diary", "Home", nil, home: "a", extra: ",\"sensitivity\":\"local_only\"")].joined(separator: ",")
        let here = ["\"1\":{\"path\":\"/Users/me/Projects/ledger\",\(g(3, 1)),\"remote\":true,\"commit_at\":\(now - 7200),\"sessions\":[\"s1\"],\"version\":{\"number\":\"1.4.0\",\"build\":\"21\",\"since\":4,\"at\":\(now - 90_000),\"declared\":\"1.5.0\"}}",
                    "\"3\":{\"path\":\"/Users/me/Projects/payroll\",\(g(0, 0)),\"remote\":true,\"commit_at\":\(now - 400_000)}", "\"4\":{\"path\":\"/Users/me/Projects/site\"}",
                    "\"5\":{\"path\":\"/Users/me/Terminal\",\(g(2, 0)),\"remote\":true,\"commit_at\":\(now - 60),\"sessions\":[\"s2\"],\"version\":{\"number\":\"1.0.26\",\"build\":\"128\",\"since\":0,\"at\":\(now - 50)}}", "\"6\":{\"path\":\"/Users/me/notes\"}"].joined(separator: ",")
        let away = "{\"a\":{\"at\":\(now - 5400),\"here\":{\"2\":{\(g(0, 2)),\"remote\":true,\"commit_at\":\(now - 9000),\"version\":{\"number\":\"0.9.10\",\"checkout\":\"0.9.8\"}},\"1\":{\(g(0, 0)),\"remote\":true,\"commit_at\":\(now - 90_000)},\"7\":{\(g(9, 9))}}}}"
        return .sample("{\"host_id\":\"c\",\"projects\":[\(list),{\"id\":\"8\",\"name\":\"Gone\",\"state\":\"removed\"}],\"here\":{\(here)}}",
                       labels: "[{\"id\":\"a\",\"label\":\"A\",\"name\":\"Studio\"},{\"id\":\"c\",\"label\":\"C\",\"name\":\"Office\"}]", reports: away, working: ["s2"])
    }
    func testTreeVersionsAndWhatIsLeft() {
        let o = overview(), tree = o.tree()
        XCTAssertEqual(tree.map(\.owner), ["North Mill", "Tools", "Home"]); XCTAssertEqual(tree[0].lines.map(\.name), ["ERP"])
        XCTAssertEqual(tree[0].lines[0].items.map(\.name), ["Ledger", "Payroll", "Stock"]); XCTAssertEqual(tree[0].low.map(\.name), ["Site"])
        let by = Dictionary(uniqueKeysWithValues: o.items.map { ($0.name, $0) })
        XCTAssertEqual(by["Ledger"]?.version?.text, "1.4.0 (21)"); XCTAssertEqual(by["Ledger"]?.copies.map(\.host), ["c", "a"]); XCTAssertNil(by["Ledger"]?.copies[0].seenAt); XCTAssertNotNil(by["Ledger"]?.copies[1].seenAt)
        XCTAssertEqual(by["Stock"]?.shown?.git, .work(dirty: 0, ahead: 2)); XCTAssertEqual(by["Payroll"]?.unmarked, true); XCTAssertEqual(by["Payroll"]?.shown?.git, .pushed)
        XCTAssertEqual(by["Notes"]?.shown?.git, .exempt); XCTAssertEqual(by["Diary"]?.unread, true); XCTAssertEqual(by["Diary"]?.copies.count, 0, "what stays on its Mac is not shown from an older report")
        XCTAssertEqual(o.tree(.loose).flatMap(\.all).map(\.name).sorted(), ["Ledger", "Site", "Stock"], "Terminal is being worked on")
        XCTAssertEqual(o.tree(.often).flatMap(\.all).map(\.name).sorted(), ["Ledger", "Terminal"]); XCTAssertEqual(o.tree(matching: "erp").flatMap(\.all).count, 3)
        XCTAssertEqual(o.machines.map(\.title), ["A", "C"]); XCTAssertEqual(o.machine("c")?.isThis, true)
    }
    func testFoldsAreKept() {
        let name = "kite-board-test", d = UserDefaults(suiteName: name)!; d.removePersistentDomain(forName: name); defer { d.removePersistentDomain(forName: name) }
        let m = ProjectBoardModel(defaults: d); m.overview = overview()
        XCTAssertTrue(m.open("Tools").wrappedValue); m.open("Tools").wrappedValue = false
        let low = ProjectBoardModel.low("North Mill"); XCTAssertFalse(m.open(low, low: true).wrappedValue)
        let again = ProjectBoardModel(defaults: d); again.overview = overview(); XCTAssertFalse(again.open("Tools").wrappedValue)
        again.search = "x"; again.all(open: true); XCTAssertTrue(again.open("Tools").wrappedValue, "what is found is in view"); again.search = ""
        XCTAssertFalse(again.open("Tools").wrappedValue, "folds are left alone while something is looked for")
        again.all(open: true); XCTAssertTrue(again.open("Tools").wrappedValue && again.open(low, low: true).wrappedValue)
        again.all(open: false); XCTAssertFalse(again.open("North Mill").wrappedValue || again.open(low, low: true).wrappedValue)
    }
    func testToolsAreAppsOnly() throws {
        let dir = NSTemporaryDirectory() + "kite-tools-" + UUID().uuidString, file = dir + "/x/tools.json"; defer { try? FileManager.default.removeItem(atPath: dir) }
        XCTAssertEqual(MyTool.read(file), [])
        try MyTool.write([.init(name: "One", path: "~/Applications/One.app", note: "n"), .init(name: "Run", path: "/bin/sh"), .init(name: "Rel", path: "x.app"), .init(name: "Again", path: "~/Applications/One.app")], to: file)
        XCTAssertEqual(MyTool.read(file).map(\.name), ["One"]); XCTAssertEqual(MyTool.read(file)[0].file, NSHomeDirectory() + "/Applications/One.app")
    }
    private func report(_ dir: String, mode: Int = 0o600) throws -> String {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let json = #"{"schema":"kite.components/1","at":"2026-01-02T03:04:05+00:00","state":"attention","unreachable":[],"rows":[{"id":"a","name":"Alpha","version":"1.2","state":"behind","on":{"A":{"state":"ok","version":"1.2"},"B":{"state":"behind","version":"1.1"},"C":{"state":"none"}}},{"id":"b","name":"Beta","state":"ok","on":{"A":{"state":"ok"},"B":{"state":"ok"},"C":{"state":"ok"}}}]}"#
        try json.write(toFile: dir + "/r.json", atomically: true, encoding: .utf8); chmod(dir + "/r.json", mode_t(mode)); return dir + "/r.json"
    }
    func testToolReportChecksTheInstalledManifestAndCells() async throws {
        let dir = NSTemporaryDirectory() + "kite-compare-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let base = dir + "/.local/share/kite-toolbox/current", file = dir + "/r", kite = dir + "/kite"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        func put(_ text: String, _ path: String, mode: mode_t = 0o600) throws {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            XCTAssertEqual(chmod(path, mode), 0)
        }
        let on = #"{"A":{"state":"ok"},"B":{"state":"ok"},"C":{"state":"ok"}}"#
        let json = """
        {"schema":"kite.components/1","at":"2026-01-02T03:04:05+00:00","state":"ok","unreachable":[],"build":"ref","rows":[
        {"id":"a","name":"Alpha","version":"2","state":"ok","on":{"A":{"state":"ok"},"B":{"state":"ok","version":"2"},"C":{"state":"none"}}},
        {"id":"machines","name":"List","state":"ok","on":\(on)},
        {"id":"toolbox","name":"Toolbox","state":"ok","on":\(on)}]}
        """
        try put(json, file)
        let old = try XCTUnwrap(ToolReport.read(file, home: dir))
        let now = try XCTUnwrap(old.date)
        XCTAssertFalse(old.current(at: now))
        XCTAssertNotNil(old.warning(at: now))
        try put(#"{"id":"ref","components":[{"id":"a","only":"AB"}]}"#, base + "/release.json")
        let good = try XCTUnwrap(ToolReport.read(file, home: dir))
        XCTAssertTrue(good.current(at: now))
        XCTAssertNil(good.warning(at: now))
        for offset in [-61.0, 7201.0] { XCTAssertNotNil(good.warning(at: now.addingTimeInterval(offset))) }
        for offset in [-60.0, 7200.0] { XCTAssertNil(good.warning(at: now.addingTimeInterval(offset))) }
        for code in [0, 1] {
            try put("#!/bin/sh\n/usr/bin/head -c 165000 /dev/zero >&2\n/bin/cat '" + file + "'\nexit \(code)\n", kite, mode: 0o700)
            let answer = await ToolReport.ask(kite, limit: 3, home: dir)
            XCTAssertEqual(answer, code == 0 ? good : nil)
        }
        let ahead = json.replacingOccurrences(of: #""state":"ok","version":"2""#, with: #""state":"ahead","version":"3""#)
        try put(ahead, file)
        let newer = try XCTUnwrap(ToolReport.read(file, home: dir))
        try put("#!/bin/sh\n/bin/cat '" + file + "'\nexit 0\n", kite, mode: 0o700)
        let legacy = await ToolReport.ask(kite, limit: 3, home: dir)
        XCTAssertEqual(legacy?.state, "attention")
        XCTAssertEqual(newer.odd, 1)
        XCTAssertTrue(newer.current(at: now))
        XCTAssertNotNil(newer.warning(at: now))
        XCTAssertTrue(newer.rows[0].line.hasPrefix("B 3 "))
        try put(ahead.replacingOccurrences(of: #""A":{"state":"ok"}"#, with: #""A":{"state":"?"}"#), file)
        let mixed = try XCTUnwrap(ToolReport.read(file, home: dir))
        XCTAssertFalse(mixed.verified)
        XCTAssertTrue(mixed.referenceMatched)
        XCTAssertEqual(mixed.rows.filter(\.uncertain).count, 3)
        XCTAssertEqual(mixed.rows.filter(\.differs).count, 1)
        XCTAssertTrue(mixed.warning(at: now)?.contains(" · ") == true)
        try put("#!/bin/sh\numask 077\n/bin/cat '" + file + "' >'" + dir + "/local'\nexec /bin/sleep 10\n", kite, mode: 0o700)
        let start = ContinuousClock.now
        let failed = await ToolReport.ask(kite, limit: 2, home: dir)
        XCTAssertNil(failed)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(7))
        XCTAssertEqual(ToolReport.stored(dir + "/local", home: dir), .found(mixed))
        try put(json.replacingOccurrences(of: "machines", with: "a"), file)
        XCTAssertNil(ToolReport.read(file, home: dir))
    }
    @MainActor
    func testVersionBranchDistinguishesDamageAndAbsenceWithoutProjects() throws {
        let dir = NSTemporaryDirectory() + "kite-damaged-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let model = ProjectBoardModel(), path = dir + "/r.json"
        model.toolRecord = ToolReport.stored(path, home: dir)
        XCTAssertEqual(model.toolRecord, .absent)
        XCTAssertFalse(model.hasOtherRows)
        model.toolRecord = ToolReport.stored(try report(dir), home: dir)
        XCTAssertNotNil(model.tools)
        XCTAssertTrue(model.hasOtherRows)
        try "{".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o600)
        model.toolRecord = ToolReport.stored(path, home: dir)
        XCTAssertEqual(model.toolRecord, .invalid)
        XCTAssertTrue(model.hasOtherRows)
        model.toolRecord = ToolReport.stored(try report(dir), home: dir)
        XCTAssertNotNil(model.tools)
        try FileManager.default.removeItem(atPath: path)
        model.toolRecord = ToolReport.stored(path, home: dir)
        XCTAssertFalse(model.hasOtherRows)
    }

    func testToolReportIsTheOwnersOwn() async throws {
        let dir = NSTemporaryDirectory() + "kite-report-" + UUID().uuidString; defer { try? FileManager.default.removeItem(atPath: dir) }
        let r = try XCTUnwrap(ToolReport.read(try report(dir))); XCTAssertEqual(r.macs, ["A", "B", "C"]); XCTAssertEqual(r.odd, 1); XCTAssertNotNil(r.date)
        XCTAssertTrue(r.rows[0].line.hasPrefix("B 1.1 ") && !r.rows[0].line.contains("A"), r.rows[0].line); XCTAssertTrue(r.rows[1].line.contains("A · B · C"), r.rows[1].line)
        XCTAssertNil(ToolReport.read(try report(dir, mode: 0o644)), "others can read it: not the toolbox's file")
        XCTAssertNil(ToolReport.read(dir + "/none"))
        func command(_ body: String, _ mode: mode_t = 0o700) throws -> String { let f = dir + "/kite"; try ("#!/bin/sh\n" + body).write(toFile: f, atomically: true, encoding: .utf8); chmod(f, mode); return f }
        let fresh = dir + "/r.json", say = "cat '" + fresh + "'; "
        var got = await ToolReport.ask(try command("exit 0")); XCTAssertNil(got, "it said nothing: the report that lies there does not count")
        got = await ToolReport.ask(try command(say + "exit 3")); XCTAssertNil(got, "it failed")
        got = await ToolReport.ask(try command(say + "kill -HUP $$")); XCTAssertNil(got, "it was stopped, which is not exit 1")
        got = await ToolReport.ask(try command("[ \"$*\" = 'versions --json' ] || exit 3; " + say + "exit 1")); XCTAssertEqual(got?.odd, 1, "it asked and found a difference")
        got = await ToolReport.ask(try command(say + "exit 0")); XCTAssertNil(got, "green exit code contradicts attention report")
        // Produce a single known payload, without two additional processes in the
        // timed path. Still much larger than a pipe, and the JSON comes last.
        let large = dir + "/large"
        try (String(repeating: " ", count: 160_000) + String(contentsOfFile: fresh, encoding: .utf8))
            .write(toFile: large, atomically: true, encoding: .utf8)
        got = await ToolReport.ask(try command("/bin/cat '" + large + "'; exit 1"), limit: 3)
        XCTAssertEqual(got?.odd, 1, "multiple reads over pipe capacity")
        let start = ContinuousClock.now
        got = await ToolReport.ask(try command("trap '' TERM; exec /bin/sleep 10"), limit: 0.2)
        XCTAssertNil(got); XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        got = await ToolReport.ask(try command("yes | head -c 2000000; exit 0")); XCTAssertNil(got, "far too much")
        got = await ToolReport.ask(try command(say, 0o722)); XCTAssertNil(got, "others can change it")
        got = await ToolReport.ask(try command("exec sleep 5"), limit: 0.2); XCTAssertNil(got)
        try FileManager.default.createSymbolicLink(atPath: dir + "/link", withDestinationPath: fresh); XCTAssertNil(ToolReport.read(dir + "/link"))
    }
    private struct RebuiltTools: View {
        let model: ToolReportModel, tick: Int
        var body: some View {
            VStack {
                Text(verbatim: String(tick))
                ToolReportView(model: model, interval: .milliseconds(180))
            }.frame(width: 660, height: 300)
        }
    }

    func testVersionPageKeepsUpdatingUnderParentRedraws() async throws {
        let dir = NSTemporaryDirectory() + "kite-clock-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let manifest = dir + "/.local/share/kite-toolbox/current", path = dir + "/r", tool = dir + "/kite"
        try FileManager.default.createDirectory(atPath: manifest, withIntermediateDirectories: true)
        func put(_ value: String, _ file: String, _ mode: mode_t = 0o600) throws {
            try value.write(toFile: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(chmod(file, mode), 0)
        }
        try put(#"{"id":"ref","components":[]}"#, manifest + "/release.json")
        try put("#!/bin/sh\nexit 2", tool, 0o700)
        func write(at date: Date, changed: Bool = false) throws {
            let row = #"{"A":{"state":"ok"},"B":{"state":"ok"},"C":{"state":"ok"}}"#
            let second = changed ? row.replacingOccurrences(of: "ok", with: "changed") : row
            try put("""
            {"schema":"kite.components/1","at":"\(date.ISO8601Format())","state":"ok","unreachable":[],"build":"ref","rows":[
            {"id":"machines","name":"List","state":"ok","on":\(row)},
            {"id":"toolbox","name":"Toolbox","state":"ok","on":\(second)}]}
            """, path)
        }
        let model = ToolReportModel(file: path, command: tool, home: dir)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 660, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: RebuiltTools(model: model, tick: 0))
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        var tick = 0
        func redraw(until done: () -> Bool) async throws {
            for _ in 0..<140 {
                tick += 1
                host.rootView = RebuiltTools(model: model, tick: tick)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
                if done() { return }
            }
            XCTFail("No update while the parent redrew")
        }
        try await redraw { model.saved == .absent && model.canAsk }
        try write(at: Date().addingTimeInterval(-7199))
        try await redraw { model.saved?.report != nil && model.warning == nil }
        let first = model.checkedAt
        try await redraw { model.checkedAt > first && model.warning != nil && model.historical }
        try write(at: Date(), changed: true)
        try await redraw { !model.historical && model.warning != nil && model.saved?.report?.odd == 1 }
        try write(at: Date())
        try await redraw { model.warning == nil }
        await model.ask()
        XCTAssertTrue(model.failed && model.historical)
        XCTAssertNotNil(model.warning)
        try write(at: Date().addingTimeInterval(2))
        try await redraw { !model.failed && !model.historical && model.warning == nil }
        try put("{", path)
        try await redraw { model.saved == .invalid }
    }

    func testDraws() throws {
        let d = UserDefaults(suiteName: "kite-board-draw")!; defer { d.removePersistentDomain(forName: "kite-board-draw") }
        let m = ProjectBoardModel(defaults: d); m.overview = overview(); m.loaded = true; m.selected = "1"; m.load = MacLoad(cpu: 340, memory: 860, diskFree: 420_000_000_000, alerts: [])
        let s = [SessionSummary(id: "s1", number: 7, agent: "claude", title: "Receipt totals", state: "running", cwd: "/Users/me/Projects/ledger", activity: "waiting")]
        let tools = NSTemporaryDirectory() + "kite-board-" + UUID().uuidString; defer { try? FileManager.default.removeItem(atPath: tools) }
        var snapshot = try XCTUnwrap(ToolReport.read(try report(tools), home: tools))
        snapshot.rows[0].kind = "agent"
        m.toolRecord = .found(snapshot)
        try draw("board", ProjectBoardView(model: m, sessions: s) { _ in }, 1000, 720)
        try draw("machines", MachinesView(model: m).padding(20), 700, 420)
        let dir = NSTemporaryDirectory() + "kite-draw-" + UUID().uuidString; defer { try? FileManager.default.removeItem(atPath: dir) }
        let model = ToolReportModel(file: try report(dir), command: "/nonexistent", home: dir)
        try draw("tools", MyToolsView(file: "/nonexistent", report: ToolReportView(model: model)).padding(20), 700, 340)
    }
    private func draw(_ name: String, _ view: some View, _ w: CGFloat, _ h: CGFloat) throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: w, height: h), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: view.frame(width: w, height: h).background(Color.white)); window.contentView = host
        host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:])); XCTAssertGreaterThan(png.count, 5000, name)
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png"); a.name = "mac-" + name; a.lifetime = .keepAlways; add(a)
    }
}
