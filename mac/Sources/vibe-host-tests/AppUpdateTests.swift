import Darwin
import Foundation
import notify
import VibeHostCore

// `app_update` (helper 0.16.7, build 80): the phone asks Kitestring for Mac to check for updates.
// Everything in the fixture's HOME; the notification name is a test one (VIBETERM_TEST_APP_UPDATE_NAME,
// only `kitestring.test.*` is accepted), so the user's own App never sees these, and `open` is a stub.

final class SeenFlag: @unchecked Sendable { var value = false }

/// Runs `body` and reports whether `name` arrived as a distributed and as a Darwin notification.
@MainActor func appUpdateSignals(_ name: String, expect: Bool, _ body: () throws -> Void) rethrows -> (distributed: Bool, darwin: Bool) {
    let seen = SeenFlag()
    let observer = DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in seen.value = true }
    defer { DistributedNotificationCenter.default().removeObserver(observer) }
    var token: Int32 = 0, check: Int32 = 0
    _ = notify_register_check(name, &token)
    defer { _ = notify_cancel(token) }
    _ = notify_check(token, &check)   // the first check after registering always reports one
    try body()
    let deadline = Date().addingTimeInterval(expect ? 5 : 1.5)
    while !seen.value && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    check = 0
    _ = notify_check(token, &check)
    return (seen.value, check != 0)
}

/// A bundle laid out as Kitestring for Mac, with an Info.plist and an executable (a copy of
/// our test runner in its KiteFake mode, so a running "App" has that path).
func fakeApp(_ f: Fixture, bundleID: String = "sh.kitestring.test.fakeapp", updates: Bool = true) throws -> String {
    let app = try fakeBundle(f)
    try FileManager.default.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: CommandLine.arguments[0], toPath: app + "/Contents/MacOS/KiteFake")
    var info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "KiteFake", "CFBundlePackageType": "APPL"]
    if updates { info["SUFeedURL"] = "https://example.invalid/appcast.xml"; info["SUPublicEDKey"] = "dGVzdA==" }
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
    return app
}

/// What scripts/install.sh stages for `install --from-dir`.
func stagedDirectory(_ f: Fixture) throws -> String {
    let dir = f.root + "/stage", fm = FileManager.default
    try? fm.removeItem(atPath: dir)
    try fm.createDirectory(atPath: dir + "/zsh", withIntermediateDirectories: true)
    try fm.copyItem(atPath: f.host, toPath: dir + "/vibe-host")
    try fm.copyItem(atPath: repoRoot() + "/scripts/vibeterm-start.command", toPath: dir + "/vibeterm-start.command")
    for z in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] { try fm.copyItem(atPath: repoRoot() + "/scripts/zsh/" + z, toPath: dir + "/zsh/" + z) }
    return dir
}

@MainActor func appUpdateTests() {
    test("build 80 app_update：命令行安装 → not_installed、不发通知；hello 带 app_update") {
        let f = try Fixture()
        let name = "kitestring.test.app-update.\(getpid()).cli"
        f.env["VIBETERM_TEST_APP_UPDATE_NAME"] = name
        let features = try f.result(f.rpc("hello"))["features"] as? [String] ?? []
        try require(features.contains("app_update"), "hello.features 缺 app_update")
        // A command-line install (--from-dir, as scripts/install.sh does) writes no App record.
        try? FileManager.default.removeItem(atPath: f.config)
        let installed = try run(f.host, ["install", "--from-dir", try stagedDirectory(f), "--prefix-home", f.home], env: f.env)
        try require(installed.code == 0, "命令行安装失败：\(installed.out)\(installed.err)")
        try require(!FileManager.default.fileExists(atPath: f.home + "/.local/share/vibeterm/.app-bundle.json"), "命令行安装不该写 App 记录")
        var reply: [String: Any] = [:]
        let seen = try appUpdateSignals(name, expect: false) { reply = try f.result(f.rpc("app_update")) }
        try require(reply["app"] as? String == "not_installed" && reply["requested"] as? Bool == false && reply["launched"] == nil, "回复：\(reply)")
        try require(!seen.distributed && !seen.darwin, "命令行安装时不该发通知：\(seen)")
        try require(reply["update_command"] == nil, "没有更新记录时不给命令：\(reply)")

        // 0.16.9: install.sh's record and updater beside the helper → the command the phone types;
        // only with both; uninstall removes them and the marked clone (an unmarked folder stays).
        let share = f.home + "/.local/share/vibeterm"
        try "{\"repo\":\"/tmp/kite src\",\"login_item\":false}\n".write(toFile: share + "/.source.json", atomically: true, encoding: .utf8)
        reply = try f.result(f.rpc("app_update"))
        try require(reply["update_command"] == nil, "只有记录、没有 update.sh 时不给命令：\(reply)")
        try "#!/bin/sh\n".write(toFile: share + "/update.sh", atomically: true, encoding: .utf8)
        reply = try f.result(f.rpc("app_update"))
        try require(reply["update_command"] as? String == "sh " + shellQuoted(share + "/update.sh"), "update_command：\(reply)")
        try require(reply["app"] as? String == "not_installed" && reply["requested"] as? Bool == false, "其余字段照旧：\(reply)")
        try FileManager.default.createDirectory(atPath: share + "/source", withIntermediateDirectories: true)
        try "".write(toFile: share + "/source/.kitestring-update-clone", atomically: true, encoding: .utf8)
        let removed = try run(f.host, ["uninstall", "--prefix-home", f.home], env: f.env)
        try require(removed.code == 0, "卸载失败：\(removed.out)\(removed.err)")
        for path in ["/.source.json", "/update.sh", "/source"] {
            try require(!FileManager.default.fileExists(atPath: share + path), "卸载后还在：\(path)")
        }
    }

    test("build 80 app_update：App 安装的记录；运行中 → 发通知（distributed + Darwin）；没运行 → 后台打开并带检查参数；App 不在了 → not_installed；卸载删记录") {
        let f = try Fixture()
        let name = "kitestring.test.app-update.\(getpid()).app"
        f.env["VIBETERM_TEST_APP_UPDATE_NAME"] = name
        let openLog = f.root + "/open.log", stub = f.root + "/open-stub"
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(openLog)'\nexit \"${VIBETERM_TEST_OPEN_EXIT:-0}\"\n".write(toFile: stub, atomically: true, encoding: .utf8)
        _ = chmod(stub, 0o755)
        f.env["VIBETERM_TEST_OPEN_BIN"] = stub
        try? FileManager.default.removeItem(atPath: f.config)
        let app = try fakeApp(f)
        let installed = try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env)
        try require(installed.code == 0, "安装失败：\(installed.out)\(installed.err)")
        let recordPath = f.home + "/.local/share/vibeterm/.app-bundle.json"
        let record = try json(String(contentsOfFile: recordPath, encoding: .utf8))
        try require(record["bundle_id"] as? String == "sh.kitestring.test.fakeapp" && record["executable"] as? String == "KiteFake"
                    && record["path"] as? String == URL(fileURLWithPath: app).standardizedFileURL.path, "App 记录：\(record)")

        // Running: the notification goes out, nothing is opened.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/KiteFake"); process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        usleep(300_000)
        var reply: [String: Any] = [:]
        var seen = try appUpdateSignals(name, expect: true) { reply = try f.result(f.rpc("app_update")) }
        try require(reply["app"] as? String == "running" && reply["requested"] as? Bool == true && reply["launched"] == nil, "运行中：\(reply)")
        try require(seen.distributed && seen.darwin, "运行中应发两种通知：\(seen)")
        try require(!FileManager.default.fileExists(atPath: openLog), "运行中不该打开 App")

        // Not running: opened in the background with the check argument, then posted.
        process.terminate(); process.waitUntilExit()
        try require(process.terminationReason == .exit && process.terminationStatus == 0, "test App must exit cleanly")
        seen = try appUpdateSignals(name, expect: true) { reply = try f.result(f.rpc("app_update")) }
        try require(reply["app"] as? String == "not_running" && reply["launched"] as? Bool == true && reply["requested"] as? Bool == true, "没运行：\(reply)")
        let args = try String(contentsOfFile: openLog, encoding: .utf8).split(separator: "\n").map(String.init)
        try require(args == ["-g", record["path"] as! String, "--args", "--kite-check-for-updates"], "open 参数：\(args)")
        try require(seen.distributed && seen.darwin, "打开后也发通知：\(seen)")

        // Opening fails (no desktop session): not_running, nothing requested, no notification.
        f.env["VIBETERM_TEST_OPEN_EXIT"] = "1"
        seen = try appUpdateSignals(name, expect: false) { reply = try f.result(f.rpc("app_update")) }
        try require(reply["app"] as? String == "not_running" && reply["launched"] as? Bool == false && reply["requested"] as? Bool == false, "打不开：\(reply)")
        try require(!seen.distributed && !seen.darwin, "没打开时不发通知：\(seen)")

        // The App moved away: LaunchServices is asked by bundle ID; not found = not_installed,
        // nothing opened.
        try FileManager.default.moveItem(atPath: app, toPath: f.root + "/Moved.app")
        try? FileManager.default.removeItem(atPath: openLog)
        f.env["VIBETERM_TEST_OPEN_EXIT"] = "0"
        f.env["VIBETERM_TEST_APP_URL"] = "-"
        seen = try appUpdateSignals(name, expect: false) { reply = try f.result(f.rpc("app_update")) }
        try require(reply["app"] as? String == "not_installed" && reply["requested"] as? Bool == false, "App 不在了：\(reply)")
        try require(!FileManager.default.fileExists(atPath: openLog), "找不到时不该打开")
        // …and found by bundle ID when LaunchServices has it: that bundle is checked and opened.
        f.env["VIBETERM_TEST_APP_URL"] = f.root + "/Moved.app"
        reply = try f.result(f.rpc("app_update"))
        try require(reply["app"] as? String == "not_running" && reply["launched"] as? Bool == true, "按 bundle ID 打开成功：\(reply)")
        let args2 = try String(contentsOfFile: openLog, encoding: .utf8).split(separator: "\n").map(String.init)
        try require(args2 == ["-g", f.root + "/Moved.app", "--args", "--kite-check-for-updates"], "打开移走后的 App：\(args2)")
        // A moved App that runs is still found by its bundle ID.
        let moved = Process()
        moved.executableURL = URL(fileURLWithPath: f.root + "/Moved.app/Contents/MacOS/KiteFake"); moved.arguments = ["30"]
        try moved.run()
        defer { if moved.isRunning { moved.terminate() } }
        usleep(300_000)
        reply = try f.result(f.rpc("app_update"))
        try require(reply["app"] as? String == "running", "移走后运行中：\(reply)")
        moved.terminate(); moved.waitUntilExit()
        try require(moved.terminationReason == .exit && moved.terminationStatus == 0, "moved test App must exit cleanly")

        // A later command-line install keeps the record (the App may still be there; it records
        // itself at launch anyway); uninstall removes it.
        let cli = try run(f.host, ["install", "--from-dir", try stagedDirectory(f), "--prefix-home", f.home], env: f.env)
        try require(cli.code == 0, "命令行再装失败：\(cli.out)\(cli.err)")
        try require(FileManager.default.fileExists(atPath: recordPath), "命令行再装不该删 App 记录")
        let uninstall = try run(f.host, ["uninstall", "--prefix-home", f.home], env: f.env)
        try require(uninstall.code == 0, "卸载失败：\(uninstall.out)\(uninstall.err)")
        try require(!FileManager.default.fileExists(atPath: recordPath), "卸载后 App 记录应删除")
        reply = try f.result(f.rpc("app_update"))
        try require(reply["app"] as? String == "not_installed", "卸载后：\(reply)")
    }

    test("build 80 app_update：没有更新地址的构建（本地/自用版）→ requested false、updates not_configured，不发通知、不打开") {
        let f = try Fixture()
        let name = "kitestring.test.app-update.\(getpid()).unconfigured"
        f.env["VIBETERM_TEST_APP_UPDATE_NAME"] = name
        let openLog = f.root + "/open.log", stub = f.root + "/open-stub"
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(openLog)'\n".write(toFile: stub, atomically: true, encoding: .utf8)
        _ = chmod(stub, 0o755)
        f.env["VIBETERM_TEST_OPEN_BIN"] = stub
        try? FileManager.default.removeItem(atPath: f.config)
        let app = try fakeApp(f, updates: false)
        try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装失败")
        var reply: [String: Any] = [:]
        var seen = try appUpdateSignals(name, expect: false) { reply = try f.result(f.rpc("app_update")) }
        try require(reply["app"] as? String == "not_running" && reply["requested"] as? Bool == false && reply["updates"] as? String == "not_configured", "没运行：\(reply)")
        try require(!seen.distributed && !seen.darwin && !FileManager.default.fileExists(atPath: openLog), "不该发通知或打开")
        // Moved, and the bundle Launch Services finds has no update feed either: not opened.
        try FileManager.default.moveItem(atPath: app, toPath: f.root + "/Moved.app")
        f.env["VIBETERM_TEST_APP_URL"] = f.root + "/Moved.app"
        reply = try f.result(f.rpc("app_update"))
        try require(reply["requested"] as? Bool == false && reply["updates"] as? String == "not_configured", "移走后：\(reply)")
        try require(!FileManager.default.fileExists(atPath: openLog), "移走后也不该打开")
        try FileManager.default.moveItem(atPath: f.root + "/Moved.app", toPath: app)
        f.env["VIBETERM_TEST_APP_URL"] = nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/KiteFake"); process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        usleep(300_000)
        seen = try appUpdateSignals(name, expect: false) { reply = try f.result(f.rpc("app_update")) }
        try require(reply["app"] as? String == "running" && reply["requested"] as? Bool == false && reply["updates"] as? String == "not_configured", "运行中：\(reply)")
        try require(!seen.distributed && !seen.darwin, "不该发通知：\(seen)")
    }

    test("build 80 app_update：固定的通知名与启动参数；测试用名只接受 kitestring.test.*") {
        try require(AppUpdateSignal.name == "kitestring.mac.check-for-updates" && AppUpdateSignal.launchArgument == "--kite-check-for-updates", "固定名")
        try require(AppUpdateSignal.postedName([:]) == AppUpdateSignal.name, "缺省")
        try require(AppUpdateSignal.postedName(["VIBETERM_TEST_APP_UPDATE_NAME": "com.example.other"]) == AppUpdateSignal.name, "非测试前缀不采用")
        try require(AppUpdateSignal.postedName(["VIBETERM_TEST_APP_UPDATE_NAME": "kitestring.test.x"]) == "kitestring.test.x", "测试前缀")
    }
}
