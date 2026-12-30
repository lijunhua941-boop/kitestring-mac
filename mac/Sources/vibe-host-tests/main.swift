import CryptoKit
import Foundation
import Darwin
import ImageIO
import VibeHostCore

// A locally built test process stands in for a running App. Do not copy Apple's
// platform-signed /bin/sleep into an App bundle: its termination produces crash reports.
if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "KiteFake" {
    signal(SIGTERM) { _ in _exit(0) }
    sleep(30)
    exit(0)
}

// The test executable also acts as a fake CLI when linked as "tailscale".
if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "tailscale" {
    if ProcessInfo.processInfo.environment["VIBETERM_TEST_CLOSE_PIPES"] == "1" {
        _ = close(STDOUT_FILENO); _ = close(STDERR_FILENO); sleep(15); exit(0)
    }
    if ProcessInfo.processInfo.environment["VIBETERM_TEST_TAILSCALE_SLEEP"] == "1" { sleep(15) }
    if CommandLine.arguments.dropFirst().first == "whois" {
        FileHandle.standardOutput.write(Data(#"{"Node":{"Name":"test-phone.example.ts.net.","Hostinfo":{"Hostname":"Test iPhone"}}}"#.utf8))
        exit(0)
    }
    FileHandle.standardError.write(Data(repeating: 120, count: 131_072))
    let output = CommandLine.arguments.dropFirst().first == "debug"
        ? #"{"ShieldsUp":false,"ExitNodeID":""}"#
        : #"{"BackendState":"Running","Self":{"Online":true}}"#
    FileHandle.standardOutput.write(Data((output + "\n").utf8))
    exit(0)
}

// Asked to, the test executable stands in for an agent process: it holds a file open with the
// environment it was given (Apple's own binaries such as /bin/sleep hide their environment).
if let hold = ProcessInfo.processInfo.environment["VIBETERM_TEST_HOLD"] {
    let fd = open(hold, O_RDONLY)
    sleep(30); _ = close(fd); exit(0)
}

// The loopback-only alert fixture has its own home and registration.
if let arg = ProcessInfo.processInfo.environment["VIBETERM_TEST_TOOL_TIME"], let time = Double(arg),
   ProcessInfo.processInfo.environment["VIBETERM_PUSH_URL"]?.hasPrefix("http://127.0.0.1:") == true {
    let free = Int64(ProcessInfo.processInfo.environment["VIBETERM_TEST_FREE"] ?? "") ?? 80_000_000_000
    ToolAlerts.check(at: Date(timeIntervalSince1970: time), volume: (500_000_000_000, free))
    exit(0)
}

// hooks.py opens an alert's `enc` with the phone's key (helper 0.19.0, push_brief): argv session, enc.
if let key = ProcessInfo.processInfo.environment["VIBETERM_TEST_OPEN_ENC_KEY"] {
    exit(openEnc(key: key, session: CommandLine.arguments[1], enc: CommandLine.arguments[2]).map { print($0); return 0 } ?? 1)
}

// The helper's messages in Chinese for every check that reads them (and the Python suites this
// runner starts); the English and Spanish wording has its own test.
setenv("VIBETERM_LANG", "zh-Hans", 0)

struct Result { let code: Int32; let out: String; let err: String }
func run(_ file: String, _ args: [String], env: [String: String], input: String? = nil) throws -> Result {
    let p = Process(); p.executableURL = URL(fileURLWithPath: file); p.arguments = args; p.environment = env
    let out = Pipe(), err = Pipe(), stdin = Pipe()
    p.standardOutput = out; p.standardError = err
    if input != nil { p.standardInput = stdin }
    try p.run()
    if let input { stdin.fileHandleForWriting.write(Data(input.utf8)); try? stdin.fileHandleForWriting.close() }
    let output = out.fileHandleForReading.readDataToEndOfFile()
    let error = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return Result(code: p.terminationStatus, out: String(decoding: output, as: UTF8.self), err: String(decoding: error, as: UTF8.self))
}
func runData(_ file: String, _ args: [String], env: [String: String], input: Data) throws -> Result {
    let p = Process(); p.executableURL = URL(fileURLWithPath: file); p.arguments = args; p.environment = env
    let out = Pipe(), err = Pipe(), stdin = Pipe()
    p.standardOutput = out; p.standardError = err; p.standardInput = stdin
    try p.run()
    let writer = Thread { stdin.fileHandleForWriting.write(input); try? stdin.fileHandleForWriting.close() }
    writer.start()
    let output = out.fileHandleForReading.readDataToEndOfFile()
    let error = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return Result(code: p.terminationStatus, out: String(decoding: output, as: UTF8.self), err: String(decoding: error, as: UTF8.self))
}
func json(_ text: String) throws -> [String: Any] {
    guard let data = text.data(using: .utf8), let v = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure("无效 JSON：\(text.prefix(200))") }
    return v
}
func encoded(_ object: [String: Any]) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}
func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(message) }
}
struct Failure: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }

final class Fixture {
    let root: String, home: String, socket: String, config: String, host: String, tmux: String
    var env: [String: String]
    init() throws {
        var template = Array("/tmp/vt-test.XXXXXX".utf8CString)
        guard let ptr = mkdtemp(&template) else { throw Failure("无法创建临时目录") }
        root = String(cString: ptr); home = root + "/h"; socket = root + "/s"
        config = home + "/.local/share/vibeterm/tmux.conf"
        host = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("vibe-host").path
        tmux = ProcessInfo.processInfo.environment["VT_TEST_TMUX"] ?? "/opt/homebrew/bin/tmux"
        try FileManager.default.createDirectory(atPath: (config as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        try "# VibeTerm managed tmux config v2\nset -g remain-on-exit on\nset -g exit-empty off\nset -g window-size latest\nset -g status off\n".write(toFile: config, atomically: true, encoding: .utf8)
        env = ProcessInfo.processInfo.environment
        env["HOME"] = home; env["VIBETERM_STATE_DIR"] = root + "/state"
        env["VIBETERM_TMUX_SOCKET"] = socket; env["VIBETERM_TMUX_BIN"] = tmux
        env["VIBETERM_AUTHORIZED_KEYS"] = home + "/.ssh/authorized_keys"
        env["VIBETERM_AGENT_OVERRIDE_claude"] = "/bin/cat"
        env["VIBETERM_AGENT_OVERRIDE_codex"] = "/bin/cat"
        // The checks below read the helper's Chinese messages; its English and Spanish wording
        // (HostLanguage, 0.11.1) has its own test.
        env["VIBETERM_LANG"] = "zh-Hans"
        env.removeValue(forKey: "TMUX")
        env.removeValue(forKey: "SSH_CONNECTION")
        env.removeValue(forKey: "XPC_SERVICE_NAME")
    }
    deinit {
        _ = try? run(tmux, ["-S", socket, "kill-server"], env: env)
        try? FileManager.default.removeItem(atPath: root)
    }
    func rpc(_ op: String, _ params: [String: Any] = [:], id: String? = nil) throws -> [String: Any] {
        var request: [String: Any] = ["v": 1, "op": op, "params": params]
        if let id { request["request_id"] = id }
        return try raw(try encoded(request))
    }
    func raw(_ input: String) throws -> [String: Any] { try json(run(host, ["rpc"], env: env, input: input).out) }
    func result(_ response: [String: Any]) throws -> [String: Any] {
        try require(response["ok"] as? Bool == true, "RPC 错误：\(response)")
        guard let v = response["result"] as? [String: Any] else { throw Failure("缺少 result") }
        return v
    }
    func error(_ response: [String: Any]) -> String { (response["error"] as? [String: Any])?["code"] as? String ?? "" }
    func create(_ agent: String = "claude", cwd: String? = nil, title: String? = nil, id: String? = nil) throws -> [String: Any] {
        var params: [String: Any] = ["agent": agent, "cwd": cwd ?? home, "allow_background_server": true]
        if let title { params["title"] = title }
        return try result(rpc("create", params, id: id))
    }
    func tm(_ args: [String]) throws -> Result { try run(tmux, ["-u", "-S", socket, "-f", config] + args, env: env) }
}

func repoRoot() -> String {
    URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().path
}

let tmuxAvailable: Bool = {
    guard let f = try? Fixture() else { return false }
    _ = try? f.tm(["new-session", "-d", "-s", "vt-probe", "/bin/cat"])
    return (try? f.tm(["list-sessions", "-F", "#{session_name}"]))?.out.contains("vt-probe") == true
}()
var passed = 0, failed = 0, skipped = 0
/// `VT_TEST_SHARD=2/3`: every third case from the second, so that a full run can go in parts side by side
/// (scripts/test_mac_shards.sh). Every case has its own fixture home and tmux socket.
let shard: (part: Int, of: Int)? = ProcessInfo.processInfo.environment["VT_TEST_SHARD"].map {
    let p = $0.split(separator: "/").compactMap { Int($0) }
    guard p.count == 2, p[1] > 0, (1...p[1]).contains(p[0]) else { print("VT_TEST_SHARD: want e.g. 2/3"); exit(2) }
    return (p[0], p[1])
}
var shardIndex = 0
@MainActor func test(_ name: String, requiresTmux: Bool = false, _ body: () throws -> Void) {
    if let filter = CommandLine.arguments.dropFirst().first, !name.contains(filter) { return }
    if let shard { shardIndex += 1; if (shardIndex - 1) % shard.of != shard.part - 1 { return } }
    defer { fflush(nil) } // Keep redirected CI logs useful while long integration checks run.
    if requiresTmux && !tmuxAvailable { skipped += 1; print("SKIP \(name): 临时 tmux socket 不可用"); return }
    do { try body(); passed += 1; print("PASS \(name)") }
    catch { failed += 1; print("FAIL \(name): \(error)") }
}

test("file streams：读端断开时错误回复正常退出、不崩溃") {
    let f = try Fixture()
    for command in ["file-get", "file-put"] {
        let process = Process(), output = Pipe(), input = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: f.host)
        process.arguments = [command]; process.environment = f.env
        process.standardInput = input; process.standardOutput = output.fileHandleForWriting
        process.standardError = errors
        try output.fileHandleForReading.close()
        try process.run()
        try output.fileHandleForWriting.close()
        try input.fileHandleForWriting.write(contentsOf: Data("{}\n".utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let error = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        try require(process.terminationReason == .exit && process.terminationStatus == 0,
                    "\(command) disconnected stdout crashed: \(process.terminationStatus) \(error)")
    }
}

test("hello、空列表和只读 doctor") {
    let f = try Fixture()
    let firstDoctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    try require(!FileManager.default.fileExists(atPath: f.root + "/state"), "doctor 创建了状态目录")
    try require(firstDoctor.contains(where: { $0["id"] as? String == "agent_override_claude" && $0["status"] as? String == "warn" }), "doctor 未提示覆盖变量")
    try require(!firstDoctor.contains(where: { $0["id"] as? String == "launch_agent" }), "doctor 仍检查已移除的 LaunchAgent")
    try require(firstDoctor.contains(where: { $0["id"] as? String == "login_item" && $0["status"] as? String == "warn" }), "doctor 未报告缺失的登录项安装记录")
    try require(!firstDoctor.contains(where: { $0["id"] as? String == "tcc_probe" }), "server 未运行时执行了 TCC 探测")
    let hello = try f.result(f.rpc("hello"))
    try require(hello["helper_version"] as? String == helperVersion && hello["protocol"] as? Int == 1, "版本错误")
    let list = try f.result(f.rpc("list"))
    try require((list["sessions"] as? [[String: Any]])?.isEmpty == true, "初始列表非空")
}

test("0.22.0 doctor：远程查看与操作一项；App 装的助手、登录项没开时指向 App 的「登录时启动」") {
    let f = try Fixture()
    func check(_ id: String) throws -> [String: Any] {
        let checks = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
        return checks.first { $0["id"] as? String == id } ?? [:]
    }
    var d = try check("desktop")
    try require(d["status"] as? String == "info" && d["message_code"] as? String == "desktop_off", "关着：\(d)")
    let desktop = f.root + "/state/desktop"
    try FileManager.default.createDirectory(atPath: desktop, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    FileManager.default.createFile(atPath: desktop + "/enabled", contents: Data(), attributes: [.posixPermissions: 0o600])
    d = try check("desktop")
    try require(d["status"] as? String == "warn" && d["message_code"] as? String == "desktop_no_app", "开着、找不到 App：\(d)")
    FileManager.default.createFile(atPath: desktop + "/listen_failed", contents: Data(), attributes: [.posixPermissions: 0o600])
    d = try check("desktop")
    try require(d["status"] as? String == "warn" && d["message_code"] as? String == "desktop_listener_failed", "监听失败：\(d)")
    try require(FileManager.default.fileExists(atPath: desktop + "/enabled"), "doctor 只读")
    // Installed by the App (its record), its login item off: the warning names the App's toggle.
    let bundle = f.home + "/Applications/Kitestring.app"
    try FileManager.default.createDirectory(atPath: bundle + "/Contents/MacOS", withIntermediateDirectories: true)
    try "#!/bin/sh\n".write(toFile: bundle + "/Contents/MacOS/Kitestring", atomically: true, encoding: .utf8)
    try FileManager.default.createDirectory(atPath: f.home + "/.local/share/vibeterm", withIntermediateDirectories: true)
    Installer(home: f.home).recordApp(bundle: bundle)
    var login = try check("login_item")
    try require(login["status"] as? String == "warn" && login["message_code"] as? String == "login_item_app_off", "App 的登录项没开：\(login)")
    try (bundle + "\n").write(toFile: f.home + "/.local/share/vibeterm/.login-item-app", atomically: true, encoding: .utf8)
    login = try check("login_item")
    try require(login["status"] as? String == "info" && login["message_code"] as? String == "login_item_app", "App 的登录项开着：不再警告：\(login)")
}

test("0.22.0 hello 的 dictation：只读文件，不连网络；App 的本机听写还没应答时 ready=false") {
    let f = try Fixture()
    f.env.removeValue(forKey: "VIBETERM_DICTATE_URL")
    func dictation() throws -> [String: Any] {
        let hello = try f.result(f.rpc("hello"))
        try require((hello["features"] as? [String])?.contains("dictation_status") == true, "缺 dictation_status 功能")
        return hello["dictation"] as? [String: Any] ?? [:]
    }
    var d = try dictation()
    try require(d["configured"] as? Bool == false && d["where"] as? String == "none" && d["ready"] == nil, "未设置：\(d)")
    // dictation.json pointing at this Mac (a service nobody answers on: hello must not wait or probe).
    try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    try #"{"url":"http://127.0.0.1:3005"}"#.write(toFile: f.root + "/state/dictation.json", atomically: true, encoding: .utf8)
    let started = Date()
    d = try dictation()
    try require(d["configured"] as? Bool == true && d["where"] as? String == "local" && d["ready"] == nil, "本机、不是 App 的服务：\(d)")
    try require(Date().timeIntervalSince(started) < 5, "hello 等了网络")
    let support = f.home + "/Library/Application Support/Kitestring/Dictation"
    try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: true)
    try #"{"enabled":true,"runtime":"r1","phone":true}"#.write(toFile: support + "/state.json", atomically: true, encoding: .utf8)
    d = try dictation()
    try require(d["where"] as? String == "local" && d["ready"] as? Bool == false, "App 已开启、还没应答：\(d)")
    try #"{"enabled":true,"runtime":"r1"}"#.write(toFile: support + "/state.json", atomically: true, encoding: .utf8)
    d = try dictation()
    try require(d["ready"] as? Bool == true, "App 的服务应答过：\(d)")
    for bad in [#"{"enabled":1}"#, #"{"enabled":true,"phone":1}"#, #"{"enabled":true,"phone":null}"#,
                #"{"enabled":true,"phone":"false"}"#] {
        try bad.write(toFile: support + "/state.json", atomically: true, encoding: .utf8)
        d = try dictation()
        try require(d["ready"] == nil, "异常状态不能当作听写已经应答")
    }
    try #"{"enabled":false,"runtime":"r1"}"#.write(toFile: support + "/state.json", atomically: true, encoding: .utf8)
    d = try dictation()
    try require(d["configured"] as? Bool == true && d["ready"] == nil, "App 关着，3005 是别人的服务：\(d)")
    f.env["VIBETERM_DICTATE_URL"] = "https://other-mac.example.ts.net"
    d = try dictation()
    try require(d["configured"] as? Bool == true && d["where"] as? String == "remote" && d["ready"] == nil, "另一台 Mac：\(d)")
    f.env["VIBETERM_DICTATE_URL"] = "http://evil.example.com"
    d = try dictation()
    try require(d["configured"] as? Bool == false && d["where"] as? String == "none", "不允许的地址当作未设置：\(d)")
}

test("诊断列出 SSH 主机密钥指纹：只读公钥文件、与 ssh-keygen -lf 相同；doctor RPC 不带") {
    let f = try Fixture()
    let dir = f.root + "/etc-ssh", pub = f.root + "/etc-ssh/ssh_host_ed25519_key.pub", key = f.root + "/etc-ssh/ssh_host_ed25519_key"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@example\n".write(toFile: pub, atomically: true, encoding: .utf8)
    // A stand-in private key the check must never open: unreadable, with a sentinel inside.
    try "PRIVATE-SENTINEL\n".write(toFile: key, atomically: true, encoding: .utf8)
    _ = chmod(key, 0)
    f.env["VIBETERM_SSH_HOST_KEY_DIR"] = dir
    let keygen = try run("/usr/bin/ssh-keygen", ["-lf", pub], env: f.env).out
    guard let expected = keygen.split(separator: " ").first(where: { $0.hasPrefix("SHA256:") }) else { throw Failure("ssh-keygen 没有输出指纹：\(keygen)") }
    var doctor = try run(f.host, ["doctor"], env: f.env).out
    try require(doctor.contains("[info] host_key:") && doctor.contains("ED25519 \(expected)"), "doctor 没列出与 ssh-keygen 相同的指纹（\(expected)）：\(doctor)")
    try require(!doctor.contains("PRIVATE-SENTINEL"), "doctor 输出了私钥文件内容")
    let checks = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    try require(!checks.isEmpty && !checks.contains { $0["id"] as? String == "host_key" }, "doctor RPC 不该带主机密钥指纹")
    try FileManager.default.removeItem(atPath: pub)
    doctor = try run(f.host, ["doctor"], env: f.env).out
    try require(doctor.contains("[warn] host_key:"), "没有主机公钥时应提示：\(doctor)")
    _ = chmod(key, 0o600)
}

test("Tool checks require opt-in, a paired host, a UUID and an exact action") {
    let f = try Fixture()
    let host = try f.result(f.rpc("hello"))["host_id"] as! String
    let id = UUID().uuidString
    let root = f.home + "/.local/state/kite-tools"
    let script = f.home + "/bin/kite-tools"
    let fm = FileManager.default
    let request = ["host_id":host, "action":"inspect", "id":id]
    try require(f.error(try f.rpc("tool_check", request)) == "bad_request", "disabled")
    for dir in [root, f.home + "/bin"] {
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
    }
    for (path,text,mode) in [(root+"/enabled-v1","",0o600),(root+"/versions.py","pass\n",0o600),(script,"#!/bin/sh\necho ok\n",0o700)] {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        _ = chmod(path, mode_t(mode))
    }
    for change in [["action":"run"],["host_id":"wrong"],["id":"../bad"],["path":"bad"]] {
        let bad = request.merging(change) { _, new in new }
        try require(f.error(try f.rpc("tool_check", bad)) == "bad_request", "shape")
    }
    try require(try f.result(f.rpc("tool_check", request))["outcome"] as? String == "ok", "opted in")
    _ = mkfifo(root+"/links.json", 0o600)
    let result = try run(f.host, ["tools"], env: f.env)
    try require(result.code == 0 && result.out.contains("unknown"), "missing evidence and FIFO")
    func publish(_ name: String, _ json: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: root+"/"+name), options:.atomic)
    }
    let old = Date().addingTimeInterval(-90).ISO8601Format()
    let recent = Date().ISO8601Format()
    try publish("versions.active", ["id":id])
    try publish(id+".json", ["id":id, "action":"upgrade", "at":old, "outcome":"pending"])
    try publish("versions.json", ["id":id, "items":[
        "claude":["current":"2.3.4","latest":"2.3.4","phase":"verified","at":recent],
        "codex":["current":"1.2.3","latest":"private-field","phase":"updating","at":recent]]])
    try publish("inspect.json", ["at":Date().addingTimeInterval(-400).ISO8601Format(),
                                 "rows":["project":["state":"ok","count":0],"extra":["state":"private-field"]]])
    try publish("presence.json", ["at":recent, "host":"A","rows":[
        "jobs":["state":"busy","count":2],"project":["state":"ok"],"peerA":["state":"ok"]]])
    let probe = try run(f.host, ["tools"], env:f.env)
    let data = try JSONSerialization.jsonObject(with: Data(probe.out.utf8)) as! [String:Any]
    let versions = data["versions"] as! [String:[String:Any]]
    try require(!probe.out.contains("private-field") && versions["claude"]?["phase"] as? String == "verified", "allowlist")
    try require(versions["codex"]?["phase"] as? String == "unknown", "dead worker")
    try require((data["rows"] as? [String:[String:Any]])?["project"]?["state"] as? String == "stale", "expired")
    let indicators = data["rows"] as! [String:[String:Any]]
    try require(indicators["collector"]?["state"] as? String == "ok", "fresh collector")
    try require(indicators["jobs"]?["state"] as? String == "busy" &&
                indicators["jobs"]?["count"] as? Int == 2 && indicators["peerA"]?["state"] as? String == "unknown",
                "a passive sample cannot validate remote SSH or a manual project scan")
    let lease = open(root + "/" + id + ".lease", O_CREAT | O_RDWR, 0o600)
    try require(lease >= 0 && flock(lease, LOCK_EX | LOCK_NB) == 0, "lease")
    let live = try run(f.host, ["tools"], env:f.env)
    close(lease)
    try require(live.out.contains("updating"), "live worker")
    let next = UUID().uuidString.lowercased()
    try publish("fleet.active", ["id":next])
    try publish(next+".json", ["id":next,"action":"upgrade-c","at":recent,"outcome":"pending"])
    try publish("fleet.json", ["at":recent,"id":id,"action":"upgrade-all","finalCheck":true,
                               "hosts":["A":["phase":"offline","batch":id,"at":recent]]])
    let accepted = try run(f.host, ["tools"], env:f.env)
    let board = try JSONSerialization.jsonObject(with:Data(accepted.out.utf8)) as! [String:Any]
    let hosts = board["fleet"] as! [String:[String:Any]]
    try require(board["fleetID"] as? String == next && board["fleetAction"] as? String == "upgrade-c" &&
                board["finalCheck"] == nil && hosts.count == 1 && hosts["C"]?["phase"] as? String == "queued",
                "show the actual accepted scope before worker startup")
    let priorHour = Date().addingTimeInterval(-3700).ISO8601Format()
    try publish("fleet.json", ["at":recent,"id":next,"action":"upgrade-c",
                               "hosts":["C":["phase":"offline","batch":next,"at":priorHour]]])
    let lost = try run(f.host, ["tools"], env:f.env)
    try require(lost.out.contains("offline"), "live offline state never becomes stale")
    try publish(next+".json", ["id":next,"action":"upgrade-c","at":recent,"outcome":"unknown"])
    let finished = try run(f.host, ["tools"], env:f.env)
    try require(!finished.out.contains("offline"), "completed observations still expire")
    _ = chmod(script, 0o755)
    try require(f.error(try f.rpc("tool_check", request)) == "bad_request", "must be private")
    let unsafe = try run(f.host, ["tools"], env:f.env)
    let body = try JSONSerialization.jsonObject(with: Data(unsafe.out.utf8)) as! [String:Any]
    try require((body["rows"] as? [String:[String:Any]])?["collector"]?["state"] as? String == "blocked", "collector visible")
}

test("Desktop heartbeat belongs to the live GUI process and its original sample time") {
    let f = try Fixture(), fm = FileManager.default
    let directory = f.root + "/state/desktop"
    try fm.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
    try writeText(directory + "/enabled", "1")
    let now = Date()
    let fresh = DesktopHealth(screen: true, accessibility: true, posting: true, refused: false, console: .unlocked,
                              frame: true, press: true, now: now)
    try fresh.publish(directory)
    func status(_ at: Date) -> String { DesktopHealth.report(directory, now: at)["state"] ?? "" }
    try require(status(now) == "listening" && status(now.addingTimeInterval(24.99)) == "listening", "live process")
    try require(status(now.addingTimeInterval(25)) == "unavailable" && status(now.addingTimeInterval(-1)) == "unavailable", "expired or future")
    let file = URL(fileURLWithPath: directory + "/preflight-v1.json")
    let original = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String:Any]
    func publish(_ object: [String:Any]) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        try require(chmod(file.path, 0o600) == 0, "fixture mode")
    }
    var copy = original
    guard let micro = original["processMicro"] as? Int, let seconds = original["processStart"] as? Int else { throw Failure("missing process identity") }
    copy["processMicro"] = (micro + 1) % 1_000_000
    try publish(copy)
    try require(status(now) == "unavailable", "reuse within the same second")
    let other = try JSONDecoder().decode(DesktopHealth.self, from: Data(contentsOf: file))
    try require(fresh.shouldReplace(other) && !fresh.shouldReplace(fresh), "different in-memory identities require publishing")
    copy["processMicro"] = nil
    try publish(copy)
    try require(status(now) == "unavailable", "partial identity")
    copy["processStart"] = seconds + 1; copy["processMicro"] = micro
    try publish(copy)
    try require(status(now) == "unavailable", "different start second")
    copy["processStart"] = nil
    try publish(copy)
    try require(status(now) == "unavailable", "microseconds alone cannot verify a process")
    copy["processMicro"] = nil
    try publish(copy)
    try require(status(now) == "listening", "older GUI in a rolling upgrade")
    let legacy = try JSONDecoder().decode(DesktopHealth.self, from: Data(contentsOf: file))
    do {
        try legacy.publish(directory)
        throw Failure("new publishers must not omit their identity")
    } catch is CocoaError { }
    let before = Date(timeIntervalSince1970: Double(seconds) + Double(micro) / 1e6 - 0.001)
    copy["sampled"] = before.timeIntervalSinceReferenceDate
    try publish(copy)
    try require(status(before) == "unavailable", "older GUI record predates the process")
    let retired = Process()
    retired.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try retired.run(); retired.waitUntilExit()
    copy["process"] = retired.processIdentifier
    copy["sampled"] = Date().timeIntervalSinceReferenceDate
    try publish(copy)
    try require(status(Date()) == "unavailable", "exited process")
    copy["process"] = 1
    copy["sampled"] = before.timeIntervalSinceReferenceDate
    try publish(copy)
    try require(status(before) == "unavailable", "invalid pid")
}

test("Tool states follow verified evidence, and carry how loud they are") {
    let f = try Fixture()
    let root = f.home + "/.local/state/kite-tools"
    let fm = FileManager.default
    let net = f.home + "/Library/Application Support/ExitNodeGuardian", link = f.home + "/.local/state/agentlink"
    for dir in [root, f.home + "/bin", net, link] {
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
    }
    for (path,mode) in [(root+"/enabled-v1",0o600),(root+"/versions.py",0o600),(f.home+"/bin/kite-tools",0o700)] {
        try "x".write(toFile: path, atomically: true, encoding: .utf8); _ = chmod(path, mode_t(mode))
    }
    func put(_ path: String, _ json: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    func ago(_ s: Double) -> String { Date().addingTimeInterval(-s).ISO8601Format() }
    func rows() throws -> [String:[String:Any]] {
        let out = try run(f.host, ["tools"], env: f.env).out
        return (try JSONSerialization.jsonObject(with: Data(out.utf8)) as! [String:Any])["rows"] as! [String:[String:Any]]
    }
    let progress = f.root + "/state/disk-run.json", lock = f.root + "/state/disk.lock"
    try fm.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    func task() throws -> String {
        let row = try rows()["disk"]!
        try require(row["count"] as? Int != nil && (row["name"] == nil && row["job"] == nil), "only task and capacity")
        return row["task"] as? String ?? "absent"
    }
    try require(try task() == "idle", "no task")
    let gb: Int64 = 1_000_000_000
    for (free,total,expected) in [(15*gb-1,100*gb,"blocked"),(15*gb,100*gb,"warning"),
                                  (30*gb-1,300*gb,"blocked"),(30*gb,300*gb,"warning"),
                                  (40*gb-1,500*gb,"blocked"),(40*gb,500*gb,"ok"),
                                  (0,0,"unknown"),(2,1,"unknown")] {
        try require(DiskProbe.capacity(free,total) == expected, "disk boundary")
    }
    try put(progress, ["mode":"scan","at":Int(Date().timeIntervalSince1970),"done":0,"count":3])
    try require(try task() == "idle", "old unaffirmed progress")
    let fd = open(lock, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
    try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "lock")
    defer { close(fd) }
    try require(try task() == "busy", "old progress with lock")
    var record: [String:Any] = ["mode":"scan","name":"omit","job":UUID().uuidString,"state":"active",
                                "at":Int(Date().timeIntervalSince1970),"done":0,"count":1]
    try put(progress, record)
    try require(try task() == "busy", "active")
    record["at"] = Int(Date().timeIntervalSince1970) - 700
    try put(progress, record)
    try require(try task() == "stalled", "no progress")
    record["mode"] = "clean"
    try put(progress, record)
    try require(try task() == "slow", "deletion still running")
    flock(fd, LOCK_UN)
    try require(try task() == "interrupted", "interrupted")
    for (state, expected) in [("failed","failed"),("done","idle"),("bogus","unknown")] {
        record["state"] = state
        try put(progress, record)
        try require(try task() == expected, "terminal \(state)")
    }
    try fm.removeItem(atPath:progress)
    try fm.removeItem(atPath:lock)
    try require(mkfifo(lock, 0o600) == 0, "bad lock")
    try require(try task() == "unknown", "special file")
    try fm.removeItem(atPath:lock)
    try fm.createSymbolicLink(atPath:progress, withDestinationPath:lock)
    try require(try task() == "unknown", "broken link")
    try fm.removeItem(atPath: progress)
    func exit(_ phase: String, quiet: Double, beat: Double = 5, interval: Int? = nil, skew: Int = 0) throws -> [String:Any] {
        var record: [String: Any] = ["phase":phase,"heartbeatAt":ago(beat),"probe":["ok":false],
                                     "lastSuccessAt":(Date().timeIntervalSince1970 - quiet) * 1000]
        if let interval {
            let at = Int((Date().timeIntervalSince1970 - beat) * 1000) + skew
            record["observedAt"] = at; record["unverifiedSince"] = at - interval
        }
        try put(net + "/state.json", record)
        return try rows()["exit"]!
    }
    for phase in ["degraded","switching","healthy","waiting-tailscale"] {
        let blip = try exit(phase, quiet: 90)
        try require(blip["state"] as? String == "unknown" && blip["level"] == nil && (blip["age"] as? Int ?? 99) < 25, "blip \(phase) \(blip)")
    }
    try require(try exit("failover-verified", quiet: 8)["state"] as? String == "ok", "working replacement")
    try require(try exit("failover-verified", quiet: 800)["state"] as? String == "unknown", "contradictory failover")
    try require(try exit("selection-changed", quiet: 36000)["state"] as? String == "unknown", "manual selection discards old failure")
    try require(try exit("paused", quiet: 800)["state"] as? String == "idle", "paused")
    try require(try exit("degraded", quiet: -86400)["state"] as? String == "unknown", "future probe")
    try put(net + "/state.json", ["phase":"healthy","heartbeatAt":ago(5),"probe":["ok":true],
                                  "lastSuccessAt":(Date().timeIntervalSince1970 - 9) * 1000])
    try require(try rows()["exit"]?["state"] as? String == "ok", "current good probe")
    try put(net + "/state.json", ["phase":"healthy","heartbeatAt":ago(5),"probe":["ok":false]])
    try require(try rows()["exit"]?["state"] as? String == "unknown", "no last success")
    let desktop = f.root + "/state/desktop"
    try fm.createDirectory(atPath: desktop, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
    try writeText(desktop + "/enabled", "1")
    try writeText(desktop + "/listen_failed", "1")
    let failed = try rows()["remote"]!
    try require(failed["state"] as? String == "blocked" && failed["reason"] as? String == "listener_failed"
                && failed["ttl"] as? Int == 60 && failed["console"] == nil, "explicit failure of desktop listener")
    try fm.removeItem(atPath: desktop + "/listen_failed")
    for (console, expected) in [(DesktopHealth.Console.screen_locked, "unknown"), (.display_asleep,"unknown"),
                                (.login_window,"blocked"), (.unknown,"unknown"), (.unlocked,"ok")] {
        let health = DesktopHealth(screen: true, accessibility: true, posting: true, refused: false,
                                   console: console, frame: false, press: false)
        try health.publish(desktop)
        let entry = try rows()["remote"]!
        try require(entry["reason"] == nil && entry["ttl"] as? Int == 34 && entry["state"] as? String == expected && entry["console"] as? String == console.rawValue, "desktop preflight \(console)")
    }
    try DesktopHealth(screen: true, accessibility: true, posting: true, refused: true, console: .unlocked,
                      frame: true, press: true).publish(desktop)
    try require(try rows()["remote"]?["state"] as? String == "blocked", "failed input on trusted Mac")
    for phase in ["error","degraded","waiting-tailscale"] {
        try require(try exit(phase, quiet: 86400, interval: 30000)["state"] as? String == "unknown", "after sleep")
        try require(try exit(phase, quiet: 86400, interval: 600000)["state"] as? String == "warning", "ten minutes")
        try require(try exit(phase, quiet: 86400, interval: 600001)["state"] as? String == "blocked", "continuous")
        try require(try exit(phase, quiet: 86400, interval: 600001, skew: 120000)["state"] as? String == "warning", "unrelated stamp")
        try require(try exit(phase, quiet: 86400)["state"] as? String == "warning", "legacy never escalates")
    }
    let slow = try exit("degraded", quiet: 400), down = try exit("no-backup", quiet: 700, interval: 610000)
    try require(slow["state"] as? String == "warning" && slow["level"] as? String == "note", "slow \(slow)")
    try require(down["state"] as? String == "blocked" && down["level"] as? String == "act", "down \(down)")
    let silent = try exit("degraded", quiet: 700, beat: 500)
    try require(silent["state"] as? String == "stale" && silent["level"] == nil, "a stopped guardian proves nothing \(silent)")

    func login(_ claude: Bool, _ overall: String, _ codes: [String]) throws -> [String:[String:Any]] {
        try put(link + "/status.json", ["schema":"agentlink.status/1","context":"gui","checked_at":ago(120),"overall":overall,
            "claude":["logged_in":claude],"codex":["logged_in":true],"issues":codes.map { ["code":$0,"severity":"error"] }])
        return try rows()
    }
    var evidence: [String: Any] = ["schema":"agentlink.status/1","context":"gui","checked_at":ago(120),"overall":"ok",
        "claude":["logged_in":true],"codex":["logged_in":true],"issues":[],"live_checked_at":ago(100000),
        "live":["claude_to_codex":["ok":true,"at":String(ago(30).dropLast()) + ".123456Z"],"codex_to_claude":["ok":true]]]
    try put(link + "/status.json", evidence)
    let directions = try rows()
    try require(directions["agent"]?["state"] as? String == "ok" && directions["claude_to_codex"]?["state"] as? String == "ok"
        && directions["codex_to_claude"]?["state"] as? String == "stale", "independent observations")
    evidence["claude"] = ["logged_in":1]
    try put(link + "/status.json", evidence)
    try require(try rows()["agent"]?["state"] as? String == "unknown", "malformed login")
    evidence["claude"] = ["logged_in":true]
    evidence["checked_at"] = ago(1100)
    try put(link + "/status.json", evidence)
    try put(root + "/login-claude.json", ["at":ago(10)])
    let newer = try rows()
    try require(newer["agent"]?["state"] as? String == "pending" && newer["agent"]?["ttl"] as? Int == 600 &&
                (newer["agent"]?["age"] as? Int ?? 2000) < 20, "a recent request owns the summary age")
    try put(root + "/login-claude.json", ["at":ago(700)])
    let unverified = try rows()
    try require(unverified["agent"]?["state"] as? String == "stale" && unverified["claude"]?["state"] as? String == "stale", "pending rows expire together")
    try fm.removeItem(atPath:root + "/login-claude.json")
    evidence["stale"] = true
    try put(link + "/status.json", evidence)
    try require(try rows()["claude"]?["state"] as? String == "unknown", "explicitly stale")
    let lost = try login(false, "blocked", ["claude_logged_out"])
    try require(lost["claude"]?["level"] as? String == "act" && lost["agent"]?["level"] == nil, "one cause counts once")
    try put(root + "/login-claude.json", ["at":ago(10)])
    let again = try rows()["claude"]!
    try require(again["state"] as? String == "pending" && again["level"] == nil, "a newer login wins \(again)")
    try require(try rows()["agent"]?["state"] as? String == "pending", "summary follows pending verification")
    try require(try login(false,"blocked",["claude_logged_out","live_claude_failed"])["agent"]?["state"] as? String == "pending", "historical login and live failure pending")
    try require(try login(false,"blocked",["claude_logged_out","live_codex_failed"])["agent"]?["state"] as? String == "blocked", "unrelated live error remains")
    try require(try login(true,"attention",[])["agent"]?["state"] as? String == "warning", "unrelated warning")
    try require(try login(true,"blocked",["codex_logged_out"])["agent"]?["state"] as? String == "blocked", "different agent")
    _ = try login(false, "blocked", ["claude_logged_out"])
    try put(root + "/login-claude.json", ["at":ago(300)])
    try require(try rows()["claude"]?["state"] as? String == "blocked", "an older login does not")
    let past = try login(true, "blocked", ["live_codex_failed"])
    try require(past["agent"]?["state"] as? String == "warning" && past["agent"]?["level"] as? String == "note", "history is not an outage")
    try put(root + "/links.json", ["at":ago(2000),"rows":["home":["state":"ok"],"peerA":["state":"secret"]]])
    try put(root + "/inspect.json", ["at":ago(280),"rows":["relay":["state":"ok"]]])
    try put(root + "/presence.json", ["at":ago(250),"rows":["relay":["state":"ok"]]])
    try require(try rows()["relay"]?["state"] as? String == "ok", "consistent check has 300 seconds")
    try put(root + "/presence.json", ["at":ago(250),"rows":["relay":["state":"blocked"]]])
    try require(try rows()["relay"]?["state"] as? String == "stale", "never hide a later failure")
    try put(root + "/presence.json", ["at":ago(20),"rows":["relay":["state":"ok"]]])
    try require(try rows()["relay"]?["ttl"] as? Int == 210, "a fresh passive sample supersedes the check")
    let aged = try rows()
    try require(aged["home"]?["ttl"] as? Int == 300 && aged["claude"]?["ttl"] as? Int == 1200, "mobile aging uses the actual sample lifetime")
    try require(aged["home"]?["state"] as? String == "stale" && aged["home"]?["last"] as? String == "ok" && aged["home"]?["level"] == nil &&
                aged["peerA"]?["last"] == nil, "an aged check keeps only a known result")
}

test("Tool recovery only restores missing files with owner opt-in and verified local copies") {
    let f = try Fixture()
    let host = try f.result(f.rpc("hello"))["host_id"] as! String
    let root = f.home + "/.local/state/kite-tools"
    let script = f.home + "/bin/kite-tools"
    let fm = FileManager.default
    for folder in [root, root + "/recovery", f.home + "/bin", f.home + "/.claude/skills/kite-tools",
                   f.home + "/.codex/skills/kite-tools"] {
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
    }
    func put(_ path: String, _ value: String) throws {
        try value.write(toFile: path, atomically: true, encoding: .utf8)
        _ = chmod(path,0o600)
    }
    let files = ["versions.py":"pass\n","kite-tools":"#!/bin/sh\necho ok\n","SKILL.md":"tools\n"]
    for (file, text) in files { try put(root + "/recovery/" + file, text) }
    let hashes = files.mapValues { text in SHA256.hash(data: Data(text.utf8)).map { String(format:"%02x",$0) }.joined() }
    try put(root + "/recovery/files.json", String(decoding: try JSONSerialization.data(withJSONObject: hashes), as: UTF8.self))
    let key = UUID().uuidString.lowercased()
    func repair(_ id: String) throws -> String {
        try f.result(f.rpc("tool_check", ["host_id":host,"action":"restore-tools","id":id]))["outcome"] as! String
    }
    var cli = try run(f.host, ["tools","restore-tools",key], env:f.env)
    try require(cli.code != 0 && !fm.fileExists(atPath: script), "no recovery without marker")
    try put(root + "/enabled-v1","")
    let report = try run(f.host, ["tools"], env:f.env)
    let wire = try JSONSerialization.jsonObject(with: Data(report.out.utf8)) as! [String:Any]
    try require(wire["canRestore"] as? Bool == true && (wire["rows"] as? [String:[String:Any]])?["collector"]?["state"] as? String == "absent", "missing command diagnosed")
    try put(root + "/recovery/SKILL.md","wrong")
    try require(try repair(UUID().uuidString) == "blocked" && !fm.fileExists(atPath: script), "changed backup")
    try put(root + "/recovery/SKILL.md",files["SKILL.md"]!)
    try fm.createSymbolicLink(atPath: script, withDestinationPath: root + "/not-created")
    try require(try repair(UUID().uuidString) == "blocked" && !fm.fileExists(atPath: root + "/versions.py"), "dangling symlink")
    try fm.removeItem(atPath: script)
    try put(script,"custom")
    try require(try repair(UUID().uuidString) == "blocked" && String(contentsOfFile: script, encoding:.utf8) == "custom", "no overwrite")
    try fm.removeItem(atPath: script)
    try fm.removeItem(atPath: f.home + "/.codex/skills")
    try fm.createSymbolicLink(atPath:f.home + "/.codex/skills",withDestinationPath:root)
    try require(try repair(UUID().uuidString) == "blocked" && !fm.fileExists(atPath:root + "/kite-tools"),"parent link")
    try fm.removeItem(atPath: f.home + "/.codex/skills")
    try require(try repair(key) == "ok" && access(script,X_OK) == 0, "repaired")
    try fm.removeItem(atPath: script)
    try fm.removeItem(atPath: f.home + "/bin")
    try require(try repair(key) == "ok" && !fm.fileExists(atPath:script), "no replay")
    cli = try run(f.host, ["tools","restore-tools",UUID().uuidString], env:f.env)
    try require(cli.code == 0 && cli.out.contains("ok") && access(script,X_OK) == 0, "local agent recovery")
    try require(try String(contentsOfFile: f.home + "/.codex/skills/kite-tools/SKILL.md",encoding:.utf8) == "tools\n", "skills")
}

test("desktop_repair checks host, API shape and local opt-in") {
    let f = try Fixture()
    let hello = try f.result(f.rpc("hello"))
    guard let host = hello["host_id"] as? String, !host.isEmpty,
          (hello["features"] as? [String])?.contains("desktop_repair") == true else {
        throw Failure("missing repair capability")
    }
    for params: [String: Any] in [
        ["action":"resume", "host_id":"wrong"],
        ["action":"run", "host_id":host],
        ["action":"screen", "host_id":host],
        ["action":"resume", "host_id":host, "instance":UUID().uuidString],
        ["action":"resume", "host_id":host, "path":"/tmp/not-accepted"]
    ] {
        try require(f.error(try f.rpc("desktop_repair", params)) == "bad_request", "invalid repair request")
    }
    let status = try f.result(f.rpc("desktop_repair", ["host_id":host, "action":"resume"]))
    try require(status["outcome"] as? String == "disabled", "no wake without local opt-in")
}

test("RPC 无 tmux 输入校验") {
    let f = try Fixture()
    try require(f.error(try f.raw(String(repeating: "x", count: 65537))) == "too_large", "长度限制")
    try require(f.error(try f.raw("{")) == "bad_request", "非法 JSON")
    try require(f.error(try f.raw(#"{"v":2,"op":"list"}"#)) == "unsupported_version", "协议版本")
    try require(f.error(try f.rpc("nope")) == "unknown_op", "未知 op")
    try require(f.error(try f.rpc("create", ["agent":"other","cwd":f.home])) == "invalid_agent", "agent")
    for (path, code) in [("relative", "invalid_path"), (f.root + "/absent", "cwd_not_found"), (f.config, "not_a_directory")] {
        try require(f.error(try f.rpc("create", ["agent":"claude","cwd":path])) == code, "路径错误码 \(code)")
    }
    try require(f.error(try f.rpc("rename", ["id":"../x","title":"x"])) == "invalid_id", "UUID")
    try require(f.error(try f.rpc("create", ["agent":"claude","cwd":f.home,"title":"bad\nline"])) == "invalid_title", "标题换行")
    try require(f.error(try f.raw(#"{"v":1,"op":"list","request_id":"bad space"}"#)) == "bad_request", "request_id")
    for value: Any in [[], ["--danger"], NSNull()] {
        let response = try f.rpc("create", ["agent":"claude", "cwd":f.home, "args":value])
        try require(f.error(response) == "bad_request", "远程 args 未拒绝")
        let message = (response["error"] as? [String: Any])?["message"] as? String ?? ""
        try require(message.contains("远程创建不支持附加参数"), "错误提示不明确")
    }
    try require(f.error(try f.rpc("doctor", ["port": 0])) == "bad_request", "非法端口未拒绝")
}

test("hello 在受限 PATH 下通过登录 shell 发现 agent") {
    let f = try Fixture()
    let bin = f.home + "/agent-bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: bin + "/claude", withDestinationPath: "/usr/bin/true")
    let shell = getpwuid(getuid())?.pointee.pw_shell.flatMap { String(cString: $0) } ?? "/bin/zsh"
    let profile = shell.hasSuffix("/bash") ? ".bash_profile" : ".zprofile"
    try "export PATH=\"\(bin):$PATH\"\n".write(toFile: f.home + "/" + profile, atomically: true, encoding: .utf8)
    var env = f.env; env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    // Shell discovery itself: without the cache (0.16.1 keeps "codex not found" for a minute and
    // would answer the second hello below from the first; test「E-3」covers the cache).
    env["VIBETERM_AGENT_CACHE"] = "0"
    let response = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"hello"}"#).out)
    let agents = try f.result(response)["agents"] as? [String: [String: Any]] ?? [:]
    try require(agents["claude"]?["found"] as? Bool == true, "受限 PATH 下误报 claude 缺失")
    try require(agents["claude"]?["via"] as? String == "login", "未报告 login 来源")
    try require(agents["codex"]?["via"] != nil, "codex 缺少 via 字段")
    if shell.hasSuffix("/zsh") {
        try "export PATH=\"/usr/bin:/bin\"\n".write(toFile: f.home + "/.zprofile", atomically: true, encoding: .utf8)
        try "export PATH=\"\(bin):$PATH\"\n".write(toFile: f.home + "/.zshrc", atomically: true, encoding: .utf8)
        let fallback = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"hello"}"#).out)
        let fallbackAgents = try f.result(fallback)["agents"] as? [String: [String: Any]] ?? [:]
        try require(fallbackAgents["claude"]?["via"] as? String == "interactive", "未从交互 shell 回退发现 agent")
    }
}

test("doctor 并发排空大量 stderr 与 Tailscale CLI 发现") {
    let f = try Fixture()
    let bin = f.home + "/fake-bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    try FileManager.default.createSymbolicLink(atPath: bin + "/tailscale", withDestinationPath: selfPath)
    var env = f.env; env["PATH"] = bin + ":/usr/bin:/bin:/usr/sbin:/sbin"
    let response = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"doctor"}"#).out)
    let checks = try f.result(response)["checks"] as? [[String: Any]] ?? []
    let message = checks.first(where: { $0["id"] as? String == "tailscale" })?["message"] as? String ?? ""
    try require(message.contains("CLI=\(bin)/tailscale") && message.contains("BackendState=Running"), "未使用 PATH 中的 CLI 或 stderr 阻塞：\(message)")
    try require(message.contains("CFBundleIdentifier="), "缺少 bundle id")
    let keychain = checks.first(where: { $0["id"] as? String == "keychain" })?["message"] as? String ?? ""
    try require(keychain.contains("show-keychain-info 返回码") && keychain.contains("SSH 安全会话"), "钥匙串诊断提示不完整")
}

test("Tailscale CLI 五秒超时") {
    let f = try Fixture()
    let bin = f.home + "/fake-bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    try FileManager.default.createSymbolicLink(atPath: bin + "/tailscale", withDestinationPath: selfPath)
    var env = f.env; env["PATH"] = bin + ":/usr/bin:/bin:/usr/sbin:/sbin"
    env["VIBETERM_TEST_TAILSCALE_SLEEP"] = "1"
    let start = Date()
    let response = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"doctor"}"#).out)
    let checks = try f.result(response)["checks"] as? [[String: Any]] ?? []
    let message = checks.first(where: { $0["id"] as? String == "tailscale" })?["message"] as? String ?? ""
    try require(message.contains("CLI=\(bin)/tailscale") && message.contains("5 秒内无法读取状态"), "假 CLI 超时未报告：\(message)")
    try require(Date().timeIntervalSince(start) < 12, "CLI 超时未在合理时间内返回")
}

test("命令超时返回专用退出码") {
    let start = Date()
    let result = try command("/bin/sleep", ["15"], timeout: 0.2)
    try require(result.code == commandTimeoutExitCode && !result.exitedNormally, "未返回超时退出码")
    let one = try command("/bin/sh", ["-c", "exit 1"], timeout: 2)
    let signal = try command("/bin/sh", ["-c", "kill -HUP $$"], timeout: 2)
    try require(one.code == 1 && one.exitedNormally && signal.code == 1 && !signal.exitedNormally,
                "退出码 1 和被 HUP 终止不能混淆")
    try require(Date().timeIntervalSince(start) < 3, "超时后未终止进程")
    let f = try Fixture()
    let helper = f.root + "/tailscale"
    try FileManager.default.createSymbolicLink(atPath: helper,
        withDestinationPath: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path)
    var env = f.env; env["VIBETERM_TEST_CLOSE_PIPES"] = "1"
    let closedStart = Date()
    let closed = try command(helper, [], environment: env, timeout: 0.2)
    try require(closed.code == commandTimeoutExitCode && Date().timeIntervalSince(closedStart) < 3,
                "子进程提前关闭输出管道后超时失效")
}

test("命令正常退出立即返回，不额外等待 run loop") {
    // Every hello/list/attach-id runs several of these; Process.waitUntilExit used to add ~60–90 ms each.
    for timeout: TimeInterval? in [nil, 5] {
        let start = Date()
        for _ in 0..<5 {
            let ok = try command("/bin/sh", ["-c", "printf out; printf err >&2; exit 3"], timeout: timeout)
            try require(ok.code == 3 && ok.out == "out" && ok.err == "err", "退出码或输出错误：\(ok)")
        }
        let elapsed = Date().timeIntervalSince(start)
        try require(elapsed < 0.25, "5 次短命令耗时 \(elapsed) s（timeout=\(String(describing: timeout))）")
    }
    let detached = try command("/bin/sh", ["-c", "exec 1>&- 2>&-; sleep 0.05; exit 7"], timeout: 5)
    try require(detached.code == 7, "提前关闭管道后未等到真实退出码：\(detached.code)")
}

test("子进程已退出、孙进程占着 stdout/stderr 时立即返回真实退出码") {
    // A login shell whose startup files leave a background job running (hello's agent probe):
    // the job inherits the pipes, so EOF never comes while it lives. The exit decides.
    let dir = NSTemporaryDirectory() + "vt-grandchild-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    for (index, timeout) in [TimeInterval?.some(3), nil].enumerated() {
        for redirect in ["", ">/dev/null", "2>/dev/null"] {
            let pidFile = dir + "/pid-\(index)-\(redirect.count)"
            let script = "printf before; printf warn >&2; sleep 30 \(redirect) & echo $! > \"$1\"; printf after; exit 5"
            let start = Date()
            let result = try command("/bin/sh", ["-c", script, "sh", pidFile], timeout: timeout)
            let elapsed = Date().timeIntervalSince(start)
            if let pid = Int32((try? String(contentsOfFile: pidFile, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""), pid > 1 { _ = kill(pid, SIGKILL) }
            try require(result.code == 5, "孙进程占着管道时返回 \(result.code)（timeout=\(String(describing: timeout))，\(redirect)）")
            try require(result.out == "beforeafter" && result.err == "warn", "退出前写出的内容丢了：\(result)")
            try require(elapsed < 0.6, "子进程退出后又等了 \(elapsed) s（timeout=\(String(describing: timeout))，\(redirect)）")
        }
    }
}

test("hello：登录 shell 的启动文件留下后台任务时不多等、不误报 agent 缺失") {
    let f = try Fixture()
    let bin = f.home + "/agent-bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: bin + "/claude", withDestinationPath: "/usr/bin/true")
    let shell = getpwuid(getuid())?.pointee.pw_shell.flatMap { String(cString: $0) } ?? "/bin/zsh"
    let profile = shell.hasSuffix("/bash") ? ".bash_profile" : ".zprofile"
    let pidFile = f.root + "/background.pid"
    try "export PATH=\"\(bin):$PATH\"\nsleep 30 &\necho $! >> '\(pidFile)'\n"
        .write(toFile: f.home + "/" + profile, atomically: true, encoding: .utf8)
    defer { // every shell that read the profile (login, and the interactive fallback for codex)
        for line in ((try? String(contentsOfFile: pidFile, encoding: .utf8)) ?? "").split(separator: "\n") {
            if let pid = Int32(line.trimmingCharacters(in: .whitespaces)), pid > 1 { _ = kill(pid, SIGKILL) }
        }
    }
    var env = f.env; env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    let start = Date()
    let response = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"hello"}"#).out)
    let elapsed = Date().timeIntervalSince(start)
    let agents = try f.result(response)["agents"] as? [String: [String: Any]] ?? [:]
    try require(agents["claude"]?["found"] as? Bool == true && agents["claude"]?["via"] as? String == "login",
                "后台任务让登录 shell 探测超时：\(agents)")
    try require(elapsed < 4, "hello 耗时 \(elapsed) s")
}

test("netstat 按端口识别通配与具体监听") {
    let sample = """
    Proto Recv-Q Send-Q Local Address Foreign Address (state)
    tcp4 0 0 *.22 *.* LISTEN
    tcp6 0 0 ::1.22 *.* LISTEN
    tcp4 0 0 127.0.0.1.2222 *.* LISTEN
    tcp4 0 0 *.22 *.* ESTABLISHED
    """
    try require(sshListeners(sample, port: 22) == ["*.22", "::1.22"], "22 端口监听解析错误")
    try require(sshListeners(sample, port: 2222) == ["127.0.0.1.2222"], "可选端口监听解析错误")
}

test("Phase 1c 安装迁移旧 LaunchAgent，保留配置 v2") {
    let f = try Fixture()
    let plist = f.home + "/Library/LaunchAgents/dev.vibeterm.tmux-server.plist"
    let install = repoRoot() + "/scripts/install.sh"
    let uninstall = repoRoot() + "/scripts/uninstall.sh"
    try FileManager.default.createDirectory(atPath: (plist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    let foreign = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>other.agent</string></dict></plist>"
    try foreign.write(toFile: plist, atomically: true, encoding: .utf8)
    let rejected = try run("/bin/sh", [install, "--prefix-home", f.home], env: f.env)
    try require(rejected.code != 0 && (try String(contentsOfFile: plist, encoding: .utf8)) == foreign,
                "安装覆盖了其他 LaunchAgent")
    try FileManager.default.removeItem(atPath: plist)
    let old = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>dev.vibeterm.tmux-server</string></dict></plist>"
    try old.write(toFile: plist, atomically: true, encoding: .utf8)
    let first = try run("/bin/sh", [install, "--prefix-home", f.home], env: f.env)
    try require(first.code == 0 && !FileManager.default.fileExists(atPath: plist), "旧 LaunchAgent 未迁移：\(first.err)")
    let config = try String(contentsOfFile: f.config, encoding: .utf8)
    try require(config.contains("# VibeTerm managed tmux config v3") && config.contains("set -g exit-empty off")
                && config.contains("bind -T copy-mode WheelUpPane send-keys -X scroll-up")
                && nativeScrollConfigLines.allSatisfy({ config.contains($0 + "\n") }), "tmux 配置不是 v3")
    let second = try run("/bin/sh", [install, "--prefix-home", f.home], env: f.env)
    try require(second.code == 0 && !FileManager.default.fileExists(atPath: plist), "重复安装生成了 plist：\(second.err)")
    try old.write(toFile: plist, atomically: true, encoding: .utf8)
    let removed = try run("/bin/sh", [uninstall, "--prefix-home", f.home], env: f.env)
    try require(removed.code == 0 && !FileManager.default.fileExists(atPath: plist), "卸载未移除旧 plist：\(removed.err)")
}

test("create 不带 cwd 时使用 home；cwd 类型错误被拒", requiresTmux: true) {
    let f = try Fixture()
    let created = try f.result(f.rpc("create", ["agent": "claude", "allow_background_server": true]))
    try require(created["cwd"] as? String == URL(fileURLWithPath: f.home).standardizedFileURL.path, "默认 cwd 不是 home：\(created["cwd"] ?? "?")")
    let blank = try f.result(f.rpc("create", ["agent": "codex", "cwd": "  ", "allow_background_server": true]))
    try require(blank["cwd"] as? String == created["cwd"] as? String, "空白 cwd 未回退到 home")
    try require(f.error(try f.rpc("create", ["agent": "claude", "cwd": 5, "allow_background_server": true])) == "bad_request", "非字符串 cwd 未拒绝")
}

test("Phase 1c RPC 默认拒绝后台启动且不消耗编号") {
    let f = try Fixture()
    f.env["SSH_CONNECTION"] = "test ssh connection"
    let response = try f.rpc("create", ["agent": "claude", "cwd": f.home])
    try require(f.error(response) == "server_not_running", "未返回 server_not_running")
    let error = response["error"] as? [String: Any] ?? [:]
    try require(error["layer"] as? String == "host" && (error["message"] as? String ?? "").contains("vibeterm start"), "错误层或指引错误")
    let listed = try f.result(f.rpc("list"))
    try require((listed["sessions"] as? [[String: Any]])?.isEmpty == true, "拒绝后创建了会话")
    try require((listed["server"] as? [String: Any])?["running"] as? Bool == false, "拒绝后启动了 server")
    if let data = try? Data(contentsOf: URL(fileURLWithPath: f.root + "/state/sessions.json")),
       let store = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        try require(store["next_number"] as? Int == 1, "拒绝后消耗了会话编号")
    }
    for value: Any in [1, "true", NSNull(), []] {
        try require(f.error(try f.rpc("create", ["agent": "claude", "cwd": f.home, "allow_background_server": value])) == "bad_request", "非布尔 allow_background_server 未拒绝")
    }
}

test("ssh-gate 拒绝非法命令") {
    let f = try Fixture(); var env = f.env
    for input in ["vibe-host rpc; rm -rf ~", "vibe-host attach-id ../x", "vibe-host bash", ""] {
        env["SSH_ORIGINAL_COMMAND"] = input
        try require(try run(f.host, ["ssh-gate"], env: env).code == 126, "非法命令被接受")
    }
}

test("put：经 ssh-gate 收文件，校验、截断、超限、文件名清洗、不留残件") {
    let f = try Fixture(); var env = f.env
    env["SSH_ORIGINAL_COMMAND"] = "vibe-host put"
    func sha(_ d: Data) throws -> String {
        let r = try runData("/usr/bin/shasum", ["-a", "256"], env: f.env, input: d)
        return String(r.out.prefix(64))
    }
    func send(_ name: String, _ body: Data, size: Int? = nil, digest: String? = nil) throws -> [String: Any] {
        let header = try encoded(["v": 1, "name": name, "size": size ?? body.count, "sha256": digest ?? sha(body)])
        return try json(runData(f.host, ["ssh-gate"], env: env, input: Data((header + "\n").utf8) + body).out)
    }
    var bytes = Data(count: 3 * 1024 * 1024 + 7)
    for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31) }
    let ok = try f.result(send("../../Screen Shot 1;rm.png", bytes))
    let path = ok["path"] as? String ?? ""
    try require(path.hasPrefix(f.root + "/state/inbox/") && !path.contains(".."), "路径不在收件目录：\(path)")
    try require((path as NSString).lastPathComponent.hasSuffix("-Screen-Shot-1-rm.png"), "文件名未清洗：\(path)")
    try require(FileManager.default.contents(atPath: path) == bytes, "内容不一致")
    let mode = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
    try require(mode == 0o600, "权限应为 0600：\(String(mode ?? 0, radix: 8))")
    let second = try f.result(send("../../Screen Shot 1;rm.png", Data("x".utf8)))
    try require(second["path"] as? String != path, "同名文件被覆盖")
    try require(f.error(try send("a.txt", Data("hello".utf8), digest: String(repeating: "0", count: 64))) == "checksum_mismatch", "校验失败未拒绝")
    try require(f.error(try send("b.txt", Data("hel".utf8), size: 5)) == "incomplete", "截断未拒绝")
    try require(f.error(try send("c.bin", Data(), size: 300 * 1024 * 1024)) == "too_large", "超限未拒绝")
    try require(f.error(try json(runData(f.host, ["ssh-gate"], env: env, input: Data("not json\n".utf8)).out)) == "bad_request", "坏文件头未拒绝")
    let leftovers = FileManager.default.enumerator(atPath: f.root + "/state/inbox")?.compactMap { $0 as? String }.filter { $0.hasSuffix(".part") || $0.hasSuffix(".txt") || $0.hasSuffix(".bin") } ?? []
    try require(leftovers.isEmpty, "失败的传输留下了文件：\(leftovers)")
    for input in ["vibe-host put x", "vibe-host put; ls", "vibe-host putx"] {
        env["SSH_ORIGINAL_COMMAND"] = input
        try require(try run(f.host, ["ssh-gate"], env: env).code == 126, "非法 put 命令被接受：\(input)")
    }
}

test("create：Claude 新会话的权限模式（只接受 auto / manual，只对 Claude 生效）", requiresTmux: true) {
    let f = try Fixture()
    let argsFile = f.home + "/claude-args"
    let script = f.home + "/fake-claude"
    try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(argsFile)'\nexec cat\n".write(toFile: script, atomically: true, encoding: .utf8)
    _ = chmod(script, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_claude"] = script
    for mode in ["auto", "manual"] {
        try? FileManager.default.removeItem(atPath: argsFile)
        let made = try f.result(f.rpc("create", ["agent": "claude", "cwd": f.home, "allow_background_server": true, "permission_mode": mode]))
        var args = ""
        for _ in 0..<50 where args.isEmpty { usleep(100_000); args = (try? String(contentsOfFile: argsFile, encoding: .utf8)) ?? "" }
        try require(args == "--permission-mode\n\(mode)\n", "Claude 启动参数：\(args.debugDescription)")
        _ = try f.rpc("close", ["id": made["id"]!, "confirm_number": made["number"]!])
    }
    for bad in ["bypassPermissions", "auto --dangerously-skip-permissions", "plan"] as [Any] + [1] {
        try require(f.error(try f.rpc("create", ["agent": "claude", "cwd": f.home, "permission_mode": bad])) == "bad_request", "permission_mode \(bad) 被接受")
    }
    // Other agents ignore it (an older App never sends it; a newer one only for Claude).
    f.env["VIBETERM_AGENT_OVERRIDE_shell"] = "/bin/cat"
    let shell = try f.result(f.rpc("create", ["agent": "shell", "cwd": f.home, "allow_background_server": true, "permission_mode": "auto"]))
    try require(shell["state"] as? String == "running", "shell 会话：\(shell)")
}

test("dictate：录音经 SSH 网关交给本机听写服务（桩服务），润色、失败与参数校验") {
    let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/dictate.py"], timeout: 180)
    try require(result.code == 0, "听写检查失败：\(result.out)\(result.err)")
}

test("create：shell 会话与登录会话；login 参数校验", requiresTmux: true) {
    let f = try Fixture()
    f.env["VIBETERM_AGENT_OVERRIDE_shell"] = "/bin/cat"
    let shell = try f.result(f.rpc("create", ["agent": "shell", "cwd": f.home, "allow_background_server": true]))
    try require(shell["agent"] as? String == "shell" && shell["state"] as? String == "running", "shell 会话未运行：\(shell)")
    try require(f.error(try f.rpc("create", ["agent": "shell", "cwd": f.home, "login": true])) == "bad_request", "shell 不应有登录流程")
    try require(f.error(try f.rpc("create", ["agent": "claude", "cwd": f.home, "login": 1])) == "bad_request", "login 非布尔值被接受")
    let login = try f.result(f.rpc("create", ["agent": "claude", "cwd": f.home, "login": true, "allow_background_server": true]))
    try require(login["agent"] as? String == "claude" && login["title"] as? String == "登录 Claude Code", "登录会话标题错误：\(login)")
    try require(agentLaunchCommand(agent: "codex", login: false) == "exec codex --no-alt-screen \"$@\"", "Codex 应以行内模式启动")
    try require(agentLaunchCommand(agent: "claude", login: false) == "exec claude \"$@\"", "Claude 启动命令被改动")
    try require(agentLaunchCommand(agent: "codex", login: true) == "exec codex login --device-auth \"$@\"", "Codex 登录命令被改动")
    // Remote Codex terminal login (`codex login --device-auth` clears auth before asking for a
    // code) is refused; the App signs Codex in through the remote-auth module instead.
    try require(f.error(try f.rpc("create", ["agent": "codex", "cwd": f.home, "login": true, "title": "自定义"])) == "auth_update_required",
                "远程 Codex 终端登录应被拒绝")
    let shellTitled = try f.result(f.rpc("create", ["agent": "shell", "cwd": f.home, "title": "自定义", "allow_background_server": true]))
    try require(shellTitled["title"] as? String == "自定义", "显式标题应保留")
    try require(f.error(try f.rpc("create", ["agent": "bash", "cwd": f.home])) == "invalid_agent", "未知工具被接受")
    let listed = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(listed.count == 3 && listed.contains { $0["agent"] as? String == "shell" }, "列表缺少 shell 会话")
    let cli = try run(f.host, ["login", "bash"], env: f.env)
    try require(cli.code == 2 && cli.err.contains("vibeterm login claude|codex"), "本地 login 用法提示错误")
    let local = try run(f.host, ["shell", "--detach", "--title", "本地终端"], env: f.env)
    try require(local.code == 0 && local.out.contains("已创建") && local.out.contains("shell"), "本地 vibeterm shell --detach 失败：\(local.err)")
    let after = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(after.contains { $0["agent"] as? String == "shell" && $0["title"] as? String == "本地终端" && $0["state"] as? String == "running" }, "本地 shell 会话未运行")
}

test("0.16.10：终端会话报告前台有没有命令在跑（command_running），Claude/Codex 会话不带", requiresTmux: true) {
    let f = try Fixture()
    // Both shells job-control the same way; zsh is what a Mac's terminal sessions run.
    for shellPath in ["/bin/sh", "/bin/zsh"] {
        f.env["VIBETERM_AGENT_OVERRIDE_shell"] = shellPath
        let shell = try f.result(f.rpc("create", ["agent": "shell", "cwd": f.home, "allow_background_server": true]))
        let id = shell["id"] as! String, name = "vt-" + id.replacingOccurrences(of: "-", with: "")
        func running() throws -> Bool? {
            let rows = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
            return rows.first { $0["id"] as? String == id }?["command_running"] as? Bool
        }
        func wait(_ want: Bool) throws -> Bool {
            for _ in 0..<50 { if try running() == want { return true }; usleep(100_000) }
            return false
        }
        try require(try wait(false), "空闲的终端应报 command_running=false：\(String(describing: try running()))")
        _ = try f.tm(["send-keys", "-t", "=" + name + ":0.0", "sleep 30", "Enter"])
        try require(try wait(true), "前台在跑 sleep 时应报 command_running=true")
        _ = try f.tm(["send-keys", "-t", "=" + name + ":0.0", "C-c"])
        try require(try wait(false), "命令结束后应回到 command_running=false（\(shellPath)）")
    }
    let agent = try f.create()
    let rows = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(rows.first { $0["id"] as? String == agent["id"] as? String }?["command_running"] == nil, "agent 会话不应带 command_running")
}

test("0.17.0：预览开发服务器：ports 只列本会话监听的回环端口，port-proxy 只放行这些端口", requiresTmux: true) {
    let f = try Fixture()
    f.env["VIBETERM_AGENT_OVERRIDE_shell"] = "/bin/sh"
    let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"].first { (path: String) in access(path, X_OK) == 0 }!
    let shell = try f.result(f.rpc("create", ["agent": "shell", "cwd": f.root, "allow_background_server": true]))
    let id = shell["id"] as! String, name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    try "preview-marker-917".write(toFile: f.root + "/index.html", atomically: true, encoding: .utf8)
    let port = 20000 + Int(getpid() % 20000)
    _ = try f.tm(["send-keys", "-t", "=" + name + ":0.0", "\(python) -m http.server \(port) --bind 127.0.0.1", "Enter"])
    var listed: [[String: Any]] = []
    for _ in 0..<80 {
        listed = try f.result(f.rpc("ports", ["id": id]))["ports"] as? [[String: Any]] ?? []
        if listed.contains(where: { $0["port"] as? Int == port }) { break }
        usleep(100_000)
    }
    try require(listed.contains { $0["port"] as? Int == port && ($0["process"] as? String ?? "").lowercased().contains("python") },
                "ports 应列出会话里的服务器：\(listed)")
    // Build 85: a page server answers `HEAD /` like a page.
    try require(listed.first { $0["port"] as? Int == port }?["web"] as? Bool == true, "网页服务器应标为 web：\(listed)")
    try require(PortProbe.pageStatus("HTTP/1.1 200 OK") && PortProbe.pageStatus("HTTP/1.0 302 Found") && PortProbe.pageStatus("HTTP/1.1 401 Unauthorized")
                && !PortProbe.pageStatus("HTTP/1.1 404 Not Found") && !PortProbe.pageStatus("HTTP/1.1 426 Upgrade Required")
                && !PortProbe.pageStatus("SSH-2.0-OpenSSH") && !PortProbe.pageStatus(""), "页面状态判断")
    var env = f.env
    env["SSH_ORIGINAL_COMMAND"] = "vibe-host port-proxy \(id) \(port)"
    let got = try run(f.host, ["ssh-gate"], env: env, input: "GET /index.html HTTP/1.0\r\nHost: localhost\r\n\r\n")
    try require(got.code == 0 && got.out.contains("200") && got.out.contains("preview-marker-917"), "port-proxy 应取回网页：\(got.code) \(got.out.prefix(200))")
    // A server this session did not start: refused, even on loopback.
    let outside = Process(); outside.executableURL = URL(fileURLWithPath: python)
    let other = port + 1
    outside.arguments = ["-m", "http.server", String(other), "--bind", "127.0.0.1"]; outside.currentDirectoryURL = URL(fileURLWithPath: f.root)
    outside.standardOutput = FileHandle.nullDevice; outside.standardError = FileHandle.nullDevice
    try outside.run(); defer { outside.terminate() }
    usleep(800_000)
    env["SSH_ORIGINAL_COMMAND"] = "vibe-host port-proxy \(id) \(other)"
    try require(try run(f.host, ["ssh-gate"], env: env, input: "GET / HTTP/1.0\r\n\r\n").code == 4, "不属于会话的端口应被拒绝（4）")
    let again = try f.result(f.rpc("ports", ["id": id]))["ports"] as? [[String: Any]] ?? []
    try require(!again.contains { $0["port"] as? Int == other }, "ports 不应列出别的进程的端口")
    for bad in ["vibe-host port-proxy \(id) 0", "vibe-host port-proxy \(id) 080", "vibe-host port-proxy x \(port)", "vibe-host port-proxy \(id) \(port) x"] {
        env["SSH_ORIGINAL_COMMAND"] = bad
        try require(try run(f.host, ["ssh-gate"], env: env).code == 126, "非法 port-proxy 被接受：\(bad)")
    }
    _ = try f.tm(["send-keys", "-t", "=" + name + ":0.0", "C-c"])
    try require(f.error(try f.rpc("ports", ["id": UUID().uuidString.lowercased()])) == "session_not_found", "未知会话")
}

test("构建 85：预览不把 Claude Code / Codex 自己监听的端口当成网页；子进程里不是 HTTP 的端口也不算", requiresTmux: true) {
    let f = try Fixture()
    let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"].first { (path: String) in access(path, X_OK) == 0 }!
    let own = 43000 + Int(getpid() % 10000), child = own + 1
    // The "agent" itself listens (as Claude Code's IDE socket and Codex's app-server do), and a child
    // of it listens without HTTP.
    let script = f.root + "/agent.py"
    try """
    import socket, subprocess, sys, time
    subprocess.Popen([sys.executable, "-c", "import socket,time; s=socket.socket(); s.bind(('127.0.0.1', \(child))); s.listen(); time.sleep(600)"])
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", \(own))); s.listen()
    time.sleep(600)
    """.write(toFile: script, atomically: true, encoding: .utf8)
    // The pane's own process must be the listener, as with the real agents: exec, no wrapper left.
    let launcher = f.root + "/agent.sh"
    try "#!/bin/sh\nexec \(python) \(script)\n".write(toFile: launcher, atomically: true, encoding: .utf8)
    chmod(launcher, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_claude"] = launcher
    let created = try f.create("claude"), id = created["id"] as! String
    var listed: [[String: Any]] = []
    for _ in 0..<80 {
        listed = try f.result(f.rpc("ports", ["id": id]))["ports"] as? [[String: Any]] ?? []
        if listed.count >= 2 { break }
        usleep(100_000)
    }
    try require(listed.first { $0["port"] as? Int == own }?["web"] as? Bool == false, "代理自身的端口不是网页：\(listed)")
    try require(listed.first { $0["port"] as? Int == child }?["web"] as? Bool == false, "不回答 HTTP 的端口不是网页：\(listed)")
}

test("usage_manager 重置后继续：损坏时保留，修复后只发送一次；关保护不依赖额度文件", requiresTmux: true) {
    func schedule(brokenSettings: Bool, strict: Bool) throws -> (Fixture, String, GuardStore) {
        let f = try Fixture()
        f.env["VIBETERM_HELPER_BIN"] = f.host
        let id = try f.create("codex")["id"] as! String
        let target = "=vt-" + id.replacingOccurrences(of: "-", with: "") + ":0.0"
        _ = try f.tm(["send-keys", "-t", target, "-l", "■ You've hit your usage limit"])
        _ = try f.tm(["send-keys", "-t", target, "Enter"])
        _ = try f.tm(["send-keys", "-t", target, "-l", "› "])
        let store = GuardStore(root: f.root + "/state/usage")
        try store.updateSettings { $0.monitor = true; $0.strict = strict }
        try Data("{".utf8).write(to: URL(fileURLWithPath: store.root + (brokenSettings ? "/settings.json" : "/state.json")))
        _ = try f.result(f.rpc("continue_at", ["id": id, "at": Int(Date().timeIntervalSince1970) - 60]))
        return (f, id, store)
    }
    func text(_ f: Fixture, _ id: String) throws -> String {
        try f.result(f.rpc("history", ["id": id, "lines": 40]))["text"] as? String ?? ""
    }
    func waitForSend(_ f: Fixture, _ id: String) throws {
        let outcome = f.root + "/state/continue/" + id + ".last"
        for _ in 0..<400 {
            if FileManager.default.fileExists(atPath: outcome) { break }
            usleep(100_000)
        }
        let result = try json(String(contentsOfFile: outcome, encoding: .utf8))
        try require(result["result"] as? String == "sent", "继续未发出")
        // This pane runs /bin/cat, with terminal echo and cat's one copy.
        let copies = try text(f, id).components(separatedBy: "continue").count - 1
        try require((1...2).contains(copies), "应只收到一条 continue，实际 \(copies) 个副本")
    }
    let blocked = try [schedule(brokenSettings: true, strict: true), schedule(brokenSettings: false, strict: true)]
    let (off, id, _) = try schedule(brokenSettings: false, strict: false)
    try waitForSend(off, id)
    sleep(2)
    for (f, id, store) in blocked {
        try require(try !text(f, id).contains("continue"), "读不到严格保护设置或状态时误发")
        try require(FileManager.default.fileExists(atPath: f.root + "/state/continue/" + id + ".json"), "请求不应丢失")
        var settings = GuardSettings(); settings.monitor = true; settings.strict = true
        let now = Date().timeIntervalSince1970
        var state = GuardState()
        state.snapshot = GuardSnapshot(at: now, account: "test", windows: [GuardWindow(minutes: 300, used: 0, resetsAt: now + 300)], resetCount: 0)
        try JSONEncoder().encode(state).write(to: URL(fileURLWithPath: store.root + "/state.json"), options: .atomic)
        try JSONEncoder().encode(settings).write(to: URL(fileURLWithPath: store.root + "/settings.json"), options: .atomic)
    }
    for (f, id, _) in blocked { try waitForSend(f, id) }
}

test("重置后继续：两个手机看到相同时间，旧操作不覆盖也不撤掉新计划", requiresTmux: true) {
    let f = try Fixture()
    f.env["VIBETERM_HELPER_BIN"] = f.host
    let id = try f.create("claude")["id"] as! String, at = Int(Date().timeIntervalSince1970) + 600
    let file = f.root + "/state/continue/" + id + ".json"
    func row() throws -> [String: Any] {
        (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []).first { $0["id"] as? String == id } ?? [:]
    }
    let features = try f.result(f.rpc("hello"))["features"] as? [String]
    try require(features?.contains("continue_guard") == true, "没有声明条件保护")
    try require(try f.error(f.rpc("continue_at", ["id": id, "at": at - 601, "if_empty": true])) == "continue_elapsed", "已过期仍安排")
    try require(try f.error(f.rpc("continue_at", ["id": id, "at": at - 7800, "if_empty": true])) == "continue_elapsed", "旧窗口过期未说明")
    let start: [String: Any] = ["id": id, "at": at, "if_empty": true]
    final class Replies: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [[String: Any]] = []
        func add(_ row: [String: Any]) { lock.withLock { rows.append(row) } }
        func copy() -> [[String: Any]] { lock.withLock { rows } }
    }
    let pair = Replies(), host = f.host, env = f.env
    let wire = try encoded(["v": 1, "op": "continue_at", "params": start])
    DispatchQueue.concurrentPerform(iterations: 2) { _ in
        if let answer = try? json(run(host, ["rpc"], env: env, input: wire).out) { pair.add(answer) }
    }
    let answers = pair.copy()
    let succeeded = answers.filter { $0["ok"] as? Bool == true }
    let stale = answers.filter { ($0["error"] as? [String: Any])?["code"] as? String == "continue_changed" }
    try require(succeeded.count == 1 && stale.count == 1, "并发只应接受一次")
    let first = try f.result(succeeded[0])
    guard let old = first["continue_ref"] as? String, UUID(uuidString: old) != nil else { throw Failure("缺少继续任务编号") }
    let stored = try json(String(contentsOfFile: file, encoding: .utf8))
    let firstRow = try row(), privateID = stored["token"] as! String
    try require(firstRow["continue_ref"] as? String == old && !String(describing: first).contains(privateID)
                && !String(describing: firstRow).contains(privateID), "回执与列表不一致或混用内部编号")
    try require(try f.error(f.rpc("continue_at", start)) == "continue_changed", "双击覆盖")
    try require(try f.error(f.rpc("continue_at", ["id": id, "cancel": true, "if_at": at])) == "continue_changed", "旧列表只匹配时间")
    let cancel: [String: Any] = ["id": id, "cancel": true, "continue_ref": old, "if_at": at]
    try require(try f.result(f.rpc("continue_at", cancel))["cancelled"] as? Bool == true, "匹配未取消")
    try require(try f.error(f.rpc("continue_at", cancel)) == "continue_changed", "已不存在仍报告刚刚取消成功")
    let second = try f.result(f.rpc("continue_at", start))
    let new = second["continue_ref"] as! String
    try require(old != new, "新任务沿用旧编号")
    try require(try f.error(f.rpc("continue_at", cancel)) == "continue_changed" && row()["continue_ref"] as? String == new, "同一时间旧取消误伤新任务")
    try require(try f.error(f.rpc("continue_at", ["id": id, "cancel": true, "continue_ref": new, "if_at": at + 1])) == "continue_changed", "时间已变")
    for bad in [["cancel": true, "if_at": true] as [String: Any], ["cancel": true, "continue_ref": "x"],
                ["at": at, "if_empty": 1], ["at": at, "continue_ref": old], ["at": at, "if_at": at]] {
        try require(try f.error(f.rpc("continue_at", bad.merging(["id": id]) { a, _ in a })) == "bad_request", "未拒绝无效条件")
    }
    _ = try f.result(f.rpc("continue_at", ["id": id, "cancel": true]))
    let last = file.replacingOccurrences(of: ".json", with: ".last")
    try encoded(["at": at - 600, "result": "input", "reference": new]).write(toFile: last, atomically: true, encoding: .utf8)
    try require(try row()["continue_ref"] as? String == new && f.error(f.rpc("continue_at", start)) == "continue_changed", "上一任务已结束，旧操作却再次安排")
    _ = try f.result(f.rpc("continue_at", start.merging(["continue_ref": new]) { a, _ in a }))
    _ = try f.result(f.rpc("continue_at", ["id": id, "cancel": true]))
}

test("重置后继续：启动回执、失联、残留记录、启动延迟及用户的输入", requiresTmux: true) {
    let f = try Fixture()
    let now = Int(Date().timeIntervalSince1970)
    let id = try f.create("claude")["id"] as! String, file = f.root + "/state/continue/" + id + ".json"
    let target = "=vt-" + id.replacingOccurrences(of: "-", with: "") + ":0.0"
    func row() throws -> [String: Any] {
        (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []).first { $0["id"] as? String == id } ?? [:]
    }
    func read() throws -> [String: Any] { try json(String(contentsOfFile: file, encoding: .utf8)) }
    func write(_ data: [String: Any]) throws { try encoded(data).write(toFile: file, atomically: true, encoding: .utf8) }
    func start(_ at: Int) throws { _ = try f.result(f.rpc("continue_at", ["id": id, "at": at])) }
    func invoke(_ token: String) throws { _ = try run(f.host, ["continue-runner", id, token], env: f.env) }
    func screen() throws -> String { try f.result(f.rpc("history", ["id": id, "lines": 60]))["text"] as? String ?? "" }
    // tmux reports a queued job even if there is no helper to execute.
    f.env["VIBETERM_HELPER_BIN"] = "/usr/bin/false"
    try require(try f.error(f.rpc("continue_at", ["id": id, "at": now + 600])) == "internal", "未启动却称已安排")
    try require(try row()["continue_at"] == nil, "排队失败仍有计划")
    f.env["VIBETERM_HELPER_BIN"] = f.host
    try start(now + 300)
    var saved = try read()
    let retired = saved["token"] as! String
    try require(saved["runner"] != nil && saved["birth"] != nil, "没有进程回执")
    saved["birth"] = "other"; try write(saved)
    try require(try row()["continue_at"] == nil, "PID 相同但身份不同仍声称已安排")
    try start(now + 600)
    try invoke(retired)
    try require(try row()["continue_at"] as? Int == now + 600, "旧任务清掉新任务")
    let live = try read()["token"] as! String
    try invoke(live)
    try require(try row()["continue_at"] as? Int == now + 600, "同一任务被重复接管")
    _ = try f.result(f.rpc("continue_at", ["id": id, "cancel": true]))
    try invoke(live)
    try require(try row()["continue_at"] == nil && row()["continue_result"] == nil, "复活取消的任务")
    _ = try f.result(f.rpc("continue_at", ["id": id, "cancel": true]))
    let testToken = UUID().uuidString.lowercased()
    try write(["at": now + 500, "token": testToken, "text": "continue"])
    try require(try row()["continue_result"] as? String == "legacy" && !FileManager.default.fileExists(atPath: file), "旧进程仍能读到已失效的 token")
    try require(ContinueProbe.composer("❯ \u{1B}[2mtry next\u{1B}[0m", agent: "claude") == "", "Claude 灰色建议")
    try require(ContinueProbe.composer("› text \u{1B}[2msuggestion\u{1B}[0m", agent: "codex") == "text", "Codex 只忽略灰色建议")
    try require(ContinueProbe.composer("❯ \u{1B}[38;2;2;3;4mdraft", agent: "claude") == "draft", "不能把 RGB 色值当成灰色建议")
    try require(ContinueProbe.composer("› \u{1B}[38;5;2mdraft", agent: "codex") == "draft", "不能把索引色当成灰色建议")
    for stamp in [Int.max, Int.min, now - 9000, now + 10 * 86400] {
        try write(["at": stamp, "token": testToken, "text": "continue", "format": 2])
        try invoke(testToken)
        try require(try row()["continue_at"] == nil, "无效或过时的任务仍挂着")
    }
    _ = try f.tm(["send-keys", "-t", target, "-l", "⎿  Claude usage limit reached. Your limit will reset at 5pm"])
    _ = try f.tm(["send-keys", "-t", target, "Enter"])
    _ = try f.tm(["send-keys", "-t", target, "-l", "❯ local draft"])
    let shown = UUID().uuidString.lowercased()
    try write(["at": now - 60, "token": testToken, "text": "continue", "attempting": true, "format": 2, "reference": shown])
    let pending = try Data(contentsOf: URL(fileURLWithPath: file))
    try require(try row()["continue_ref"] as? String == shown, "结果缺少编号")
    try require(try f.error(f.rpc("continue_at", ["id": id, "at": now + 600, "if_empty": true, "continue_ref": shown])) == "continue_unconfirmed", "覆盖未确认的任务")
    try require(try f.error(f.rpc("continue_at", ["id": id, "cancel": true, "if_at": now - 60, "continue_ref": shown])) == "continue_changed", "取消已开始输入的任务")
    try require(try Data(contentsOf: URL(fileURLWithPath: file)) == pending, "未确认的记录被改写")
    try invoke(testToken)
    try require(try row()["continue_result"] as? String == "unconfirmed" && !screen().contains("continue"), "崩溃后重放了输入")
    try write(["at": now - 4200, "token": testToken, "text": "continue", "attempting": true, "format": 2, "reference": shown])
    try require(try f.error(f.rpc("continue_at", ["id": id, "at": now + 600, "if_empty": true,
                                                  "continue_ref": UUID().uuidString.lowercased()])) == "continue_changed", "已过期仍不能覆盖未见的结果")
    _ = try f.result(f.rpc("continue_at", ["id": id, "at": now + 600, "if_empty": true, "continue_ref": shown]))
    _ = try f.result(f.rpc("continue_at", ["id": id, "cancel": true]))
    try start(now - 60)
    for _ in 0..<50 { if try row()["continue_result"] != nil { break }; usleep(100_000) }
    try require(try row()["continue_result"] as? String == "input" && !screen().contains("continue"), "误提交用户输入")
    try require(!ContinueProbe.limitShown("network error, try again at 2pm"), "把普通网络故障当成额度耗尽")
    try require(!ContinueProbe.limitShown("A weekly usage limit reached message is handled") &&
                !ContinueProbe.limitShown("❯ You've hit your limit"), "不能从普通对话和引用的输入判断额度耗尽")
    try require(ContinueProbe.limitShown("■ You’ve hit your usage limit."), "Codex 弯引号")
}

test("重置后继续：Claude 周额度、收尾行和 Codex 窄屏续行，完整回车仅一次", requiresTmux: true) {
    let claude = """
    ⎿  You've hit your weekly limit · resets 9am
       (Asia/Shanghai)
       /upgrade to increase your usage
       limit
    ✻ Sautéed for 1m 5s · done 9:23 AM
    ─────────────────────────────────────────────────
    ❯
    ─────────────────────────────────────────────────
      ? for shortcuts
    """
    let codex = """
    ■ You’ve hit your usage limit. To buy additional
      credits or try again at 3:05 PM.
    ─────────────────────────────────────────────────
    ›
      gpt · 0% left
    """
    for (agent, screen, prompt, reply) in [("claude", claude, "❯", "⏺"), ("codex", codex, "›", "•")] {
        try require(ContinueProbe.stillAtLimit(screen, agent: agent), "未认出 \(agent) 提示")
        for extra in ["\(prompt) second message", "\(reply) done"] {
            try require(!ContinueProbe.stillAtLimit(screen + "\n" + extra, agent: agent), "误判后续输入 \(agent)")
        }
        let f = try Fixture(), script = f.root + "/notice", replies = f.root + "/replies"
        let prefix = String(screen.prefix(while: { String($0) != prompt }))
        let sh = """
        #!/bin/sh
        cat <<'NOTICE'
        \(prefix.trimmingCharacters(in: .newlines))
        NOTICE
        printf '%s ' '\(prompt)'
        exec /bin/cat > "\(replies)"
        """
        try sh.write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755)
        f.env["VIBETERM_AGENT_OVERRIDE_" + agent] = script
        f.env["VIBETERM_HELPER_BIN"] = f.host
        let id = try f.create(agent)["id"] as! String, outcome = f.root + "/state/continue/" + id + ".last"
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: replies) { usleep(20_000) }
        if agent == "claude" {
            var env = f.env; env["VIBETERM_SESSION_ID"] = id
            _ = try run(f.host, ["notify", "--agent", agent, "--event", "UserPromptSubmit"], env: env, input: "{}")
            _ = try run(f.host, ["notify", "--agent", agent, "--event", "StopFailure"], env: env, input: #"{"error":"rate_limit"}"#)
            let state = try String(contentsOfFile: f.root + "/state/status/" + id + ".json", encoding: .utf8)
            try require(state.contains("rate_limit"), "失败停止事件没写入")
        }
        let receipt = try f.result(f.rpc("continue_at", ["id": id, "at": Int(Date().timeIntervalSince1970) - 60]))
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: outcome) { usleep(20_000) }
        let last = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: outcome))) as? [String: Any]
        try require(last?["result"] as? String == "sent", "\(agent) 周额度未继续 \(last?["result"] ?? "")")
        let sessions = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]]
        let listed = sessions?.first { $0["id"] as? String == id }
        let ref = receipt["continue_ref"] as? String
        try require(ref != nil && ref == last?["reference"] as? String && ref == listed?["continue_ref"] as? String
                    && listed?["continue_result"] as? String == "sent", "完成后任务编号不一致")
        for _ in 0..<50 where (try? Data(contentsOf: URL(fileURLWithPath: replies)).isEmpty) != false { usleep(20_000) }
        usleep(1_200_000)
        try require(try String(contentsOfFile: replies, encoding: .utf8) == "continue\n", "\(agent) 必须恰好回车一次")
    }
}

test("重置后继续：30 至 100 列的换行不会改变完整提示，后续回复会取消") {
    let examples = [
        ("claude", "⎿  You've hit your weekly limit · resets 9am (Asia/Shanghai)"),
        ("claude", "⎿  5-hour limit reached ∙ resets 3pm (Asia/Shanghai) /upgrade to increase your usage limit"),
        ("codex", "■ You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 3:05 PM."),
        ("codex", "■ You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 27, 2026 3:05 PM."),
        ("codex", "■ You’ve hit your usage limit. To get more access now, send a request to your admin or try again at 3:05 PM."),
        ("codex", "■ You’ve hit your usage limit. Try again later."),
        ("claude", "⎿  Opus weekly limit reached · resets Dec 30 at 9am (Asia/Shanghai)"),
        ("claude", "⎿  You've hit your limit · resets Dec 30, 9am /extra-usage to finish what you're working on")
    ] + ["1st", "2nd", "3rd", "27th", "30th"].map {
        ("codex", "■ You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec \($0), 2026 11:52 PM.")
    }
    for (agent, prompt) in [("claude", "❯"), ("codex", "›")] {
        let notice = "You've hit your usage limit. Try again at 9pm."
        try require(!ContinueProbe.stillAtLimit("For example\n" + notice + "\n" + prompt, agent: agent), "把回复中的引用当成额度提示")
        try require(!ContinueProbe.stillAtLimit(notice + "\n" + prompt + "\n  another draft line\n──────", agent: agent), "首行为空的多行输入")
    }
    for (agent, example) in examples {
        let mark = agent == "claude" ? "❯" : "›"
        for width in 30...100 {
            let source = Array(example)
            let wrapped = stride(from: 0, to: source.count, by: width).map { String(source[$0..<min(source.count, $0 + width)]) }.joined(separator: "\n")
            let footer = ["Sautéed", "Cogitated", "Baked"][width % 3]
            let end = agent == "claude" ? "\n✻ \(footer) for 3s · done 10:37 AM" : ""
            let prompt = end + "\n─────────\n" + mark
            try require(ContinueProbe.stillAtLimit(wrapped + prompt, agent: agent), "\(width) 列 \(example)")
            for extra in ["reply", "• answer", "⏺ answer", "\(mark) new"] {
                try require(!ContinueProbe.stillAtLimit(wrapped + "\n" + extra + prompt, agent: agent), "忽略了后续内容 \(extra)")
            }
        }
    }
}

test("重置后继续：Codex 0.180 限额的最后事件核对进程、主轮次、时间和在途输入", requiresTmux: true) {
    for scenario in ["limited", "working", "newer", "error", "other-turn", "changed", "partial", "not-open",
                     "wrong-start", "old-turn", "wrong-id", "after-echo", "waiting", "waiting-visible", "waiting-unverified"] {
        let f = try Fixture(), script = f.root + "/codex-error", replies = f.root + "/replies"
        let folder = f.home + "/.codex/sessions", path = folder + "/rollout-test.jsonl"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: path))
        let sh = """
        #!/bin/sh
        export CODEX_HOME="\(f.home)/.codex"
        if [ "\(scenario)" != not-open ]; then exec 7>>"\(path)"; fi
        echo '■ You’ve hit your usage limit. Upgrade to Pro'
        echo '  (https://chatgpt.com/explore/pro), visit'
        echo '  https://chatgpt.com/settings/usage to purchase'
        echo '  more credits or try again at Dec 30th, 2026'
        echo '  11:52 PM.'
        if [ "\(scenario)" = waiting-visible ]; then
          echo '› 1. Yes, proceed'
          echo 'Esc to cancel'
        else
          printf '› '
        fi
        exec /bin/cat > "\(replies)"
        """
        try sh.write(toFile: script, atomically: true, encoding: .utf8)
        _ = chmod(script, 0o755)
        f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
        f.env["VIBETERM_HELPER_BIN"] = f.host
        let id = try f.create("codex")["id"] as! String
        let dir = f.root + "/state/continue/", file = dir + id + ".json"
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: replies) { usleep(20_000) }
        var env = f.env; env["VIBETERM_SESSION_ID"] = id
        let start = Int(Date().timeIntervalSince1970)
        _ = try run(f.host, ["notify", "--agent", "codex", "--event", "UserPromptSubmit"], env: env, input: "{}")
        let turn = UUID().uuidString
        func append(_ row: String) throws {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: Data(row.utf8))
        }
        if scenario.hasPrefix("waiting") {
            _ = try run(f.host, ["notify", "--agent", "codex", "--event", "PermissionRequest"], env: env, input: "{}")
        }
        if scenario != "working" && scenario != "waiting-unverified" {
            let code = scenario == "error" ? "server_error" : "usage_limit_exceeded"
            let payload: [String: Any] = ["type": "task_complete", "started_at": scenario == "wrong-start" ? start - 10 : start, "completed_at": Int(Date().timeIntervalSince1970),
                                          "turn_id": turn, "root_turn_id": scenario == "other-turn" ? UUID().uuidString : turn,
                                          "error": ["codex_error_info": code]]
            try append(try encoded(["type": "event_msg", "timestamp": Date().ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                                    "payload": payload]) + "\n")
        }
        if scenario == "newer" { try append(#"{"type":"event_msg","payload":{"type":"task_started"}}"# + "\n") }
        if scenario == "partial" { try append("{") }
        if scenario == "old-turn" {
            usleep(40_000)
            _ = try run(f.host, ["notify", "--agent", "codex", "--event", "UserPromptSubmit"], env: env, input: "{}")
        }
        if scenario == "after-echo" {
            let wrapper = f.root + "/tmux-echo", hook = """
            #!/bin/sh
            case " $* " in
              *" send-keys "*" -l continue "*)
                "\(f.tmux)" "$@" || exit 1
                printf '%s\\n' '{"type":"event_msg","payload":{"type":"task_started"}}' >> "\(path)"
                exit 0 ;;
              *" send-keys "*" Enter "*) touch "\(f.root)/returned" ;;
            esac
            exec "\(f.tmux)" "$@"
            """
            try hook.write(toFile: wrapper, atomically: true, encoding: .utf8)
            chmod(wrapper, 0o700)
            f.env["VIBETERM_TMUX_BIN"] = wrapper
        }
        if scenario == "waiting-visible" {
            _ = try f.rpc("transcript", ["id": id])
            try require(FileManager.default.fileExists(atPath: f.root + "/state/transcripts/" + id + ".json"), "没有识别关联的 Codex 记录")
        }
        let row = (try f.result(f.rpc("list"))["sessions"] as! [[String: Any]]).first!
        let finished = ["limited", "error", "changed", "wrong-id", "after-echo", "waiting", "waiting-unverified"].contains(scenario)
        let active = scenario == "waiting-visible" ? "waiting" : "working"
        try require(finished ? row["activity"] == nil : row["activity"] as? String == active, "Codex 状态 \(scenario) \(row["activity"] ?? "-")")
        let token = UUID().uuidString.lowercased()
        let state = try json(String(contentsOfFile: f.root + "/state/status/" + id + ".json", encoding: .utf8))
        if ["limited", "waiting", "waiting-visible", "waiting-unverified"].contains(scenario) {
            _ = try f.result(f.rpc("continue_at", ["id": id, "at": start - 60]))
        } else {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            var req: [String: Any] = ["at": start - 60, "format": 2, "token": token, "text": "continue",
                                      "activitySeq": state["seq"]!, "activityAt": state["at"]!]
            req["failedTurn"] = scenario == "wrong-id" ? UUID().uuidString : turn
            if scenario == "changed" {
                try append(#"{"type":"event_msg","payload":{"type":"task_started"}}"# + "\n")
            }
            try encoded(req).write(toFile: file, atomically: true, encoding: .utf8)
            _ = try run(f.host, ["continue-runner", id, token], env: f.env)
        }
        let outcome = dir + id + ".last"
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: outcome) { usleep(20_000) }
        let last = try json(String(contentsOfFile: outcome, encoding: .utf8))
        let sent = scenario == "limited" || scenario == "waiting"
        if scenario == "after-echo" {
            let after = try String(contentsOfFile: path, encoding: .utf8)
            try require(after.contains("task_started"), "未模拟实际输入后的新一轮")
        }
        let expected = sent ? "sent" : scenario == "after-echo" ? "unconfirmed" : scenario == "waiting-visible" ? "dialog" : "working"
        try require(!FileManager.default.fileExists(atPath: f.root + "/returned"), "新轮次出现后仍按了回车")
        try require(last["result"] as? String == expected, "\(scenario) \(last["result"] ?? "-")")
        usleep(120_000)
        try require(try String(contentsOfFile: replies, encoding: .utf8) == (sent ? "continue\n" : ""), "错误提交 \(scenario)")
    }
}

test("重置后继续：后续对话、状态变化、按下回车前失去回显或出现对话框都停下", requiresTmux: true) {
    for scenario in ["working", "interrupted", "error", "new-turn", "new-screen", "no-echo", "dialog", "edit", "crash"] {
        let f = try Fixture()
        let id = try f.create("claude")["id"] as! String
        let dir = f.root + "/state/continue", file = dir + "/" + id + ".json"
        let now = Int(Date().timeIntervalSince1970), token = UUID().uuidString.lowercased()
        let target = "=vt-" + id.replacingOccurrences(of: "-", with: "") + ":0.0"
        func send(_ text: String) throws {
            _ = try f.tm(["send-keys", "-t", target, "-l", text])
            _ = try f.tm(["send-keys", "-t", target, "Enter"])
        }
        try send("⎿  Claude usage limit reached. Your limit will reset at 5pm")
        if scenario == "new-screen" { try send("❯ user continued"); try send("done") }
        _ = try f.tm(["send-keys", "-t", target, "-l", "❯ "])
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try encoded(["format": 2, "token": token, "at": now - 60, "text": "continue"]).write(toFile: file, atomically: true, encoding: .utf8)
        if ["working", "interrupted", "error"].contains(scenario) {
            var env = f.env; env["VIBETERM_SESSION_ID"] = id
            _ = try run(f.host, ["notify", "--agent", "claude", "--event", "UserPromptSubmit"], env: env, input: "{}")
            if scenario != "working" {
                let event = scenario == "error" ? "StopFailure" : "Interrupt"
                _ = try run(f.host, ["notify", "--agent", "claude", "--event", event], env: env, input: #"{"error":"server_error"}"#)
            }
            let state = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: f.root + "/state/status/" + id + ".json"))) as! [String: Any]
            try encoded(["format": 2, "token": token, "at": now - 60, "text": "continue", "activitySeq": state["seq"]!, "activityAt": state["at"]!])
                .write(toFile: file, atomically: true, encoding: .utf8)
        }
        if scenario == "new-turn" {
            let status = f.root + "/state/status"
            try FileManager.default.createDirectory(atPath: status, withIntermediateDirectories: true)
            try encoded(["v": 1, "sessionId": id, "agent": "claude", "seq": 3, "at": Date().addingTimeInterval(1).ISO8601Format(),
                         "activity": "done", "reason": "stop", "source": "claude:Stop"])
                .write(toFile: status + "/" + id + ".json", atomically: true, encoding: .utf8)
        }
        let wrapper = f.root + "/tmux-test", script = """
        #!/bin/sh
        case " $* " in
          *" capture-pane -p -J "*)
            if [ "\(scenario)" = dialog ] && [ -f "\(f.root)/typed" ]; then
              "\(f.tmux)" "$@"
              echo "Esc to cancel"
              touch "\(f.root)/dialog"
              exit 0
            fi ;;
          *" send-keys "*" Enter "*) touch "\(f.root)/returned" ;;
          *" send-keys "*" -l continue "*)
            touch "\(f.root)/typed"
            case "\(scenario)" in
              no-echo) exit 0 ;;
              edit) set -- "$@" " edited" ;;
              crash) touch "\(f.root)/ready"; exit 0 ;;
            esac ;;
        esac
        exec "\(f.tmux)" "$@"
        """
        try script.write(toFile: wrapper, atomically: true, encoding: .utf8); chmod(wrapper, 0o700)
        f.env["VIBETERM_TMUX_BIN"] = wrapper
        if scenario == "crash" {
            let runner = Process()
            runner.executableURL = URL(fileURLWithPath: f.host)
            runner.arguments = ["continue-runner", id, token]; runner.environment = f.env
            try runner.run()
            for _ in 0..<300 where runner.isRunning && !FileManager.default.fileExists(atPath: f.root + "/ready") { usleep(10_000) }
            try require(runner.isRunning && FileManager.default.fileExists(atPath: f.root + "/ready"), "没有进入实际输入阶段")
            runner.terminate(); runner.waitUntilExit()
            let pending = try json(String(contentsOfFile: file, encoding: .utf8))
            try require(pending["attempting"] as? Bool == true, "输入前没有持久化")
            try FileManager.default.removeItem(atPath: f.root + "/typed")
        }
        let r = try run(f.host, ["continue-runner", id, token], env: f.env)
        try require(r.code == 0, "runner failed \(scenario)")
        if scenario == "dialog" { try require(FileManager.default.fileExists(atPath: f.root + "/dialog"), "没有在回显后模拟对话框") }
        let typed = FileManager.default.fileExists(atPath: f.root + "/typed")
        try require(typed == ["no-echo", "dialog", "edit"].contains(scenario), "错误输入 \(scenario) typed=\(typed)")
        try require(!FileManager.default.fileExists(atPath: f.root + "/returned"), "错误回车 \(scenario)")
        if scenario != "crash" {
            let last = try json(String(contentsOfFile: dir + "/" + id + ".last", encoding: .utf8))
            try require(last["result"] as? String == (typed ? "unconfirmed" : scenario == "working" ? "working" : "changed"), "错误状态 \(scenario) \(last["result"] ?? "nil")")
        }
    }
}

test("0.17.0：重置后继续：到点只在屏幕还是额度提示时输入 continue；没有提示、取消、终端会话都不输入", requiresTmux: true) {
    let f = try Fixture()
    f.env["VIBETERM_HELPER_BIN"] = f.host
    func screen(_ id: String) throws -> String { try f.result(f.rpc("history", ["id": id, "lines": 80]))["text"] as? String ?? "" }
    func row(_ id: String) throws -> [String: Any] {
        (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []).first { $0["id"] as? String == id } ?? [:]
    }
    func waitFor(_ id: String, _ result: String) throws -> Bool {
        for _ in 0..<150 { if try row(id)["continue_result"] as? String == result { return true }; usleep(100_000) }
        return false
    }
    let now = Int(Date().timeIntervalSince1970)
    // 1. The agent stopped on its limit: typed once, at the moment.
    let a = try f.create(), aid = a["id"] as! String, aname = "vt-" + aid.replacingOccurrences(of: "-", with: "")
    _ = try f.tm(["send-keys", "-t", "=" + aname + ":0.0", "-l", "⎿  Claude usage limit reached. Your limit will reset at 5pm"])
    _ = try f.tm(["send-keys", "-t", "=" + aname + ":0.0", "Enter"])
    _ = try f.tm(["send-keys", "-t", "=" + aname + ":0.0", "-l", "❯ "])
    usleep(300_000)
    let later = try f.result(f.rpc("continue_at", ["id": aid, "at": now + 3600]))
    try require(later["continue_at"] as? Int == now + 3600 && (try row(aid))["continue_at"] as? Int == now + 3600, "排上的继续时间应出现在列表里")
    _ = try f.result(f.rpc("continue_at", ["id": aid, "at": now - 60]))   // a newer request retires the first runner
    try require(try waitFor(aid, "sent"), "到点应输入 continue：\(try row(aid))")
    try require((try screen(aid)).components(separatedBy: "continue").count - 1 >= 1, "屏幕上应有 continue")
    try require((try row(aid))["continue_at"] == nil, "完成后不再排着")
    // 2. No limit message on screen any more (the user went on): nothing typed.
    let b = try f.create(), bid = b["id"] as! String
    _ = try f.result(f.rpc("continue_at", ["id": bid, "at": now - 60]))
    try require(try waitFor(bid, "no_limit"), "没有额度提示时不应输入：\(try row(bid))")
    try require(!(try screen(bid)).contains("continue"), "没有额度提示时屏幕上不应有 continue")
    // 3. Cancelled before the moment: the runner ends, nothing typed.
    let c = try f.create(), cid = c["id"] as! String, cname = "vt-" + cid.replacingOccurrences(of: "-", with: "")
    _ = try f.tm(["send-keys", "-t", "=" + cname + ":0.0", "-l", "You've hit your usage limit. Try again at 3:05 PM."])
    _ = try f.tm(["send-keys", "-t", "=" + cname + ":0.0", "Enter"])
    _ = try f.result(f.rpc("continue_at", ["id": cid, "at": now + 5]))
    try require(try f.result(f.rpc("continue_at", ["id": cid, "cancel": true]))["cancelled"] as? Bool == true, "取消")
    sleep(2)
    try require((try row(cid))["continue_at"] == nil && (try row(cid))["continue_result"] == nil, "取消后不排、不记结果")
    // 4. Refusals.
    f.env["VIBETERM_AGENT_OVERRIDE_shell"] = "/bin/cat"
    let sh = try f.create("shell"), shid = sh["id"] as! String
    try require(f.error(try f.rpc("continue_at", ["id": shid, "at": now + 60])) == "bad_request", "终端会话不能重置后继续")
    try require(f.error(try f.rpc("continue_at", ["id": aid, "at": now + 30 * 86_400])) == "bad_request", "8 天以外被拒")
    try require(f.error(try f.rpc("continue_at", ["id": aid])) == "bad_request", "缺少 at 被拒")
    try require(ContinueProbe.limitShown("⎿  5-hour limit reached ∙ resets 3pm") && !ContinueProbe.limitShown("All tests passed"), "额度提示识别")
}

test("close：结束会话时连同忽略 SIGHUP、nohup、脱离进程组的子进程一起结束，不留孤儿", requiresTmux: true) {
    let f = try Fixture()
    // Record only this fixture's children. A global `ps` search both needs more permission
    // and can confuse parallel worktrees running the same sleep markers.
    let script = f.root + "/stubborn.sh", pids = f.root + "/pids"
    try FileManager.default.createDirectory(atPath: pids, withIntermediateDirectories: true)
    let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"].first { (path: String) in access(path, X_OK) == 0 }
    let runner = python.map { """
    \($0) -c 'import os,subprocess
    if os.fork(): os._exit(0)
    os.setsid()
    a=subprocess.Popen(["nohup","sleep","8107"])
    b=subprocess.Popen(["\($0)","-c","import time; time.sleep(8108)"])
    open("\(pids)/8107","w").write(str(a.pid))
    open("\(pids)/8108","w").write(str(b.pid))
    os._exit(0)' &
    """ } ?? ""
    let daemon = python.map { """
    \($0) -c 'import os,signal,time
    if os.fork(): os._exit(0)
    os.setsid(); signal.signal(signal.SIGHUP, signal.SIG_IGN)
    if os.fork(): os._exit(0)
    open("\(pids)/8106","w").write(str(os.getpid()))
    time.sleep(8106)' &
    """ } ?? ""
    try """
    #!/bin/sh
    nohup sleep 8101 >/dev/null 2>&1 &
    echo $! > '\(pids)/8101'
    ( trap '' HUP; exec sleep 8102 ) &
    echo $! > '\(pids)/8102'
    sh -c 'trap "" HUP TERM; sleep 8103 & echo $! > "\(pids)/8103"; wait' &
    echo $! > '\(pids)/wrapper'
    ( nohup sleep 8104 >/dev/null 2>&1 & echo $! > '\(pids)/8104' )
    \(runner)
    \(daemon)
    exec cat
    """.write(toFile: script, atomically: true, encoding: .utf8)
    _ = chmod(script, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_shell"] = script
    let made = try f.result(f.rpc("create", ["agent": "shell", "cwd": f.home, "allow_background_server": true]))
    func recorded() -> [Int32] {
        ((try? FileManager.default.contentsOfDirectory(atPath: pids)) ?? []).compactMap {
            (try? String(contentsOfFile: pids + "/" + $0, encoding: .utf8)).flatMap {
                Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.filter { $0 > 1 }
    }
    func identity(_ pid: Int32) -> String? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info)
        else { return nil }
        return "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
    }
    var identities: [Int32: String] = [:]
    // Cleanup is also guaranteed when an assertion fails: no hours-long test daemons remain.
    defer {
        _ = try? f.rpc("close", ["id": made["id"]!, "confirm_number": made["number"]!])
        for pid in recorded() {
            if let expected = identities[pid], identity(pid) == expected { _ = kill(pid, SIGKILL) }
        }
    }
    let expected = python == nil ? 5 : 8
    for _ in 0..<60 {
        for pid in recorded() { if let value = identity(pid) { identities[pid] = value } }
        if identities.count >= expected { break }
        usleep(100_000)
    }
    try require(identities.count == expected, "测试进程没有全部启动：\(identities)")
    let closed = try f.result(f.rpc("close", ["id": made["id"] as! String, "confirm_number": made["number"] as! Int]))
    try require(closed["closed"] as? Bool == true, "close 失败")
    try require((closed["reaped"] as? Int ?? 0) >= 3, "应当有需要额外结束的进程：\(closed)")
    var left: [Int32] = []
    for _ in 0..<30 {
        left = identities.compactMap { identity($0.key) == $0.value ? $0.key : nil }
        if left.isEmpty { break }
        usleep(50_000)
    }
    try require(left.isEmpty, "结束会话后仍有进程存活：\(left)")
    let doctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    // (Other state directories' sessions — e.g. the real ones on this Mac — are "unknown" to this
    // fixture's store, so only the presence of the check is asserted here.)
    try require(["ok", "warn"].contains(doctor.first { $0["id"] as? String == "orphans" }?["status"] as? String ?? ""), "doctor 缺少遗留进程检查")
}

test("不存在的 attach-id 返回 4") {
    let f = try Fixture()
    try require(try run(f.host, ["attach-id", UUID().uuidString.lowercased()], env: f.env).code == 4, "退出码错误")
}

test("稳定编号和不复用", requiresTmux: true) {
    let f = try Fixture()
    let a = try f.create(), b = try f.create(), c = try f.create()
    try require([a,b,c].compactMap { $0["display_number"] as? String } == ["01","02","03"], "初始编号错误")
    _ = try f.result(f.rpc("close", ["id": b["id"]!, "confirm_number": 2]))
    let d = try f.create()
    try require(d["display_number"] as? String == "04", "编号被复用")
    let sessions = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(sessions.compactMap { $0["display_number"] as? String } == ["01","03","04"], "旧编号变化")
}

test("八进程并发编号与 JSON", requiresTmux: true) {
    let f = try Fixture()
    let inputs = try (0..<8).map { try encoded(["v": 1, "op": "create", "request_id": "parallel-\($0)", "params": ["agent": "claude", "cwd": f.home, "allow_background_server": true]]) }
    var processes: [(Process, Pipe, Pipe)] = []
    for input in inputs {
        let p = Process(); p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["rpc"]; p.environment = f.env
        let out = Pipe(), stdin = Pipe(); p.standardOutput = out; p.standardError = Pipe(); p.standardInput = stdin
        try p.run(); stdin.fileHandleForWriting.write(Data(input.utf8)); try stdin.fileHandleForWriting.close()
        processes.append((p, out, stdin))
    }
    var numbers: [Int] = []
    for (p, out, _) in processes {
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        let value = try f.result(json(String(decoding: data, as: UTF8.self)))
        numbers.append(value["number"] as? Int ?? -1)
    }
    try require(numbers.sorted() == Array(1...8), "并发编号不连续：\(numbers)")
    let state = try Data(contentsOf: URL(fileURLWithPath: f.root + "/state/sessions.json"))
    _ = try JSONSerialization.jsonObject(with: state)
}

test("create request_id 幂等", requiresTmux: true) {
    let f = try Fixture()
    let a = try f.create(id: "same-create"), b = try f.create(id: "same-create")
    try require(a["id"] as? String == b["id"] as? String && b["replayed"] as? Bool == true, "重复创建未重放")
    let names = try f.tm(["list-sessions", "-F", "#{session_name}"]).out.split(separator: "\n")
    try require(names.count == 1, "tmux 会话重复")
}

test("损坏状态备份与禁止自动重置", requiresTmux: true) {
    let f = try Fixture(); _ = try f.create(); _ = try f.create()
    let state = f.root + "/state/sessions.json", bak = state + ".bak"
    try "broken".write(toFile: state, atomically: true, encoding: .utf8)
    let recovered = try f.result(f.rpc("list"))
    try require((recovered["sessions"] as? [[String: Any]])?.isEmpty == false, "没有读取备份")
    try require(try String(contentsOfFile: state, encoding: .utf8) == "broken", "只读的 list 动了坏文件")
    // E-7 (0.16.1): the first write after that keeps the damaged file beside the new one
    // (`.corrupt-<uuid>`, as repair does) instead of overwriting it without a trace.
    let fromBackup = (try json(String(contentsOfFile: bak, encoding: .utf8))["sessions"] as? [Any])?.count ?? -1
    _ = try f.create()
    let kept = (try FileManager.default.contentsOfDirectory(atPath: f.root + "/state")).filter { $0.hasPrefix("sessions.json.corrupt-") }
    try require(kept.count == 1 && (try String(contentsOfFile: f.root + "/state/" + kept[0], encoding: .utf8)) == "broken", "坏主文件没有留下取证副本：\(kept)")
    // The store came from `.bak`, plus the new session.
    try require((try json(String(contentsOfFile: state, encoding: .utf8))["sessions"] as? [Any])?.count == fromBackup + 1, "写入后的主文件不完整")
    try "broken".write(toFile: state, atomically: true, encoding: .utf8)
    try "broken too".write(toFile: bak, atomically: true, encoding: .utf8)
    // Every backup generation (M4) damaged as well: nothing good is left.
    let generations = f.root + "/state/backups"
    for name in (try? FileManager.default.contentsOfDirectory(atPath: generations)) ?? [] {
        try "broken".write(toFile: generations + "/" + name, atomically: true, encoding: .utf8)
    }
    try require(f.error(try f.rpc("list")) == "state_corrupt", "未报告 state_corrupt")
    try require(try String(contentsOfFile: state, encoding: .utf8) == "broken", "坏文件被重置")
}

test("tmux 运行退出消失与身份防碰撞", requiresTmux: true) {
    let f = try Fixture(); let a = try f.create()
    let first = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(first.first?["state"] as? String == "running" && (first.first?["pane_pid"] as? Int ?? 0) > 0, "运行状态或 PID 错误")
    let id = a["id"] as! String, name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    _ = try f.tm(["send-keys", "-t", "=" + name + ":0.0", "C-d"])
    usleep(300_000)
    let exited = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(exited.first?["state"] as? String == "exited" && exited.first?["exit_status"] as? Int == 0, "退出状态错误：\(exited)")
    // tmux 3.8+ blanks the exited pane's PID: the helper still reports the recorded one.
    try require(exited.first?["pane_pid"] as? Int == first.first?["pane_pid"] as? Int, "退出后 pane_pid 变了：\(exited)")
    let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: f.root + "/state/sessions.json"))) as? [String: Any]
    let paneID = try f.tm(["display-message", "-p", "-t", "=" + name + ":0.0", "#{pane_id}"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    try require(((stored?["sessions"] as? [[String: Any]])?.first?["pane_id"] as? String) == paneID && paneID.hasPrefix("%"), "create 未记录 pane_id：\(paneID)")
    _ = try f.tm(["kill-server"])
    let gone = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(gone.first?["state"] as? String == "gone", "server 消失后仍可用")
    _ = try f.tm(["new-session", "-d", "-s", name, "/bin/cat"])
    let collision = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(collision.first?["state"] as? String == "gone", "同名新会话误认为旧会话")
}

test("重启后的空 server：gone 会话可以 close，记录删除", requiresTmux: true) {
    let f = try Fixture(); let a = try f.create(), b = try f.create()
    // A reboot leaves records whose tmux sessions are gone, under a server `vibeterm start` brought
    // up again with no sessions at all (exit-empty off): has-session then says "no current target".
    _ = try f.tm(["kill-server"])
    let fresh = try f.tm(["set", "-g", "exit-empty", "off", ";", "start-server"])
    try require(fresh.code == 0, "空 server 未启动：\(fresh.err)")
    let empty = try f.tm(["has-session", "-t", "=vt-none"])
    try require(empty.code != 0 && empty.err.lowercased().contains("no current target"), "空 server 的应答变了：\(empty.err)")
    let listed = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(listed.count == 2 && listed.allSatisfy { $0["state"] as? String == "gone" }, "重启后不是 gone：\(listed)")
    let closed = try f.result(f.rpc("close", ["id": a["id"]!, "confirm_number": a["number"]!]))
    try require(closed["closed"] as? Bool == true, "空 server 下 gone 会话 close 失败")
    let left = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(left.count == 1 && left.first?["id"] as? String == b["id"] as? String, "close 后记录未删除：\(left)")
    _ = try f.result(f.rpc("close", ["id": b["id"]!, "confirm_number": b["number"]!]))
    try require((try f.result(f.rpc("list"))["sessions"] as? [Any])?.isEmpty == true, "最后一个 gone 会话没删掉")
}

test("RPC close 确认校验", requiresTmux: true) {
    let f = try Fixture()
    let a = try f.create()
    try require(f.error(try f.rpc("close", ["id":a["id"]!,"confirm_number":99])) == "confirm_mismatch", "close 确认")
}

test("目录与标题注入防护", requiresTmux: true) {
    let f = try Fixture()
    let marker = f.root + "/injected"
    let odd = f.root + "/中文 空格 ' \" ; $(touch \(marker)) `touch \(marker)`"
    try FileManager.default.createDirectory(atPath: odd, withIntermediateDirectories: true)
    let a = try f.create(cwd: odd, title: "中文 ' \" ; $(touch x) `touch x`")
    let name = "vt-" + (a["id"] as! String).replacingOccurrences(of: "-", with: "")
    let path = try f.tm(["display-message", "-p", "-t", "=" + name + ":0.0", "#{pane_current_path}"]).out.trimmingCharacters(in: .newlines)
    guard let resolved = realpath(odd, nil) else { throw Failure("无法 realpath 测试目录") }
    defer { free(resolved) }
    try require(path == String(cString: resolved), "pane cwd 没有原样保留：\(path)")
    try require(!FileManager.default.fileExists(atPath: marker), "命令注入产生文件")
    try require(f.error(try f.rpc("create", ["agent":"claude","cwd":odd,"title":"bad\nline"])) == "invalid_title", "标题换行未拒绝")
}

test("list 报告会话的 pane 数（原生滚动只用于单 pane）", requiresTmux: true) {
    let f = try Fixture(); let a = try f.create(); let id = a["id"] as! String
    func panes() throws -> Int? {
        let list = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
        return list.first(where: { $0["id"] as? String == id })?["panes"] as? Int
    }
    try require(try panes() == 1, "新会话应为 1 个 pane")
    let name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    try require(try f.tm(["split-window", "-d", "-t", "=" + name + ":"]).code == 0, "分屏失败")
    try require(try panes() == 2, "分屏后应报告 2 个 pane")
    // Both panes in copy-mode (one of them not active): leave_history clears every pane.
    for pane in ["0", "1"] { _ = try f.tm(["copy-mode", "-t", "=" + name + ":0." + pane]) }
    func inMode() throws -> [String] { try f.tm(["list-panes", "-s", "-t", "=" + name, "-F", "#{pane_in_mode}"]).out.split(separator: "\n").map(String.init) }
    try require(try inMode() == ["1", "1"], "测试前两个 pane 应在 copy-mode")
    try require(try f.result(f.rpc("leave_history", ["id": id]))["ok"] as? Bool == true, "leave_history 失败")
    try require(try inMode() == ["0", "0"], "leave_history 应让每个 pane 回到实时")
    try require(f.error(try f.rpc("leave_history", ["id": UUID().uuidString.lowercased()])) == "session_not_found", "未知会话应报错")
}

test("ssh-gate 白名单", requiresTmux: true) {
    let f = try Fixture(); let a = try f.create(); let id = a["id"] as! String
    var env = f.env; env["SSH_ORIGINAL_COMMAND"] = "vibe-host rpc"
    try require(try json(run(f.host, ["ssh-gate"], env: env, input: #"{"v":1,"op":"list"}"#).out)["ok"] as? Bool == true, "合法 RPC 被拒")
    env["SSH_ORIGINAL_COMMAND"] = ".local/share/vibeterm/bin/vibe-host attach-id " + id
    env["VIBETERM_GATE_DRYRUN"] = "1"
    let attach = try run(f.host, ["ssh-gate"], env: env)
    try require(attach.code == 0 && attach.out.contains("attach-session"), "合法 attach 被拒")
    let argv = (try json(attach.out))["argv"] as? [String] ?? []
    try require(argv.suffix(3) == ["attach-session", "-t", "=vt-" + id.replacingOccurrences(of: "-", with: "")] && !argv.contains(";"),
                "attach 命令应只做附加：\(argv)")
    // 0.14.0 (attach_lang): the App's language after the id; the same attach.
    env["SSH_ORIGINAL_COMMAND"] = ".local/share/vibeterm/bin/vibe-host attach-id " + id + " es"
    let withLang = try run(f.host, ["ssh-gate"], env: env)
    try require(withLang.code == 0 && (try json(withLang.out))["argv"] as? [String] == argv, "带语言的 attach 被拒或不同：\(withLang.out)\(withLang.err)")
    for input in ["rpc; rm -rf ~", "attach-id ../x", "bash", ""] {
        env["SSH_ORIGINAL_COMMAND"] = "vibe-host " + input
        try require(try run(f.host, ["ssh-gate"], env: env).code == 126, "非法 SSH 命令被接受：\(input)")
    }
}

test("authorize 幂等权限备份与精准删除") {
    let f = try Fixture()
    let keyFile = f.root + "/key"
    let generated = try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", keyFile], env: f.env)
    try require(generated.code == 0, "ssh-keygen 失败")
    let key = try String(contentsOfFile: keyFile + ".pub", encoding: .utf8).trimmingCharacters(in: .newlines)
    let auth = f.home + "/.ssh/authorized_keys"
    try "other-key unchanged\n".write(toFile: auth, atomically: true, encoding: .utf8)
    for invalid in ["ssh-rsa AAAA", "ssh-ed25519 AAAA", key + "\nsecond"] {
        try require(try run(f.host, ["authorize", invalid], env: f.env).code != 0, "非法公钥被接受")
    }
    try require(try run(f.host, ["authorize", key, "--label", "phone"], env: f.env).code == 0, "授权失败")
    _ = try run(f.host, ["authorize", key, "--label", "phone"], env: f.env)
    let text = try String(contentsOfFile: auth, encoding: .utf8)
    try require(text.contains("other-key unchanged\n") && text.components(separatedBy: "vibeterm:phone").count == 2, "幂等或原有行错误")
    try require(text.contains("restrict,pty,command=\""), "授权没有 forced command")
    var st = stat(); _ = stat(auth, &st)
    try require(st.st_mode & 0o777 == 0o600, "authorized_keys 权限错误")
    let backups = try FileManager.default.contentsOfDirectory(atPath: f.home + "/.local/share/vibeterm/backup")
    try require(!backups.isEmpty, "缺少备份")
    _ = try run(f.host, ["deauthorize", "--label", "phone"], env: f.env)
    try require(try String(contentsOfFile: auth, encoding: .utf8) == "other-key unchanged\n", "删除了其他公钥")
}

test("attach-id 退出码与参数", requiresTmux: true) {
    let f = try Fixture(); let id = UUID().uuidString.lowercased()
    try require(try run(f.host, ["attach-id", id], env: f.env).code == 4, "不存在退出码")
    let a = try f.create(); let aid = a["id"] as! String
    var dry = f.env; dry["VIBETERM_GATE_DRYRUN"] = "1"
    let argv = try json(run(f.host, ["attach-id", aid], env: dry).out)["argv"] as? [String] ?? []
    try require(!argv.contains("-d") && argv.last == "=vt-" + aid.replacingOccurrences(of: "-", with: ""), "attach argv 错误")
    // The phone sizes its session; a Mac window ignores size only while a phone owns the
    // session (real clients: tmux_pty.py), so with no phone attached it sizes the session itself.
    try require(!argv.contains("ignore-size"), "手机 attach 不应带 ignore-size：\(argv)")
    let number = String(a["number"] as? Int ?? 0)
    let local = try json(run(f.host, ["attach", number], env: dry).out)["argv"] as? [String] ?? []
    try require(!local.contains("ignore-size") && local.last == "=vt-" + aid.replacingOccurrences(of: "-", with: ""),
                "无手机时本地 attach 不应带 ignore-size：\(local)")
    _ = try f.tm(["kill-server"])
    try require(try run(f.host, ["attach-id", aid], env: dry).code == 3, "gone 退出码")
}

test("history 捕获文本", requiresTmux: true) {
    let f = try Fixture(); let a = try f.create()
    let name = "vt-" + (a["id"] as! String).replacingOccurrences(of: "-", with: "")
    _ = try f.tm(["send-keys", "-t", "=" + name + ":0.0", "history-marker-42", "Enter"])
    usleep(200_000)
    let history = try f.result(f.rpc("history", ["id": a["id"]!, "lines": 100]))
    try require((history["text"] as? String ?? "").contains("history-marker-42"), "历史缺少测试文本")
}

test("0.14.0：手机建的会话带 App 语言（VIBETERM_LANG），登录会话标题按 App 语言", requiresTmux: true) {
    let f = try Fixture()
    f.env["VIBETERM_AGENT_OVERRIDE_shell"] = "/bin/cat"
    func sessionLang(_ lang: String?) throws -> String {
        let s = try f.result(try rpcLang(f, "create", ["agent": "shell", "cwd": f.home, "allow_background_server": true], lang: lang))
        let name = "vt-" + (s["id"] as! String).replacingOccurrences(of: "-", with: "")
        return try f.tm(["show-environment", "-t", "=" + name, "VIBETERM_LANG"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    try require(try sessionLang("en") == "VIBETERM_LANG=en", "en 会话")
    try require(try sessionLang("es") == "VIBETERM_LANG=es", "es 会话")
    try require(try sessionLang(nil) == "VIBETERM_LANG=zh-Hans", "旧 App（无 lang）照旧中文")
    for (lang, title) in [("en", "Sign in to Claude Code"), ("es", "Iniciar sesión en Claude Code")] {
        let login = try f.result(try rpcLang(f, "create", ["agent": "claude", "cwd": f.home, "login": true, "allow_background_server": true], lang: lang))
        try require(login["title"] as? String == title, "登录会话标题 \(lang)：\(login)")
    }
    for (lang, text) in [(HostLanguage.en, "Kitestring: A quote \" is not closed. The command didn’t run. Fix it and press Return, or press Return again to run it as is."),
                         (.zh, "Kitestring：引号 \" 没有闭合，命令没有执行。改好后回车；要照原样执行，再按一次回车。")] {
        let r = ShellCheck.notice("echo \"a", lang)
        try require(r.0 == ShellCheck.held && r.1 == text, "shell-check --full \(lang)：\(r.1)")
    }
}

test("缺少 UTF-8 locale 时设置 tmux LANG", requiresTmux: true) {
    let f = try Fixture()
    for key in ["LC_ALL", "LC_CTYPE", "LANG"] { f.env.removeValue(forKey: key) }
    let a = try f.create()
    let name = "vt-" + (a["id"] as! String).replacingOccurrences(of: "-", with: "")
    let lang = try f.tm(["show-environment", "-t", "=" + name, "LANG"])
    try require(lang.code == 0 && lang.out.trimmingCharacters(in: .whitespacesAndNewlines) == "LANG=en_US.UTF-8", "未设置 UTF-8 LANG")
    let color = try f.tm(["show-environment", "-t", "=" + name, "COLORTERM"])
    try require(color.code == 0 && color.out.trimmingCharacters(in: .whitespacesAndNewlines) == "COLORTERM=truecolor", "缺少 truecolor")
    let existing = try Fixture()
    existing.env["LANG"] = "C"
    existing.env["LC_CTYPE"] = "zh_CN.UTF-8"
    existing.env["LC_ALL"] = "fr_FR.UTF-8"
    let b = try existing.create()
    let secondName = "vt-" + (b["id"] as! String).replacingOccurrences(of: "-", with: "")
    let preserved = try existing.tm(["show-environment", "-t", "=" + secondName, "LANG"])
    try require(preserved.code == 0 && preserved.out.trimmingCharacters(in: .whitespacesAndNewlines) == "LANG=C", "覆盖了已有 LANG")
    let ctype = try existing.tm(["show-environment", "-t", "=" + secondName, "LC_CTYPE"])
    try require(ctype.code == 0 && ctype.out.trimmingCharacters(in: .whitespacesAndNewlines) == "LC_CTYPE=zh_CN.UTF-8", "未转发 LC_CTYPE")
    let all = try existing.tm(["show-environment", "-t", "=" + secondName, "LC_ALL"])
    try require(all.code == 0 && all.out.trimmingCharacters(in: .whitespacesAndNewlines) == "LC_ALL=fr_FR.UTF-8", "未转发 LC_ALL")
}

test("本地 agent 参数仍可传递", requiresTmux: true) {
    let f = try Fixture(); var env = f.env
    env["VIBETERM_GATE_DRYRUN"] = "1"
    let result = try run(f.host, ["claude", "--cwd", f.home, "--", "--help"], env: env)
    try require(result.code == 0, "本地带参数创建失败：\(result.err)")
    let sessions = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    guard let id = sessions.first?["id"] as? String else { throw Failure("本地会话未创建") }
    let name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    let pane = try f.tm(["display-message", "-p", "-t", "=" + name + ":0.0", "#{pane_start_command}"])
    try require(pane.out.contains("--help"), "本地 agent 参数丢失")
}

test("Phase 1c start 幂等、来源记录与旧来源 unknown", requiresTmux: true) {
    let f = try Fixture()
    let started = try run(f.host, ["start"], env: f.env)
    try require(started.code == 0 && started.out.contains("local-terminal"), "start 失败：\(started.err)")
    let first = try f.result(f.rpc("hello"))["server"] as? [String: Any] ?? [:]
    let pid = first["pid"] as? Int ?? 0
    // Fixture config is v2-like: no native scroll until the running server has the live key and
    // no paste guessing.
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "旧配置不应启用原生滚动")
    _ = try f.tm(["set-option", "-s", "user-keys[0]", "\u{1b}[57300~"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "粘贴猜测未关闭时不应启用原生滚动")
    _ = try f.tm(["set-option", "-g", "assume-paste-time", "0"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "未绑定退出键时不应启用原生滚动")
    _ = try f.tm(["bind-key", "-T", "copy-mode", "User0", "send-keys", "-X", "cancel"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "只绑定一张表时不应启用原生滚动")
    _ = try f.tm(["bind-key", "-T", "copy-mode-vi", "User0", "send-keys", "-X", "cancel"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "缺少对称滚轮绑定时不应启用原生滚动")
    let wheelFile = f.root + "/wheel.conf"
    try (nativeScrollWheelBinding + "\n" + nativeScrollWheelDownBinding + "\n").write(toFile: wheelFile, atomically: true, encoding: .utf8)
    _ = try f.tm(["source-file", wheelFile])
    let wheelBinding = try f.tm(["list-keys", "-T", "root", "WheelUpPane"]).out
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == true, "运行中配置满足时应启用原生滚动：\(wheelBinding)")
    _ = try f.tm(["bind-key", "-T", "copy-mode", "User0", "select-pane", "-t", "nowhere", ";", "send-keys", "-X", "cancel"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "退出键绑定被改写时不应启用原生滚动")
    try require(first["running"] as? Bool == true && first["origin"] as? String == "local-terminal" && pid > 0, "server 来源记录错误：\(first)")
    let again = try run(f.host, ["start"], env: f.env)
    try require(again.code == 0 && again.out.contains("local-terminal"), "重复 start 失败")
    let originPath = f.root + "/state/server-origin.json"
    let original = try Data(contentsOf: URL(fileURLWithPath: originPath))
    let record = try JSONSerialization.jsonObject(with: original) as? [String: Any] ?? [:]
    try require(record["server_pid"] as? Int == pid && record["origin"] as? String == "local-terminal", "server-origin.json 错误")
    let changed = try encoded(["server_pid": pid + 1, "origin": "local-terminal", "started_at": "2026-01-01T00:00:00Z"])
    try changed.write(toFile: originPath, atomically: true, encoding: .utf8)
    let second = try f.result(f.rpc("hello"))["server"] as? [String: Any] ?? [:]
    try require(second["running"] as? Bool == true && second["origin"] as? String == "unknown", "旧 PID 来源被信任")
    let legacy = try encoded(["server_pid": pid, "origin": "launchagent", "started_at": "2026-01-01T00:00:00Z"])
    try legacy.write(toFile: originPath, atomically: true, encoding: .utf8)
    let third = try f.result(f.rpc("list"))["server"] as? [String: Any] ?? [:]
    try require(third["origin"] as? String == "unknown", "旧 LaunchAgent 来源被信任")
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
    let doctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    let originCheck = doctor.first(where: { $0["id"] as? String == "server_origin" }) ?? [:]
    try require(originCheck["status"] as? String == "warn" && (originCheck["message"] as? String ?? "").contains("vibeterm stop-server && vibeterm start"), "unknown 来源未告警")
}

test("Phase 1c RPC 显式后台启动与来源警告", requiresTmux: true) {
    let f = try Fixture()
    f.env["SSH_CONNECTION"] = "test ssh connection"
    let created = try f.create()
    try require((created["warnings"] as? [String]) == ["server_not_in_gui_session"], "缺少后台启动警告")
    let info = try f.result(f.rpc("list"))["server"] as? [String: Any] ?? [:]
    try require(info["origin"] as? String == "ssh-direct", "后台 server 来源错误")
    let second = try f.result(f.rpc("create", ["agent": "claude", "cwd": f.home]))
    try require((second["warnings"] as? [String]) == ["server_not_in_gui_session"], "已有 SSH server 的 Claude 会话缺少警告")
    let codex = try f.result(f.rpc("create", ["agent": "codex", "cwd": f.home]))
    try require(codex["warnings"] == nil, "Codex 会话不应有钥匙串警告")
}

test("Phase 1c stop-server 拒绝运行会话并停止空 server", requiresTmux: true) {
    let f = try Fixture()
    let install = try run("/bin/sh", [repoRoot() + "/scripts/install.sh", "--prefix-home", f.home], env: f.env)
    try require(install.code == 0, "安装失败：\(install.err)")
    let start = try run(f.host, ["start"], env: f.env)
    try require(start.code == 0, "start 失败：\(start.err)")
    let created = try f.create()
    let refused = try run(f.host, ["stop-server"], env: f.env)
    try require(refused.code != 0 && refused.err.contains("\(created["display_number"] ?? "")"), "有运行会话时 stop-server 未拒绝或未列出会话")
    _ = try f.result(f.rpc("close", ["id": created["id"]!, "confirm_number": created["number"]!]))
    let afterClose = try f.result(f.rpc("hello"))["server"] as? [String: Any] ?? [:]
    try require(afterClose["running"] as? Bool == true, "关闭最后会话后 server 退出")
    let exitEmpty = try f.tm(["show-options", "-gqv", "exit-empty"])
    try require(exitEmpty.code == 0 && exitEmpty.out.trimmingCharacters(in: .whitespacesAndNewlines) == "off", "exit-empty 未关闭")
    let stopped = try run(f.host, ["stop-server"], env: f.env)
    try require(stopped.code == 0, "stop-server 失败：\(stopped.err)")
    let gone = try f.result(f.rpc("hello"))["server"] as? [String: Any] ?? [:]
    try require(gone["running"] as? Bool == false, "stop-server 后仍运行")
    let removed = try run("/bin/sh", [repoRoot() + "/scripts/uninstall.sh", "--prefix-home", f.home], env: f.env)
    try require(removed.code == 0, "卸载失败：\(removed.err)")
    let after = try f.tm(["show-options", "-gqv", "exit-empty"])
    try require(after.code != 0, "卸载后本项目 server 仍在运行")
}

test("Phase 1c doctor agent_auth 布尔结论且不泄露原文", requiresTmux: true) {
    let f = try Fixture()
    let shell = f.root + "/auth-shell"
    let script = """
    #!/bin/sh
    case "$*" in
      *"claude auth status --json"*) printf '%s\n' '{"loggedIn":true,"email":"LEAK_SENTINEL@example.com"}'; exit 0 ;;
      *"codex login status"*) printf '%s\n' 'LEAK_SENTINEL token' 'Not logged in' >&2; exit 1 ;;
    esac
    exit 2
    """
    try script.write(toFile: shell, atomically: true, encoding: .utf8)
    _ = chmod(shell, 0o755)
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = shell
    try require(try run(f.host, ["server-start"], env: f.env).code == 0, "server-start 失败")
    _ = try f.create()
    let response = try f.rpc("doctor")
    let serialized = try encoded(response)
    try require(!serialized.contains("LEAK_SENTINEL"), "doctor 泄露了原始凭证输出")
    let checks = try f.result(response)["checks"] as? [[String: Any]] ?? []
    guard let auth = checks.first(where: { $0["id"] as? String == "agent_auth" }) else { throw Failure("缺少 agent_auth") }
    let message = auth["message"] as? String ?? ""
    try require(auth["layer"] as? String == "cli" && message.contains("Claude Code 已登录=true") && message.contains("Codex 已登录=false"), "agent_auth 布尔结论错误：\(message)")
    try require(message.contains("锁屏后结果需实机复核"), "缺少锁屏说明")
    func diagnose(_ line: String, _ code: Int32) throws -> [String: Any] {
        let changed = script.replacingOccurrences(of: "'Not logged in' >&2; exit 1", with: "'\(line)' >&2; exit \(code)")
        try changed.write(toFile: shell, atomically: true, encoding: .utf8)
        _ = chmod(shell, 0o755)
        let result = try f.result(f.rpc("doctor"))
        try require(try !encoded(result).contains("LEAK_SENTINEL"), "泄露输出")
        return (result["checks"] as? [[String: Any]])?.first { $0["id"] as? String == "agent_auth" } ?? [:]
    }
    for code: Int32 in [0, 1, 127] {
        let item = try diagnose("cannot load settings", code)
        try require((item["message"] as? String)?.contains("Codex 已登录=未知") == true && item["status"] as? String == "info", "失败或意外输出不能推断登录状态")
    }
    try require(try diagnose("Logged in using ChatGPT", 0)["status"] as? String == "ok", "识别明确登录")
    let file = f.home + "/.local/state/agentlink/status.json"
    func sample(_ age: Double, _ context: String, _ value: Any) throws {
        try writeText(file, encoded(["schema":"agentlink.status/1", "context":context, "checked_at":Date().addingTimeInterval(-age).ISO8601Format(), "codex":["logged_in":value]]))
    }
    try sample(100, "gui", true)
    let conflict = try diagnose("Not logged in", 1)
    try require(conflict["status"] as? String == "warn" && (conflict["message"] as? String)?.contains("codex false / true") == true, "说明桌面与会话不一致")
    for (age, context, value) in [(1202.0,"gui",true as Any), (0.0,"no_keychain",true as Any), (2.0,"gui",1 as Any), (-60.0,"gui",true as Any)] {
        try sample(age, context, value)
        let answer = try diagnose("Not logged in", 1)
        try require((answer["message"] as? String)?.contains("Codex 已登录=false") == true, "过期、未来、非 GUI、类型错误的样本不采用")
    }
    try sample(950, "gui", false)
    try writeText(f.home + "/.local/state/kite-tools/login-codex.json", encoded(["at": Date().addingTimeInterval(-700).ISO8601Format()]))
    try require(try diagnose("Logged in using ChatGPT", 0)["status"] as? String == "ok", "十分钟前完成登录后不能复用更早的登出样本")
}

test("doctor agent_auth：真实交互登录 shell 的启动输出、仅 .zshrc 可见的工具、缺失和子进程超时", requiresTmux: true) {
    let f = try Fixture(), bin = f.home + "/only-for-interactive"
    f.env.removeValue(forKey: "VIBETERM_AUTH_PROBE_SHELL")
    f.env["ZDOTDIR"] = f.home
    let banner = "echo SHELL_NOISE; export PATH='\(bin):/bin:/usr/bin'\n"
    for name in [".zshrc", ".bash_profile", ".profile"] { try writeText(f.home + "/" + name, banner) }
    func install(_ name: String, _ body: String) throws {
        let p = bin + "/" + name
        try writeText(p, "#!/bin/sh\n" + body + "\n")
        _ = chmod(p, 0o700)
    }
    try install("claude", #"echo '{"loggedIn":false,"email":"MUST_NOT_ESCAPE"}'; exit 1"#)
    try install("codex", "echo 'Logged in using ChatGPT' >&2")
    try require(try run(f.host, ["server-start"], env:f.env).code == 0, "隔离启动")
    func diagnose() throws -> String {
        let result = try f.result(f.rpc("doctor"))
        let all = try encoded(result)
        try require(!all.contains("MUST_NOT_ESCAPE") && !all.contains("SHELL_NOISE"), "泄露启动内容")
        let rows = result["checks"] as? [[String: Any]]
        return rows?.first { $0["id"] as? String == "agent_auth" }?["message"] as? String ?? ""
    }
    let initial = try diagnose()
    try require(initial.contains("Claude Code 已登录=false") && initial.contains("Codex 已登录=true"), "真实 shell 结果不正确：\(initial)")
    _ = unlink(bin + "/codex")
    try require(try diagnose().contains("Codex 已登录=未知"), "命令缺失")
    let child = f.root + "/child"
    try install("codex", "/bin/sleep 40 & echo $! > '\(child)'; wait")
    let start = ProcessInfo.processInfo.systemUptime
    try require(try diagnose().contains("Codex 已登录=未知"), "命令超时")
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    guard let pid = Int32(try String(contentsOfFile: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { throw Failure("缺子进程记录") }
    for _ in 0..<35 where kill(pid, 0) == 0 { usleep(50_000) }
    try require(elapsed < 22 && kill(pid, 0) != 0 && errno == ESRCH, "超时后不能留下子进程")
}

test("Phase 1c 本机 Claude 遇 SSH server 提示修复命令", requiresTmux: true) {
    let f = try Fixture()
    f.env["SSH_CONNECTION"] = "test ssh connection"
    _ = try f.create()
    f.env.removeValue(forKey: "SSH_CONNECTION")
    f.env["VIBETERM_GATE_DRYRUN"] = "1"
    let local = try run(f.host, ["claude", "--cwd", f.home], env: f.env)
    try require(local.code == 0 && local.err.contains("vibeterm stop-server && vibeterm start"), "本机 Claude 未提示 SSH server 来源：\(local.err)")
}

test("本地 --detach 只创建不连接；show 为当前会话生成终端脚本", requiresTmux: true) {
    let f = try Fixture()
    _ = try f.create() // starts the managed server like a normal first session
    let detached = try run(f.host, ["claude", "--detach", "--cwd", f.home, "--title", "转手机", "--", "--resume", "abc"], env: f.env)
    try require(detached.code == 0 && detached.out.contains("未连接"), "--detach 失败：\(detached.err)")
    let sessions = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    guard let made = sessions.first(where: { $0["title"] as? String == "转手机" }), let id = made["id"] as? String else { throw Failure("--detach 没有创建会话") }
    try require((made["attached_clients"] as? Int ?? 0) == 0, "--detach 不应附着")
    var env = f.env; env["VIBETERM_GATE_DRYRUN"] = "1"; env["VIBETERM_SESSION_ID"] = id
    let shown = try run(f.host, ["show"], env: env)
    try require(shown.code == 0, "show 失败：\(shown.err)")
    let file = (try JSONSerialization.jsonObject(with: Data(shown.out.utf8)) as? [String: Any])?["command_file"] as? String ?? ""
    let script = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
    try require(script.hasPrefix("#!/bin/zsh") && script.contains("attach \(id)"), "show 脚本内容错误：\(script)")
    env.removeValue(forKey: "VIBETERM_SESSION_ID")
    let outside = try run(f.host, ["show"], env: env)
    try require(outside.code != 0 && outside.err.contains("不在 VibeTerm 会话里"), "会话外 show 未提示")
}

test("pair 生成链接；pair-redeem 授权手机公钥、删除配对密钥、只能用一次、过期拒绝", requiresTmux: true) {
    let f = try Fixture()
    let hk = f.root + "/hostkey.pub"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@test\n".write(toFile: hk, atomically: true, encoding: .utf8)
    var env = f.env
    env["VIBETERM_PAIR_IP"] = "100.64.0.5"; env["VIBETERM_PAIR_SKIP_SSH_CHECK"] = "1"
    env["VIBETERM_PAIR_HOSTKEY"] = hk; env["VIBETERM_PAIR_NOWAIT"] = "1"
    let made = try run(f.host, ["pair"], env: env)
    try require(made.code == 0, "pair 失败：\(made.err)")
    let lastLine = made.out.split(separator: "\n").last.map(String.init) ?? ""
    let link = (try JSONSerialization.jsonObject(with: Data(lastLine.utf8)) as? [String: Any])?["link"] as? String ?? ""
    let items = URLComponents(string: link)?.queryItems ?? []
    func q(_ n: String) -> String? { items.first { $0.name == n }?.value }
    try require(link.hasPrefix("vibeterm://pair?") && q("h") == "100.64.0.5" && q("p") == "22" && q("u") == NSUserName(), "链接字段错误：\(link)")
    try require(q("hk") == "AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy".replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"), "主机密钥错误")
    try require((q("k") ?? "").count == 43, "配对私钥长度错误")
    let keysPath = f.home + "/.ssh/authorized_keys"
    var keys = try String(contentsOfFile: keysPath, encoding: .utf8)
    try require(keys.contains("vibeterm:pairing") && keys.contains("expiry-time=\"") && keys.contains("/vibe-host pair-redeem\"," + tailnetFromOption + " ssh-ed25519 ") && !keys.contains("pty,command=\"" + f.home + "/.local/share/vibeterm/bin/vibe-host pair-redeem"), "配对密钥行错误：\(keys)")
    let phone = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm-iphone"
    let redeemed = try run(f.host, ["pair-redeem"], env: f.env, input: phone + "\n")
    try require(redeemed.code == 0 && redeemed.out.contains("\"ok\":true"), "redeem 失败：\(redeemed.out) \(redeemed.err)")
    keys = try String(contentsOfFile: keysPath, encoding: .utf8)
    try require(!keys.contains("vibeterm:pairing") && keys.contains("AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm:iphone") && keys.contains("restrict,pty,command="), "redeem 后授权错误：\(keys)")
    let again = try run(f.host, ["pair-redeem"], env: f.env, input: phone + "\n")
    try require(again.code != 0 && again.out.contains("pairing_invalid"), "配对码被重复使用")
    _ = try run(f.host, ["pair"], env: env)
    let statePath = f.root + "/state/pairing.json"
    var state = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: statePath))) as! [String: Any]
    state["expires"] = Date().timeIntervalSince1970 - 1
    try JSONSerialization.data(withJSONObject: state).write(to: URL(fileURLWithPath: statePath))
    let late = try run(f.host, ["pair-redeem"], env: f.env, input: phone + "\n")
    try require(late.code != 0 && late.out.contains("pairing_expired"), "过期配对码未拒绝")
    let bad = try run(f.host, ["pair"], env: env)
    try require(bad.code == 0, "重新 pair 失败")
    let junk = try run(f.host, ["pair-redeem"], env: f.env, input: "rm -rf /\n")
    try require(junk.code != 0 && junk.out.contains("bad_request"), "非法公钥未拒绝")
    keys = try String(contentsOfFile: keysPath, encoding: .utf8)
    try require(keys.components(separatedBy: "vibeterm:pairing").count == 2, "重新 pair 应只保留一条配对密钥")
}

test("transcript：按 Claude 进程找到对话记录并过滤包装；无记录时明确报错；limit 生效", requiresTmux: true) {
    let f = try Fixture()
    let made = try f.create()
    let id = made["id"] as! String
    try require(f.error(try f.rpc("transcript", ["id": id])) == "transcript_unavailable", "无记录时应报 transcript_unavailable")
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555555"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-p", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let records: [[String: Any]] = [
        ["type": "user", "isMeta": true, "message": ["role": "user", "content": "<local-command-caveat>x</local-command-caveat>"]],
        ["type": "user", "message": ["role": "user", "content": "<command-name>/reply</command-name>\n<command-message>reply</command-message>\n<command-args>know</command-args>"]],
        ["type": "user", "timestamp": "2026-09-28T01:02:03Z", "message": ["role": "user", "content": [["type": "text", "text": "你好 <system-reminder>secret</system-reminder>"]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "thinking", "thinking": "hidden"], ["type": "text", "text": "回答一"]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "name": "Bash", "input": ["command": "ls -la\nsecond line"]]]]],
        ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "content": "tool output"]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "name": "Read", "input": ["file_path": "/tmp/a.txt"]]]]],
        // Claude Code 2.1.28x: a pasted message between wrapper lines; a message sent mid-turn as a
        // queued_command attachment (only the human's: peers and task notifications are not prompts).
        ["type": "user", "message": ["role": "user", "content": "<pasted_content id=\"a1b2\">\n第一行\n第二行\n</pasted_content id=\"a1b2\">"]],
        ["type": "attachment", "timestamp": "2026-09-28T01:02:09Z", "attachment": ["type": "queued_command", "prompt": "顺便看下日志", "commandMode": "prompt", "origin": ["kind": "human"]]],
        ["type": "attachment", "attachment": ["type": "queued_command", "prompt": "来自别的代理", "commandMode": "prompt", "origin": ["kind": "peer"]]],
        ["type": "attachment", "attachment": ["type": "queued_command", "prompt": "<task-notification>x</task-notification>", "commandMode": "task-notification"]],
        ["type": "attachment", "isSidechain": true, "attachment": ["type": "queued_command", "prompt": "子代理", "commandMode": "prompt"]],
        ["type": "attachment", "attachment": ["type": "model", "model": "x"]],
        ["type": "user", "isCompactSummary": true, "message": ["role": "user", "content": "This session is being continued from a previous conversation…"]],
        ["type": "assistant", "isSidechain": true, "message": ["role": "assistant", "content": [["type": "text", "text": "subagent"]]]],
        ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>已清空</local-command-stdout>"]],
    ]
    let body = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\nnot json\n"
    try body.write(toFile: f.home + "/.claude/projects/-tmp-p/\(sid).jsonl", atomically: true, encoding: .utf8)
    let r = try f.result(f.rpc("transcript", ["id": id]))
    let messages = r["messages"] as? [[String: Any]] ?? []
    let pairs = messages.map { "\($0["role"] as? String ?? "")|\($0["text"] as? String ?? "")" }
    try require(r["agent"] as? String == "claude", "agent 错误")
    try require(pairs == ["user|/reply know", "user|你好", "assistant|回答一", "tool|Bash：ls -la\nRead：/tmp/a.txt", "user|第一行\n第二行", "user|顺便看下日志",
                          "note|对话已压缩（上文仍可查看）", "note|已清空"], "过滤结果错误：\(pairs)")
    try require(messages[5]["time"] as? String == "2026-09-28T01:02:09Z", "排队消息的时间缺失")
    try require(messages[1]["time"] as? String == "2026-09-28T01:02:03Z", "时间缺失")
    try require(!String(decoding: try JSONSerialization.data(withJSONObject: r), as: UTF8.self).contains("secret"), "system-reminder 泄露")
    let limited = try f.result(f.rpc("transcript", ["id": id, "limit": 2]))
    try require((limited["messages"] as? [[String: Any]])?.count == 2 && limited["truncated"] as? Bool == true, "limit 未生效")
    try require(f.error(try f.rpc("transcript", ["id": id, "limit": 0])) == "bad_request", "非法 limit 未拒绝")
    let etag = r["etag"] as? String ?? ""
    try require(!etag.isEmpty, "缺少 etag")
    let same = try f.result(f.rpc("transcript", ["id": id, "etag": etag]))
    try require(same["unchanged"] as? Bool == true && (same["messages"] as? [Any])?.isEmpty == true, "未变化时应只回 unchanged")
    try (body + "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"再问\"}}\n")
        .write(toFile: f.home + "/.claude/projects/-tmp-p/\(sid).jsonl", atomically: true, encoding: .utf8)
    let changed = try f.result(f.rpc("transcript", ["id": id, "etag": etag]))
    try require(changed["unchanged"] == nil && (changed["messages"] as? [[String: Any]])?.last?["text"] as? String == "再问", "文件变化后应返回新内容")
    try require(f.error(try f.rpc("transcript", ["id": id, "etag": 3])) == "bad_request", "非法 etag 未拒绝")
}

test("transcript：消息带稳定 id；since 游标只回增量；文件被替换时整窗重发；长回复不截断", requiresTmux: true) {
    let f = try Fixture()
    let made = try f.create()
    let id = made["id"] as! String
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555556"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-q", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let file = f.home + "/.claude/projects/-tmp-q/\(sid).jsonl"
    let long = String(repeating: "长回复。", count: 3000) // 12 000 characters: more than the old 8 000 clip
    let records: [[String: Any]] = [
        ["type": "user", "timestamp": "2026-10-12T01:02:03Z", "message": ["role": "user", "content": [["type": "text", "text": "问题一"]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "thinking", "thinking": "x"], ["type": "text", "text": long]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "name": "Bash", "input": ["command": "ls"]]]]],
    ]
    func line(_ r: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: r), as: UTF8.self) }
    var body = try records.map(line).joined(separator: "\n") + "\n"
    try body.write(toFile: file, atomically: true, encoding: .utf8)
    let first = try f.result(f.rpc("transcript", ["id": id]))
    let messages = first["messages"] as? [[String: Any]] ?? []
    try require(messages.count == 3, "应有 3 条：\(messages.count)")
    try require(messages[0]["id"] as? String == "0-0", "第一条 id 应为行偏移 0：\(String(describing: messages[0]["id"]))")
    let secondOffset = try line(records[0]).utf8.count + 1
    try require(messages[1]["id"] as? String == "\(secondOffset)-1", "第二条 id 应为第二行偏移和块序号 1：\(String(describing: messages[1]["id"]))")
    try require((messages[1]["text"] as? String)?.count == long.count, "12 000 字的回复不应被截断")
    try require(first["delta"] == nil && first["reset"] == nil, "首次请求不是增量也不是重置")
    func offset(_ cursor: Any?) -> Int? { (cursor as? String).flatMap { Int($0.split(separator: ":")[1]) } }
    guard let cursor = first["cursor"] as? String, offset(cursor) == body.utf8.count else { throw Failure("游标应指向文件末尾：\(String(describing: first["cursor"]))") }
    // Nothing new: unchanged, cursor echoed.
    let same = try f.result(f.rpc("transcript", ["id": id, "etag": first["etag"] as! String, "since": cursor]))
    try require(same["unchanged"] as? Bool == true && same["cursor"] as? String == cursor, "未变化时应回 unchanged 并带原游标")
    // Two more records, the second one incomplete (a writer midway): only the complete one comes back.
    let more: [[String: Any]] = [
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "name": "Read", "input": ["file_path": "/tmp/b"]]]]],
        ["type": "user", "message": ["role": "user", "content": "问题二"]],
    ]
    let complete = try more.map(line).joined(separator: "\n") + "\n"
    // Appended in place, as the agents write (an atomic rewrite would be a new inode: a reset).
    let appended = complete + "{\"type\":\"assistant\",\"message\":{\"role\":\"assist"
    guard let handle = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
    try handle.seekToEnd(); try handle.write(contentsOf: Data(appended.utf8)); try handle.close()
    let delta = try f.result(f.rpc("transcript", ["id": id, "since": cursor]))
    let added = (delta["messages"] as? [[String: Any]] ?? []).map { "\($0["role"] as? String ?? "")|\($0["text"] as? String ?? "")" }
    try require(delta["delta"] as? Bool == true, "应为增量回复")
    try require(added == ["tool|Read：/tmp/b", "user|问题二"], "增量内容错误：\(added)")
    let completeEnd = (try records.map(line).joined(separator: "\n") + "\n" + complete).utf8.count
    guard let cursor2 = delta["cursor"] as? String, offset(cursor2) == completeEnd else {
        throw Failure("增量游标应停在最后一个完整行之后：\(String(describing: delta["cursor"]))")
    }
    // The file replaced (/clear: a new session file with the same name here): the cursor no longer fits.
    try (try line(["type": "user", "message": ["role": "user", "content": "新对话"]]) + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let reset = try f.result(f.rpc("transcript", ["id": id, "since": cursor2]))
    let fresh = (reset["messages"] as? [[String: Any]] ?? []).map { $0["text"] as? String ?? "" }
    try require(reset["reset"] as? Bool == true && reset["delta"] == nil && fresh == ["新对话"], "文件变短后应整窗重发并标记 reset：\(fresh)")
    try require(f.error(try f.rpc("transcript", ["id": id, "since": 7])) == "bad_request", "非法 since 未拒绝")
    // A garbage cursor is just a full window.
    let junk = try f.result(f.rpc("transcript", ["id": id, "since": "nonsense"]))
    try require(junk["reset"] as? Bool == true && (junk["messages"] as? [Any])?.count == 1, "无效游标应整窗重发")
}

test("transcript before：长记录（超过 6 MiB 窗口）可逐页加载更早的对话，页与页首尾相接不重不漏；换了文件或偏移不在行首时回 reset", requiresTmux: true) {
    let f = try Fixture()
    let made = try f.create()
    let id = made["id"] as! String
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555557"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-b", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let file = f.home + "/.claude/projects/-tmp-b/\(sid).jsonl"
    // 900 records of ~9 KB (8 MB): the last 6 MiB window holds only about 700 of them. Before
    // 0.17.4 a larger limit read the same window, so the first ~200 could never be reached.
    let pad = String(repeating: "x", count: 9000)
    var body = ""
    for i in 0..<900 {
        let r: [String: Any] = ["type": "user", "message": ["role": "user", "content": "第\(i)条 " + pad]]
        body += String(decoding: try JSONSerialization.data(withJSONObject: r), as: UTF8.self) + "\n"
    }
    try body.write(toFile: file, atomically: true, encoding: .utf8)
    func numbers(_ reply: [String: Any]) -> [Int] {
        (reply["messages"] as? [[String: Any]] ?? []).compactMap { m in
            (m["text"] as? String).flatMap { t in Int(t.dropFirst().prefix(while: { $0 != "条" })) }
        }
    }
    func oldest(_ reply: [String: Any]) -> Int? {
        (reply["messages"] as? [[String: Any]] ?? []).compactMap { ($0["id"] as? String).flatMap { Int($0.split(separator: "-")[0]) } }.min()
    }
    let first = try f.result(f.rpc("transcript", ["id": id, "limit": 2000, "detail": true]))
    guard let cursor = first["cursor"] as? String, let identity = cursor.split(separator: ":").first else { throw Failure("缺少游标") }
    var seen = numbers(first)
    try require(first["truncated"] as? Bool == true && seen.last == 899 && (seen.first ?? 0) > 0, "最新一窗应只含后面的记录：\(seen.first ?? -1)…\(seen.last ?? -1)")
    var reply = first, pages = 0
    while reply["truncated"] as? Bool == true {
        guard let offset = oldest(reply) else { throw Failure("页里没有带 id 的消息") }
        reply = try f.result(f.rpc("transcript", ["id": id, "limit": 400, "detail": true, "before": "\(identity):\(offset)"]))
        try require(reply["earlier"] as? Bool == true && reply["reset"] == nil, "应为更早的一页：\(reply.keys.sorted())")
        try require(reply["cursor"] == nil && reply["etag"] == nil, "更早的一页不应改动客户端的游标与 etag")
        let page = numbers(reply)
        try require(!page.isEmpty && page.last == (seen.first ?? 0) - 1, "页应紧接在已有记录之前：\(page.last ?? -1) vs \(seen.first ?? -1)")
        seen = page + seen
        pages += 1
        if pages > 20 { throw Failure("翻页没有结束") }
    }
    try require(seen == Array(0..<900), "逐页加载后应完整得到 0…899：共 \(seen.count) 条")
    try require(pages >= 2, "limit 400 时应分多页：\(pages)")
    // Another file identity, an offset inside a line: reset, nothing; a non-string before: bad_request.
    let wrong = try f.result(f.rpc("transcript", ["id": id, "before": "other-1-2:\(body.utf8.count / 2)"]))
    try require(wrong["reset"] as? Bool == true && (wrong["messages"] as? [Any])?.isEmpty == true, "换了文件应回 reset")
    let inside = try f.result(f.rpc("transcript", ["id": id, "before": "\(identity):5"]))
    try require(inside["reset"] as? Bool == true, "偏移不在行首应回 reset")
    try require(f.error(try f.rpc("transcript", ["id": id, "before": 5])) == "bad_request", "非法 before 未拒绝")
    let hello = try f.result(f.rpc("hello"))
    try require((hello["features"] as? [String] ?? []).contains("transcript_before"), "hello 应声明 transcript_before")
}

test("transcript detail：每步工具调用带输入与结果、思考折叠、选择题/计划/待办结构化；不带 detail 时行为不变；commands 列出技能与内置命令", requiresTmux: true) {
    let f = try Fixture()
    let project = f.home + "/proj"
    try FileManager.default.createDirectory(atPath: project + "/.claude/skills/reply", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: project + "/.claude/commands/ops", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/skills/vibe", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/skills/hidden", withIntermediateDirectories: true)
    try "---\nname: reply\ndescription: \"回邮件\"\nother: x\n---\n# body".write(toFile: project + "/.claude/skills/reply/SKILL.md", atomically: true, encoding: .utf8)
    try "---\ndescription: 接力到手机\n---\n".write(toFile: f.home + "/.claude/skills/vibe/SKILL.md", atomically: true, encoding: .utf8)
    try "---\ndescription: 不给用户\nuser-invocable: false\n---\n".write(toFile: f.home + "/.claude/skills/hidden/SKILL.md", atomically: true, encoding: .utf8)
    try "# no frontmatter".write(toFile: project + "/.claude/commands/ops/deploy.md", atomically: true, encoding: .utf8)
    // Links and special files are never followed or read: a skill folder that is a link, a
    // command file that is a link, a SKILL.md that is a FIFO (would block), a bad name.
    // A linked skill folder is followed when it resolves inside home (as Claude Code does) and
    // not when it leads outside; a folder of folders (synced skills) is one level down.
    try FileManager.default.createDirectory(atPath: project + "/.claude/skills/other2", withIntermediateDirectories: true)
    try "---\nname: other2\ndescription: 经链接\n---\n".write(toFile: project + "/.claude/skills/other2/SKILL.md", atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(atPath: f.home + "/.claude/skills/linked", withDestinationPath: project + "/.claude/skills/other2")
    try FileManager.default.createDirectory(atPath: f.root + "/outside/far", withIntermediateDirectories: true)
    try "---\nname: far\ndescription: 外面\n---\n".write(toFile: f.root + "/outside/far/SKILL.md", atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(atPath: f.home + "/.claude/skills/far", withDestinationPath: f.root + "/outside/far")
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/skills/synced/abc/nested", withIntermediateDirectories: true)
    try "---\ndescription: 同步的\n---\n".write(toFile: f.home + "/.claude/skills/synced/abc/nested/SKILL.md", atomically: true, encoding: .utf8)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/skills/synced/abc/deeper/toodeep", withIntermediateDirectories: true)
    try "---\ndescription: 太深\n---\n".write(toFile: f.home + "/.claude/skills/synced/abc/deeper/toodeep/SKILL.md", atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(atPath: project + "/.claude/commands/alias.md", withDestinationPath: project + "/.claude/commands/ops/deploy.md")
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/skills/fifo", withIntermediateDirectories: true)
    try require(mkfifo(f.home + "/.claude/skills/fifo/SKILL.md", 0o600) == 0, "mkfifo")
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/skills/bad name", withIntermediateDirectories: true)
    try "---\ndescription: x\n---\n".write(toFile: f.home + "/.claude/skills/bad name/SKILL.md", atomically: true, encoding: .utf8)
    // A project whose `.claude` is itself a link: not followed (its skills stay unlisted).
    let linkedProject = f.home + "/linked-proj"
    try FileManager.default.createDirectory(atPath: linkedProject, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: linkedProject + "/.claude", withDestinationPath: project + "/.claude")
    let linkedID = try f.create(cwd: linkedProject)["id"] as! String
    let linkedNames = (try f.result(f.rpc("commands", ["id": linkedID]))["commands"] as? [[String: Any]] ?? []).map { $0["name"] as? String ?? "" }
    try require(!linkedNames.contains("reply") && linkedNames.contains("vibe"), "链接的 .claude 根不扫描：\(linkedNames)")
    // A huge commands folder: enumeration stops at its budget, but what was read is listed.
    let bigProject = f.home + "/big-proj"
    try FileManager.default.createDirectory(atPath: bigProject + "/.claude/commands", withIntermediateDirectories: true)
    for i in 0..<700 { try "# c".write(toFile: bigProject + "/.claude/commands/c\(String(format: "%04d", i)).md", atomically: true, encoding: .utf8) }
    let bigID = try f.create(cwd: bigProject)["id"] as! String
    let bigNames = (try f.result(f.rpc("commands", ["id": bigID]))["commands"] as? [[String: Any]] ?? []).map { $0["name"] as? String ?? "" }
    let bigCustom = bigNames.filter { $0.hasPrefix("c0") }
    try require(bigCustom.count >= 200 && bigCustom.count <= 300 && bigNames.contains("compact"), "超大目录按预算列出一部分（\(bigCustom.count)），内置命令仍在")
    // Custom commands past their share of the list: a custom `compact` still shadows the built-in.
    let fullProject = f.home + "/full-proj"
    try FileManager.default.createDirectory(atPath: fullProject + "/.claude/commands", withIntermediateDirectories: true)
    for i in 0..<290 { try "# a".write(toFile: fullProject + "/.claude/commands/a\(String(format: "%03d", i)).md", atomically: true, encoding: .utf8) }
    try "---\ndescription: 我的压缩\n---\n".write(toFile: fullProject + "/.claude/commands/compact.md", atomically: true, encoding: .utf8)
    let fullID = try f.create(cwd: fullProject)["id"] as! String
    let fullCommands = (try f.result(f.rpc("commands", ["id": fullID]))["commands"] as? [[String: Any]] ?? [])
    let fullCompact = fullCommands.first { $0["name"] as? String == "compact" }
    try require(fullCommands.count <= 300 && fullCompact?["source"] as? String == "command" && fullCompact?["description"] as? String == "我的压缩" && fullCommands.contains { $0["name"] as? String == "plan" }, "同名自定义命令在列表饱和时仍优先于内置，内置其余仍在：\(fullCommands.count) \(String(describing: fullCompact))")
    let made = try f.create(cwd: project)
    let id = made["id"] as! String
    let commands = (try f.result(f.rpc("commands", ["id": id]))["commands"] as? [[String: Any]] ?? [])
    let names = commands.map { $0["name"] as? String ?? "" }
    try require(names.prefix(5) == ["other2", "reply", "ops:deploy", "nested", "vibe"], "项目技能/命令在前，再用户技能：\(names.prefix(6))")
    try require(!names.contains("hidden") && names.contains("compact") && names.contains("plan"), "user-invocable:false 的技能不列；内置命令在列：\(names)")
    try require(!names.contains("alias") && !names.contains("fifo") && !names.contains("bad name"), "链接的命令文件、FIFO 与非法名称不列：\(names)")
    try require(names.contains("other2") && !names.contains("far") && !names.contains("linked") && names.contains("nested") && !names.contains("toodeep"), "home 内的链接技能列出、home 外的不列、同步目录下两层列出、更深不列：\(names)")
    try require(commands[1]["description"] as? String == "回邮件" && commands[1]["source"] as? String == "skill" && commands[2]["source"] as? String == "command", "描述与来源：\(commands[1]) \(commands[2])")
    try require(f.error(try f.rpc("commands", [:])) == "bad_request", "缺 id 未拒绝")

    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555558"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-d", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let file = f.home + "/.claude/projects/-tmp-d/\(sid).jsonl"
    func line(_ r: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: r), as: UTF8.self) }
    let questions: [[String: Any]] = [["question": "吃什么？", "header": "午饭", "multiSelect": true,
                                       "options": [["label": "面", "description": "快"], ["label": "饭", "description": "饱"]]]]
    let records: [[String: Any]] = [
        ["type": "user", "timestamp": "2026-10-13T01:00:00Z", "message": ["role": "user", "content": [["type": "text", "text": "开始"]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "thinking", "thinking": "先看文件"], ["type": "tool_use", "id": "toolu_1", "name": "Bash", "input": ["command": "ls -la", "description": "列目录"]]]]],
        ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_1", "content": "a\nb"]]], "toolUseResult": ["stdout": "a\nb", "stderr": "", "interrupted": false]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "toolu_2", "name": "Edit", "input": ["file_path": "/tmp/x.swift", "old_string": "let a = 1", "new_string": "let a = 2"]]]]],
        ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_2", "content": "The file has been updated."]]], "toolUseResult": ["filePath": "/tmp/x.swift", "structuredPatch": [["lines": ["-let a = 1", "+let a = 2"]]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "toolu_3", "name": "Bash", "input": ["command": "false"]]]]],
        ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_3", "content": "Exit code 1", "is_error": true]]], "toolUseResult": "Error: Exit code 1"],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "toolu_4", "name": "TodoWrite", "input": ["todos": [["content": "写测试", "status": "completed"], ["content": "部署", "status": "in_progress", "activeForm": "正在部署"], ["content": "汇报", "status": "pending"]]]]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "toolu_5", "name": "AskUserQuestion", "input": ["questions": questions]]]]],
    ]
    try (try records.map(line).joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    // Without detail: exactly as before (one merged tool line, no thinking, no results).
    let plain = (try f.result(f.rpc("transcript", ["id": id]))["messages"] as? [[String: Any]] ?? [])
    try require(plain.map { $0["role"] as? String ?? "" } == ["user", "tool"] && (plain[1]["text"] as? String)?.split(separator: "\n").count == 5 && plain[1]["tool"] == nil,
                "不带 detail 应仍是合并后的工具行：\(plain)")
    let r = try f.result(f.rpc("transcript", ["id": id, "detail": true]))
    let m = r["messages"] as? [[String: Any]] ?? []
    try require(m.map { $0["role"] as? String ?? "" } == ["user", "thinking", "tool", "result", "tool", "result", "tool", "result", "todos", "question"], "detail 角色序列：\(m.map { $0["role"] as? String ?? "" })")
    try require(m[1]["text"] as? String == "先看文件", "思考内容")
    try require(m[2]["tool"] as? String == "Bash" && m[2]["call"] as? String == "toolu_1" && m[2]["text"] as? String == "Bash：ls -la" && m[2]["detail"] as? String == "ls -la\n# 列目录", "Bash 调用的摘要与详情：\(m[2])")
    try require(m[3]["call"] as? String == "toolu_1" && m[3]["text"] as? String == "a\nb" && m[3]["error"] == nil, "Bash 结果：\(m[3])")
    try require(m[4]["detail"] as? String == "− let a = 1\n+ let a = 2" && m[5]["text"] as? String == "-let a = 1\n+let a = 2", "Edit 的 old/new 与补丁：\(m[4]) \(m[5])")
    try require(m[7]["error"] as? Bool == true && m[7]["text"] as? String == "Exit code 1", "失败的结果标 error：\(m[7])")
    try require(m[8]["text"] as? String == "☑ 写测试\n▶ 正在部署\n☐ 汇报", "待办清单：\(m[8])")
    let q = m[9]["questions"] as? [[String: Any]] ?? []
    try require(m[9]["call"] as? String == "toolu_5" && m[9]["text"] as? String == "吃什么？" && q.count == 1 && q[0]["multiSelect"] as? Bool == true && (q[0]["options"] as? [[String: Any]])?.count == 2, "选择题结构：\(m[9])")
    try require(f.error(try f.rpc("transcript", ["id": id, "detail": 1])) == "bad_request", "非布尔 detail 未拒绝")
    // The answer arrives as a result for the question's call (from the structured answers).
    let answered: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_5", "content": "Your questions have been answered: ..."]]],
                                   "toolUseResult": ["questions": questions, "answers": ["吃什么？": "面, 饭"]]]
    guard let handle = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
    try handle.seekToEnd(); try handle.write(contentsOf: Data((try line(answered) + "\n").utf8)); try handle.close()
    let delta = try f.result(f.rpc("transcript", ["id": id, "detail": true, "since": r["cursor"] as! String]))
    let dm = delta["messages"] as? [[String: Any]] ?? []
    try require(delta["delta"] as? Bool == true && dm.count == 1 && dm[0]["role"] as? String == "result" && dm[0]["call"] as? String == "toolu_5" && dm[0]["text"] as? String == "吃什么？ → 面, 饭", "选择题的回答作为结果增量到达：\(dm)")
    // The etag differs between the two modes: a client switching modes is not told "unchanged".
    try require((try f.result(f.rpc("transcript", ["id": id, "etag": r["etag"] as! String]))["unchanged"] as? Bool) != true, "两种模式的 etag 不应相同")
    // A long thinking block and a long result are bounded.
    let huge = String(repeating: "想。", count: 10_000)
    let big: [[String: Any]] = [["type": "assistant", "message": ["role": "assistant", "content": [["type": "thinking", "thinking": huge]]]],
                                ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "toolu_9", "content": huge]]]]]
    try (try big.map(line).joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let bounded = (try f.result(f.rpc("transcript", ["id": id, "detail": true]))["messages"] as? [[String: Any]] ?? [])
    try require(bounded.count == 2 && (bounded[0]["text"] as? String)!.count < 4_100 && (bounded[0]["text"] as? String)!.hasSuffix("字）") && (bounded[1]["text"] as? String)!.count < 6_100, "思考与结果应有上限：\(bounded.map { ($0["text"] as? String)!.count })")
    // A short summary with a detail of few characters but many bytes (combining marks), and a
    // question whose descriptions are huge: still under the reply budget, never over 4 MiB.
    let heavy = String(repeating: "a" + String(repeating: "\u{0301}", count: 2_000), count: 200) // 200 characters, ≈1 MB
    var fat: [[String: Any]] = []
    for i in 0..<6 { fat.append(["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "t\(i)", "name": "Bash", "input": ["command": "ls", "description": heavy]]]]]) }
    let fatQuestions = (0..<10).map { i -> [String: Any] in ["question": "q\(i)", "options": (0..<20).map { ["label": "o\($0)", "description": String(repeating: "描述", count: 400)] }] }
    fat.append(["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": "tq", "name": "AskUserQuestion", "input": ["questions": fatQuestions]]]]])
    try (try fat.map(line).joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let fatReply = try f.result(f.rpc("transcript", ["id": id, "detail": true]))
    let fatBytes = try JSONSerialization.data(withJSONObject: fatReply).count
    let fatMessages = fatReply["messages"] as? [[String: Any]] ?? []
    try require(fatBytes < 2_700_000, "detail 也按转义字节计入预算：\(fatBytes) 字节")
    try require(fatMessages.allSatisfy { (($0["detail"] as? String)?.utf8.count ?? 0) < 70_000 }, "单条 detail 按字节裁剪")
    // An absurd call id (an identity field) is not carried; a result for it is not matched either.
    let hugeCall = String(repeating: "\"", count: 300)
    let wild: [[String: Any]] = [["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": hugeCall, "name": String(repeating: "N", count: 300), "input": ["command": "ls"]]]]],
                                 ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": hugeCall, "content": "x"]]]]]
    try (try wild.map(line).joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let wildMessages = (try f.result(f.rpc("transcript", ["id": id, "detail": true]))["messages"] as? [[String: Any]] ?? [])
    try require(wildMessages.count == 1 && wildMessages[0]["call"] == nil && wildMessages[0]["tool"] as? String == "tool", "超长 tool/call 不作为身份字段：\(wildMessages)")
    let marks = "a" + String(repeating: "\u{0301}", count: 5_000)   // one character, ten thousand bytes
    let marked: [[String: Any]] = [["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": marks, "name": "Bash", "input": ["command": "ls"]]]]]]
    try (try marked.map(line).joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let markedMessages = (try f.result(f.rpc("transcript", ["id": id, "detail": true]))["messages"] as? [[String: Any]] ?? [])
    try require(markedMessages.count == 1 && markedMessages[0]["call"] == nil, "少字多字节的 call 也不作为身份字段")
    let fatQ = fatMessages.last?["questions"] as? [[String: Any]] ?? []
    try require(fatMessages.last?["role"] as? String == "question" && (try JSONSerialization.data(withJSONObject: fatQ)).count <= 100_000, "questions 超过 100 KB 时先去描述再整体放弃：\((try JSONSerialization.data(withJSONObject: fatQ)).count)")
}

test("commands：0.11.4 Codex 会话也列 .agents/skills（项目与用户），顺序同 Codex：项目 .agents、项目 .codex、用户 .agents、用户 .codex", requiresTmux: true) {
    let f = try Fixture()
    let project = f.home + "/proj"
    func skill(_ dir: String, _ name: String, _ description: String) throws {
        try FileManager.default.createDirectory(atPath: dir + "/" + name, withIntermediateDirectories: true)
        try "---\nname: \(name)\ndescription: \(description)\n---\n".write(toFile: dir + "/" + name + "/SKILL.md", atomically: true, encoding: .utf8)
    }
    try skill(project + "/.agents/skills", "pa", "项目 agents")
    try skill(project + "/.agents/skills", "dup", "项目 agents 的 dup")
    try skill(project + "/.codex/skills", "pc", "项目 codex")
    try skill(project + "/.codex/skills", "dup", "项目 codex 的 dup")
    try skill(f.home + "/.agents/skills", "ua", "用户 agents")
    try skill(f.home + "/.codex/skills", "uc", "用户 codex")
    // ~/.codex/skills entries are often links to skill folders elsewhere in home: still listed.
    try skill(f.home + "/kept", "linked", "链接到 home 里")
    try FileManager.default.createSymbolicLink(atPath: f.home + "/.codex/skills/linked", withDestinationPath: f.home + "/kept/linked")
    // A project's .agents/skills entry linking relatively inside home is followed; one leading out of home is not.
    try skill(project + "/plugins", "rel", "相对链接")
    try FileManager.default.createSymbolicLink(atPath: project + "/.agents/skills/rel", withDestinationPath: "../../plugins/rel")
    try skill(f.root + "/outside", "far", "外面")
    try FileManager.default.createSymbolicLink(atPath: f.home + "/.agents/skills/far", withDestinationPath: f.root + "/outside/far")
    // `.agents` has no prompts folder; a linked `.agents` root is not scanned.
    try FileManager.default.createDirectory(atPath: project + "/.agents/prompts", withIntermediateDirectories: true)
    try "---\ndescription: x\n---\n".write(toFile: project + "/.agents/prompts/nope.md", atomically: true, encoding: .utf8)
    // Codex 0.163 runs no custom prompt (`/prompts:x` and `/x` unrecognized): `.codex/prompts` is not listed (build 47).
    for dir in [project + "/.codex/prompts", f.home + "/.codex/prompts"] {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "---\ndescription: x\n---\n".write(toFile: dir + "/unrunnable.md", atomically: true, encoding: .utf8)
    }
    let made = try f.create("codex", cwd: project)
    let commands = (try f.result(f.rpc("commands", ["id": made["id"]!]))["commands"] as? [[String: Any]] ?? [])
    let custom = commands.filter { $0["source"] as? String != "builtin" }
    let names = custom.map { $0["name"] as? String ?? "" }
    try require(names == ["dup", "pa", "rel", "pc", "ua", "linked", "uc"], "Codex 技能的来源与顺序：\(names)")
    try require(custom[0]["description"] as? String == "项目 agents 的 dup", "同名技能取最先的一处：\(custom[0])")
    try require(commands.contains { $0["name"] as? String == "model" && $0["source"] as? String == "builtin" }, "内置命令仍在")
    // 0.16.2: Codex 0.166's popup (measured) has /permissions, no /approvals.
    try require(commands.contains { $0["name"] as? String == "permissions" } && !commands.contains { $0["name"] as? String == "approvals" }, "0.166：/permissions 取代了 /approvals")
    let linkedRoot = f.home + "/linked-root"
    try FileManager.default.createDirectory(atPath: linkedRoot, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: linkedRoot + "/.agents", withDestinationPath: project + "/.agents")
    let other = try f.create("codex", cwd: linkedRoot)
    let otherNames = (try f.result(f.rpc("commands", ["id": other["id"]!]))["commands"] as? [[String: Any]] ?? []).compactMap { $0["source"] as? String == "builtin" ? nil : $0["name"] as? String }
    try require(otherNames == ["ua", "linked", "uc"], "链接的 .agents 根不扫描：\(otherNames)")
    // A Claude session never lists .agents.
    let claude = try f.create(cwd: project)
    let claudeNames = (try f.result(f.rpc("commands", ["id": claude["id"]!]))["commands"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    try require(!claudeNames.contains("pa") && !claudeNames.contains("ua"), "Claude 会话不列 .agents：\(claudeNames)")
}

test("transcript：尾窗切在多字节字符中间时 id 与游标仍按原始字节算；同长度原地重写被游标校验识破；回复按字节预算裁减；长工具串封顶", requiresTmux: true) {
    let f = try Fixture()
    let made = try f.create()
    let id = made["id"] as! String
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555557"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-r", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let file = f.home + "/.claude/projects/-tmp-r/\(sid).jsonl"
    func line(_ r: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: r), as: UTF8.self) }
    func offset(_ cursor: Any?) -> Int? { (cursor as? String).flatMap { Int($0.split(separator: ":")[1]) } }
    // Filler lines of 3-byte characters so the 6 MiB tail window starts inside a character, then
    // two real records whose byte offsets are known exactly.
    let first = try line(["type": "user", "timestamp": "2026-10-12T02:00:00Z", "message": ["role": "user", "content": [["type": "text", "text": "乙问"]]]]) + "\n"
    let second = try line(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "丙答"]]]]) + "\n"
    var bytes = Data(), firstOffset = 0, secondOffset = 0
    // Move the tail relative to the filler, not the file prefix: adding prefix bytes moves
    // both the window and the filler together and can never change their relative alignment.
    let filler = try line(["type": "user", "isMeta": true, "message": ["role": "user", "content": String(repeating: "甲", count: 1000)]]) + "\n"
    var base = Data()
    while base.count < 6 * 1024 * 1024 + filler.utf8.count { base.append(contentsOf: filler.utf8) }
    for pad in 0..<filler.utf8.count {
        bytes = base
        bytes.append(contentsOf: (try line(["type": "user", "isMeta": true, "message": ["role": "user", "content": String(repeating: "x", count: pad)]]) + "\n").utf8)
        firstOffset = bytes.count; bytes.append(contentsOf: first.utf8)
        secondOffset = bytes.count; bytes.append(contentsOf: second.utf8)
        if bytes[bytes.count - 6 * 1024 * 1024] & 0xC0 == 0x80 { break }
    }
    try require(bytes[bytes.count - 6 * 1024 * 1024] & 0xC0 == 0x80, "尾窗起点应落在多字节字符中间")
    try bytes.write(to: URL(fileURLWithPath: file))
    let r = try f.result(f.rpc("transcript", ["id": id, "limit": 5]))
    let messages = r["messages"] as? [[String: Any]] ?? []
    try require(messages.suffix(2).map { $0["id"] as? String ?? "" } == ["\(firstOffset)-0", "\(secondOffset)-0"],
                "尾窗起点在多字节字符中间时 id 仍应是真实字节偏移：\(messages.suffix(2).map { $0["id"] as? String ?? "" }) 期望 \(firstOffset)/\(secondOffset)")
    try require(r["truncated"] as? Bool == true && offset(r["cursor"]) == bytes.count, "尾窗应标 truncated，游标应在文件末尾：\(String(describing: r["cursor"]))")
    // Appended in place: the delta's id is the true offset too.
    let third = try line(["type": "user", "message": ["role": "user", "content": "丁再问"]]) + "\n"
    guard let handle = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
    try handle.seekToEnd(); try handle.write(contentsOf: Data(third.utf8)); try handle.close()
    let delta = try f.result(f.rpc("transcript", ["id": id, "since": r["cursor"] as! String]))
    try require(delta["delta"] as? Bool == true && (delta["messages"] as? [[String: Any]])?.first?["id"] as? String == "\(bytes.count)-0", "增量 id 应为追加处的字节偏移：\(String(describing: delta["messages"]))")
    // Rewritten in place to the same length (same inode): the bytes before the cursor changed.
    var rewritten = bytes + Data(third.utf8)
    let marker = Data("丁再问".utf8), replacement = Data("戊再问".utf8)
    if let range = rewritten.range(of: marker, options: .backwards) { rewritten.replaceSubrange(range, with: replacement) }
    guard let rewrite = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
    try rewrite.seek(toOffset: 0); try rewrite.write(contentsOf: rewritten); try rewrite.close()
    let after = try f.result(f.rpc("transcript", ["id": id, "since": delta["cursor"] as! String, "limit": 5]))
    try require(after["reset"] as? Bool == true && (after["messages"] as? [[String: Any]])?.last?["text"] as? String == "戊再问", "同长度原地重写后，游标校验应失败并整窗重发：\(String(describing: after["reset"]))")
    // Rewritten far from the end (the last bytes untouched): still noticed.
    var deep = rewritten
    if let range = deep.range(of: Data("乙问".utf8)) { deep.replaceSubrange(range, with: Data("己问".utf8)) }
    guard let deepWrite = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
    try deepWrite.seek(toOffset: 0); try deepWrite.write(contentsOf: deep); try deepWrite.close()
    let deepReply = try f.result(f.rpc("transcript", ["id": id, "since": after["cursor"] as! String, "limit": 5]))
    let deepTexts = (deepReply["messages"] as? [[String: Any]] ?? []).map { $0["text"] as? String ?? "" }
    try require(deepReply["reset"] as? Bool == true && deepTexts.contains("己问"), "离末尾很远的同长度重写也应被游标校验识破：\(String(describing: deepReply["reset"])) \(deepTexts)")
    // Budget: replies are cut by JSON bytes, never over the client's 4 MiB cap.
    let huge = String(repeating: "长回复/\"引号\"。", count: 4000) // ≈ 40 000 characters, with escapes
    var big: [[String: Any]] = []
    for _ in 0..<40 { big.append(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": huge]]]]) }
    let bigBody = try big.map(line).joined(separator: "\n") + "\n"
    try bigBody.write(toFile: file, atomically: true, encoding: .utf8)
    let budget = try f.result(f.rpc("transcript", ["id": id]))
    let encoded = try JSONSerialization.data(withJSONObject: budget)
    try require(encoded.count < 3_900_000 && budget["truncated"] as? Bool == true && (budget["messages"] as? [Any])!.count < 40,
                "回复应按字节预算裁减并标 truncated：\(encoded.count) 字节，\((budget["messages"] as? [Any])!.count) 条")
    // One entry of few characters but many bytes (combining marks): bounded by bytes, under 4 MiB.
    let heavy = String(repeating: "a" + String(repeating: "\u{0301}", count: 10_000), count: 200) // 200 characters, ≈4 MB
    try (try line(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": heavy]]]]) + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let heavyReply = try f.result(f.rpc("transcript", ["id": id]))
    let heavyBytes = try JSONSerialization.data(withJSONObject: heavyReply).count
    try require(heavyBytes < 3_900_000 && ((heavyReply["messages"] as? [[String: Any]])?.first?["text"] as? String)?.hasSuffix("…（已截断）") == true, "少字多字节的单条也应按字节裁剪：\(heavyBytes) 字节")
    // Text that is small raw but huge once JSON-escaped (control characters cost six bytes each),
    // through the one user path that used to skip clip(): bounded, no crash.
    let nuls = String(repeating: "\u{0}", count: 450_000) + String(repeating: "x", count: 550_000)
    try (try line(["type": "user", "message": ["role": "user", "content": "<command-name>/x</command-name>\n<command-args>\(nuls)</command-args>"]]) + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let escaped = try f.result(f.rpc("transcript", ["id": id]))
    let escapedBytes = try JSONSerialization.data(withJSONObject: escaped).count
    try require(escapedBytes < 3_900_000 && ((escaped["messages"] as? [[String: Any]])?.first?["text"] as? String)?.hasSuffix("…（已截断）") == true, "控制字符转义后的大小也应受预算约束：\(escapedBytes) 字节")
    // A run of 1 000 tool calls: the newest 300 and one line saying how many were left out.
    var calls: [[String: Any]] = []
    for n in 0..<1000 { calls.append(["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "name": "Bash", "input": ["command": "step \(n)"]]]]]) }
    try (try calls.map(line).joined(separator: "\n") + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    let run = try f.result(f.rpc("transcript", ["id": id]))
    let tool = (run["messages"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    let toolLines = tool.split(separator: "\n")
    try require(toolLines.count == 301 && toolLines.first == "…（省略 700 步）" && toolLines.last == "Bash：step 999", "长工具串应封顶：\(toolLines.count) 行，首行 \(toolLines.first ?? "")")
}

test("分屏/新窗口后会话仍为 running；close 真正结束 tmux 会话", requiresTmux: true) {
    let f = try Fixture()
    let made = try f.create()
    let id = made["id"] as! String
    let sessions0 = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    let name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    _ = try f.tm(["split-window", "-t", "=" + name, "-d"])
    _ = try f.tm(["new-window", "-t", "=" + name, "-d"])
    let listed = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(listed.first?["state"] as? String == "running", "分屏后被误判：\(listed.first?["state"] ?? "?")")
    try require(listed.first?["pane_pid"] as? Int == sessions0.first?["pane_pid"] as? Int, "pane_pid 变了")
    try require(f.error(try f.rpc("history", ["id": id])) == "", "分屏后 history 失败")
    _ = try f.result(f.rpc("close", ["id": id, "confirm_number": made["number"] as! Int]))
    try require(try f.tm(["has-session", "-t", "=" + name]).code != 0, "close 后 tmux 会话仍在")
}

test("pair：同时只能运行一个；配对密钥到期时间为 UTC 秒；help 可用", requiresTmux: true) {
    let f = try Fixture()
    let hk = f.root + "/hostkey.pub"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy\n".write(toFile: hk, atomically: true, encoding: .utf8)
    var env = f.env
    env["VIBETERM_PAIR_IP"] = "100.64.0.5"; env["VIBETERM_PAIR_SKIP_SSH_CHECK"] = "1"; env["VIBETERM_PAIR_HOSTKEY"] = hk; env["VIBETERM_PAIR_NOWAIT"] = "1"
    _ = try run(f.host, ["pair"], env: env)
    let keys = try String(contentsOfFile: f.home + "/.ssh/authorized_keys", encoding: .utf8)
    try require(keys.range(of: #"expiry-time="\d{14}Z""#, options: .regularExpression) != nil, "到期时间格式错误：\(keys)")
    try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    let fd = open(f.root + "/state/pair.lock", O_CREAT | O_RDWR, 0o600)
    try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "测试无法持有 pair.lock")
    defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
    let busy = try run(f.host, ["pair"], env: env)
    try require(busy.code != 0 && busy.err.contains("另一个 vibeterm pair 正在运行"), "并发 pair 未拒绝：\(busy.err)")
    let help = try run(f.host, ["help"], env: f.env)
    try require(help.code == 0 && help.out.contains("pair") && help.out.contains("attach"), "help 输出缺失")
    let unknown = try run(f.host, ["claude", "--resume"], env: f.env)
    try require(unknown.code != 0 && unknown.err.contains("--"), "未知参数没有提示 --")
}

test("transcript 游标：校验点只覆盖游标前 64 KiB；截断、同 inode 重写、替换成新文件后增量都回退整窗；0.10.8 的整窗游标仍可增量", requiresTmux: true) {
    let f = try Fixture()
    let made = try f.create()
    let id = made["id"] as! String
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555559"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-c", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let file = f.home + "/.claude/projects/-tmp-c/\(sid).jsonl"
    func user(_ text: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["type": "user", "message": ["role": "user", "content": text]]), as: UTF8.self) + "\n"
    }
    func parts(_ cursor: Any?) -> [Int] { (cursor as? String)?.split(separator: ":", omittingEmptySubsequences: false).dropFirst().prefix(2).compactMap { Int($0) } ?? [] }
    func texts(_ r: [String: Any]) -> [String] { (r["messages"] as? [[String: Any]] ?? []).map { $0["text"] as? String ?? "" } }
    func append(_ s: String) throws {
        guard let h = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
        try h.seekToEnd(); try h.write(contentsOf: Data(s.utf8)); try h.close()
    }
    func inode() -> UInt64 { var st = stat(); return stat(file, &st) == 0 ? UInt64(st.st_ino) : 0 }
    // About 300 KiB of records, more than the checkpoint.
    var lines: [String] = []
    for i in 0..<300 { lines.append(try user("填充 \(i) " + String(repeating: "x", count: 1000))) }
    lines.append(try user("最后一条"))
    let body = lines.joined()
    try body.write(toFile: file, atomically: true, encoding: .utf8)
    let first = try f.result(f.rpc("transcript", ["id": id]))
    let c1 = parts(first["cursor"])
    try require(c1.count == 2 && c1[0] == body.utf8.count && c1[0] - c1[1] == 64 * 1024, "整窗游标应指向文件末尾，校验点只覆盖末尾 64 KiB：\(String(describing: first["cursor"]))")
    // Appended: a delta, and its new checkpoint again covers the last 64 KiB.
    try append(try user("追加一"))
    let d1 = try f.result(f.rpc("transcript", ["id": id, "since": first["cursor"] as! String]))
    let c2 = parts(d1["cursor"])
    try require(d1["delta"] as? Bool == true && texts(d1) == ["追加一"] && c2.count == 2 && c2[0] - c2[1] == 64 * 1024, "追加后应为增量，新校验点 64 KiB：\(texts(d1)) \(String(describing: d1["cursor"]))")
    // Truncated in place (same inode) below the cursor, then written on: whole window, reset.
    let before = inode()
    let half = lines.prefix(150).joined().utf8.count
    guard let t = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
    try t.truncate(atOffset: UInt64(half)); try t.close()
    try append(try user("截断后"))
    try require(inode() == before, "截断应保持同一 inode")
    let r1 = try f.result(f.rpc("transcript", ["id": id, "since": d1["cursor"] as! String]))
    try require(r1["reset"] as? Bool == true && r1["delta"] == nil && texts(r1).last == "截断后" && texts(r1).count == 151, "截断后应整窗重发并标 reset：\(String(describing: r1["reset"])) \(texts(r1).suffix(2))")
    // Rewritten in place (same inode) with other records, longer than the cursor: the checked
    // bytes before the cursor differ, whole window.
    var other: [String] = []
    for i in 0..<400 { other.append(try user("重写 \(i) " + String(repeating: "y", count: 1000))) }
    other.append(try user("重写最后"))
    guard let w = FileHandle(forWritingAtPath: file) else { throw Failure("无法打开记录文件") }
    try w.truncate(atOffset: 0); try w.write(contentsOf: Data(other.joined().utf8)); try w.close()
    try require(inode() == before && other.joined().utf8.count > parts(r1["cursor"]).first ?? .max, "重写应保持同一 inode 且比游标长")
    let r2 = try f.result(f.rpc("transcript", ["id": id, "since": r1["cursor"] as! String]))
    try require(r2["reset"] as? Bool == true && r2["delta"] == nil && texts(r2).last == "重写最后", "同 inode 重写后应整窗重发：\(String(describing: r2["reset"])) \(texts(r2).suffix(1))")
    // Replaced by a new file (new inode) holding the same bytes plus one record, as a /clear or
    // an editor's atomic save would: the identity changed, whole window.
    let replaced = other.joined() + (try user("新文件"))
    try replaced.write(toFile: file, atomically: true, encoding: .utf8)
    try require(inode() != before, "原子写入应换 inode")
    let r3 = try f.result(f.rpc("transcript", ["id": id, "since": r2["cursor"] as! String]))
    try require(r3["reset"] as? Bool == true && r3["delta"] == nil && texts(r3).last == "新文件", "换成新文件后应整窗重发：\(String(describing: r3["reset"])) \(texts(r3).suffix(1))")
    // A cursor from 0.10.8 (checkpoint over the whole window, here the whole file) still gives a delta.
    func fnv(_ data: Data) -> String { var h: UInt64 = 0xcbf29ce484222325; for b in data { h = (h ^ UInt64(b)) &* 0x100000001b3 }; return String(h, radix: 16) }
    let identity = (r3["cursor"] as! String).split(separator: ":")[0]
    let old = "\(identity):\(replaced.utf8.count):0:\(fnv(Data(replaced.utf8)))"
    try append(try user("旧游标之后"))
    let d2 = try f.result(f.rpc("transcript", ["id": id, "since": old]))
    let c3 = parts(d2["cursor"])
    try require(d2["delta"] as? Bool == true && texts(d2) == ["旧游标之后"] && c3.count == 2 && c3[0] - c3[1] == 64 * 1024, "旧版整窗游标应仍可增量，新游标改为 64 KiB 校验点：\(texts(d2)) \(String(describing: d2["cursor"]))")
    // The same old cursor with a wrong checkpoint: whole window.
    let bad = try f.result(f.rpc("transcript", ["id": id, "since": "\(identity):\(replaced.utf8.count):0:0"]))
    try require(bad["reset"] as? Bool == true, "校验不符的旧游标应整窗重发")
}

test("transcript：procStart 与进程不符（pid 复用）时不采用该状态文件", requiresTmux: true) {
    let f = try Fixture()
    let made = try f.create()
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555556"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-p", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\",\"procStart\":\"Thu Jan  1 00:00:00 1970\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    try "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"不该出现\"}}\n".write(toFile: f.home + "/.claude/projects/-p/\(sid).jsonl", atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("transcript", ["id": made["id"] as! String])) == "transcript_unavailable", "过期状态文件被采用")
}

test("authorize：同一公钥已有不受限的行（注释含 vibeterm:）时拒绝，不当作已授权") {
    let f = try Fixture()
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz"
    try (key + " my-laptop vibeterm:iphone\n").write(toFile: f.home + "/.ssh/authorized_keys", atomically: true, encoding: .utf8)
    let r = try run(f.host, ["authorize", key, "--label", "iphone"], env: f.env)
    try require(r.code != 0 && r.err.contains("非受限"), "不受限行被当作已授权：\(r.err)")
}

test("Phase 1c tcc_probe 超时杀掉 FIFO 探测进程") {
    let f = try Fixture()
    let fifo = f.root + "/blocked-fifo"
    try require(mkfifo(fifo, 0o600) == 0, "无法创建测试 FIFO")
    let stub = f.root + "/tmux-stub"
    let script = """
    #!/bin/sh
    while [ "$1" = -u ] || [ "$1" = -N ] || [ "$1" = -S ] || [ "$1" = -f ]; do
      case "$1" in -u|-N) shift ;; *) shift 2 ;; esac
    done
    case "$1" in
      show-options) echo "43210 3.6b"; exit 0 ;;
      display-message) echo 43210; exit 0 ;;
      run-shell)
        shift
        background=0
        if [ "$1" = -b ]; then background=1; shift; fi
        if [ "$1" = -c ]; then dir=$2; shift 2; fi
        if [ "$background" -eq 1 ]; then
          (cd "$dir" && /bin/sh -c "$1") </dev/null >/dev/null 2>&1 &
          exit 0
        fi
        cd "$dir" && /bin/sh -c "$1"
        ;;
      -V) echo 'tmux stub'; exit 0 ;;
    esac
    exit 1
    """
    try script.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    f.env["VIBETERM_TMUX_BIN"] = stub
    try "stub".write(toFile: f.socket, atomically: true, encoding: .utf8)
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
    f.env["VIBETERM_TCC_PROBE_DIRS"] = String(decoding: try JSONSerialization.data(withJSONObject: [fifo, f.home, f.home]), as: UTF8.self)
    let started = Date()
    let response = try f.rpc("doctor")
    try require(Date().timeIntervalSince(started) < 12, "tcc_probe 未在超时后返回")
    let checks = try f.result(response)["checks"] as? [[String: Any]] ?? []
    guard let tcc = checks.first(where: { $0["id"] as? String == "tcc_probe" }) else { throw Failure("缺少 tcc_probe") }
    let message = tcc["message"] as? String ?? ""
    try require(tcc["status"] as? String == "warn" && message.contains("Documents=timeout") && message.contains("隐私授权弹窗"), "TCC 超时结论错误：\(message)")
    usleep(100_000)
    let writer = open(fifo, O_WRONLY | O_NONBLOCK)
    if writer >= 0 { _ = close(writer) }
    try require(writer < 0 && errno == ENXIO, "超时后 FIFO 探测进程仍在运行")
}


test("主文件丢失时从有效备份恢复且不复用编号", requiresTmux: true) {
    let f = try Fixture(); _ = try f.create(); _ = try f.create()
    let state = f.root + "/state/sessions.json"
    // Simulate a crash between "write .bak" and "rename new file into place".
    try FileManager.default.removeItem(atPath: state)
    let listed = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(listed.count == 2, "备份未被读取：\(listed.count)")
    let next = try f.create()
    try require(next["display_number"] as? String == "03", "编号被复用：\(next["display_number"] ?? "?")")
}

test("标题 trim、空白拒绝、根目录默认标题") {
    let f = try Fixture()
    try require(resolvedTitle("   ", cwd: f.home) == "h", "空白标题应回退到目录名")
    try require(!validTitle("   "), "纯空白标题不应通过校验")
    try require(resolvedTitle("  项目 A  ", cwd: f.home) == "项目 A", "标题未 trim")
    try require(resolvedTitle(nil, cwd: "/") == "/", "根目录默认标题错误")
    try require(resolvedTitle(nil, cwd: "/Users/x/中文 目录") == "中文 目录", "默认标题错误")
}

test("tmux 版本解析与最低版本判断") {
    try require(parseTmuxVersion("tmux 3.6a").map { $0 == (3, 6) } == true, "3.6a 解析失败")
    try require(parseTmuxVersion("tmux next-3.7").map { $0 == (3, 7) } == true, "next-3.7 解析失败")
    try require(parseTmuxVersion("tmux 2.9").map { $0 == (2, 9) } == true, "2.9 解析失败")
    try require(parseTmuxVersion("garbage") == nil, "垃圾输入应返回 nil")
}

test("本地 --cwd 接受相对路径", requiresTmux: true) {
    let f = try Fixture()
    try FileManager.default.createDirectory(atPath: f.home + "/proj/sub", withIntermediateDirectories: true)
    var env = f.env; env["VIBETERM_GATE_DRYRUN"] = "1"
    let p = Process(); p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["claude", "--cwd", "sub"]
    p.environment = env; p.currentDirectoryURL = URL(fileURLWithPath: f.home + "/proj")
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe(); p.standardInput = FileHandle.nullDevice
    try p.run(); _ = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    try require(p.terminationStatus == 0, "相对 --cwd 创建失败")
    let sessions = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(sessions.first?["cwd"] as? String == f.home + "/proj/sub", "相对路径未解析：\(sessions.first?["cwd"] ?? "?")")
}


test("put：UTF-8 文件名字节上限、emoji、空文件、严格文件头与正文长度") {
    let f = try Fixture()
    let emptyDigest = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    func send(_ object: [String: Any], ending: String = "\n", body: String = "") throws -> [String: Any] {
        try json(runData(f.host, ["put"], env: f.env, input: Data((try encoded(object) + ending + body).utf8)).out)
    }
    for name in ["中文文件.txt", String(repeating: "🏳️‍🌈", count: 70) + ".txt", "...", "a..b.txt", "a." + String(repeating: "中", count: 30)] {
        let value = try f.result(send(["v": 1, "name": name, "size": 0, "sha256": emptyDigest]))
        let path = value["path"] as! String, base = (path as NSString).lastPathComponent
        try require(base.utf8.count < 255 && !base.contains(".."), "文件名不安全或过长")
        try require((try Data(contentsOf: URL(fileURLWithPath: path))).isEmpty, "空文件内容有误")
        if name == "中文文件.txt" { try require(base.hasSuffix(name), "中文被破坏") }
    }
    let head: [String: Any] = ["v": 1, "name": "a", "size": 0, "sha256": emptyDigest]
    try require(f.error(try send(head, ending: "")) == "bad_request", "文件头必须有换行")
    try require(f.error(try send(head, body: "x")) == "bad_request", "多余正文未拒绝")
    for size: Any in [true, 0.5, "0", NSNull()] {
        var invalid = head; invalid["size"] = size
        try require(f.error(try send(invalid)) == "bad_request", "非整数 size 未拒绝")
    }
    var badDigest = head; badDigest["sha256"] = emptyDigest + "\n"
    try require(f.error(try send(badDigest)) == "bad_request", "hash 尾部换行未拒绝")
}

test("put：同时完成的同名上传不覆盖、不报冲突、不留下 part") {
    let f = try Fixture()
    let header = try encoded(["v": 1, "name": "concurrent.txt", "size": 3,
                              "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"])
    var jobs: [(Process, Pipe, Pipe)] = []
    for _ in 0..<8 {
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["put"]; p.environment = f.env
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        try p.run(); input.fileHandleForWriting.write(Data((header + "\na").utf8))
        jobs.append((p, input, output))
    }
    usleep(200_000) // all eight writers overlap before their bodies complete
    for (_, input, _) in jobs { input.fileHandleForWriting.write(Data("bc".utf8)); try input.fileHandleForWriting.close() }
    var paths = Set<String>()
    for (p, _, output) in jobs {
        let value = try f.result(json(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)))
        p.waitUntilExit()
        let path = value["path"] as! String
        try require(try String(contentsOfFile: path, encoding: .utf8) == "abc", "并发上传内容错误")
        paths.insert(path)
    }
    try require(paths.count == 8, "并发上传覆盖了已有文件")
    let files = FileManager.default.enumerator(atPath: f.root + "/state/inbox")?.allObjects as? [String] ?? []
    try require(!files.contains { $0.hasSuffix(".part") }, "并发上传留下 part")
}

test("ssh-gate 与 RPC：末尾换行、布尔数值和错误参数类型均拒绝") {
    let f = try Fixture()
    for suffix in ["\n", "\r", "\r\n", " ", "\t", ";true"] {
        var env = f.env; env["SSH_ORIGINAL_COMMAND"] = "vibe-host attach-id 11111111-2222-4333-8444-555555555555" + suffix
        try require(try run(f.host, ["ssh-gate"], env: env).code == 126, "attach 白名单非精确匹配")
    }
    try require(f.error(try f.raw(#"{"v":true,"op":"list"}"#)) == "bad_request", "Bool 版本被接受")
    try require(f.error(try f.raw(#"{"v":1,"op":"list","params":[]}"#)) == "bad_request", "数组 params 被忽略")
    for op in ["transcript", "history", "doctor", "close"] {
        let field = ["transcript": "limit", "history": "lines", "doctor": "port", "close": "confirm_number"][op]!
        for value: Any in [true, 1.5, "1"] {
            try require(f.error(try f.rpc(op, ["id": "11111111-2222-4333-8444-555555555555", field: value])) == "bad_request", "非整数 \(field) 被接受")
        }
    }
}


/// A controlled tmux listing lets process/file/cache regressions run even where the sandbox
/// refuses UNIX sockets. Real tmux lifecycle/identity coverage remains in the integration tests.
func transcriptFixture(_ f: Fixture, pid: Int32 = getpid(), agent: String = "claude") throws -> String {
    let id = "11111111-2222-4333-8444-555555555555", name = "vt-11111111222243338444555555555555"
    try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    let record: [String: Any] = ["id": id, "number": 1, "agent": agent, "title": "test", "cwd": f.home,
        "created_at": "2026-09-30T00:00:00Z", "tmux_name": name, "tmux_server_pid": 123,
        "tmux_session_created": 123, "pane_pid": Int(pid)]
    let store: [String: Any] = ["schema": 1, "host_id": id, "next_number": 2, "sessions": [record], "requests": [:], "recent_dirs": []]
    try encoded(store).write(toFile: f.root + "/state/sessions.json", atomically: true, encoding: .utf8)
    let stub = f.root + "/tmux-stub"
    try "stub".write(toFile: f.socket, atomically: true, encoding: .utf8)
    try "#!/bin/sh\nprintf '123\\t\(name)\\t123\\t\(pid)\\t0\\t0\\t%%0\\t0\\t120x40\\n'\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755); f.env["VIBETERM_TMUX_BIN"] = stub
    // macOS checks a file it never ran before, now and then for over 2 s, the limit of some callers
    // (tmux itself is never that new): that first run happens here.
    let first = Process(); first.executableURL = URL(fileURLWithPath: stub); first.standardOutput = FileHandle.nullDevice
    try first.run(); first.waitUntilExit()
    return id
}

func claudeFixture(_ f: Fixture, pid: Int32 = getpid(), session: String, body: String, start: String? = nil) throws -> String {
    let directory = f.home + "/.claude/projects/-fixture"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    var status: [String: Any] = ["sessionId": session]
    if let start { status["procStart"] = start }
    try encoded(status).write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let file = directory + "/" + session + ".jsonl"
    try body.write(toFile: file, atomically: true, encoding: .utf8)
    return file
}

test("transcript 缓存：半行、快速重写、截断、损坏缓存、进程身份与 compact 切换") {
    let f = try Fixture(), sid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    let id = try transcriptFixture(f)
    let row = #"{"type":"user","message":{"content":"hello"}}"#
    let path = try claudeFixture(f, session: sid, body: row + "\n" + row)
    let initial = try f.result(f.rpc("transcript", ["id": id]))
    try require((initial["messages"] as? [Any])?.count == 1, "半行记录被当作完整记录")
    let etag = initial["etag"] as! String
    try require(try f.result(f.rpc("transcript", ["id": id, "etag": etag]))["unchanged"] as? Bool == true, "缓存未命中")
    let cache = f.root + "/state/transcripts/" + id + ".json"
    var mapping = try json(String(contentsOfFile: cache, encoding: .utf8))
    try require(mapping["agent"] as? String == "claude" && !String(describing: mapping).contains("hello"), "缓存包含正文")
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path)); try handle.seekToEnd(); try handle.write(contentsOf: Data([10])); try handle.close()
    let appended = try f.result(f.rpc("transcript", ["id": id, "etag": etag]))
    try require((appended["messages"] as? [Any])?.count == 2, "半行补全后未更新")
    let modified = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate]!
    let replacement = Data((row.replacingOccurrences(of: "hello", with: "world") + "\n" + row + "\n").utf8)
    let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: path)); try writer.write(contentsOf: replacement); try writer.close()
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
    let rewritten = try f.result(f.rpc("transcript", ["id": id, "etag": appended["etag"]!]))
    try require((rewritten["messages"] as? [[String: Any]])?.first?["text"] as? String == "world", "同大小/mtime 重写未刷新")
    try Data().write(to: URL(fileURLWithPath: path))
    let truncated = try f.result(f.rpc("transcript", ["id": id, "etag": rewritten["etag"]!]))
    try require((truncated["messages"] as? [Any])?.isEmpty == true && truncated["unchanged"] == nil, "截断后仍显示旧正文")
    let next = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeef"
    _ = try claudeFixture(f, session: next, body: row + "\n")
    let switched = try f.result(f.rpc("transcript", ["id": id, "etag": truncated["etag"]!]))
    try require((switched["messages"] as? [Any])?.count == 1 && switched["unchanged"] == nil, "compact sessionId 切换后仍用旧记录")
    mapping = try json(String(contentsOfFile: cache, encoding: .utf8))
    var identities = mapping["processes"] as! [[String: Any]]; identities[0]["seconds"] = 0
    mapping["processes"] = identities; mapping["path"] = path
    try encoded(mapping).write(toFile: cache, atomically: true, encoding: .utf8)
    try require((try f.result(f.rpc("transcript", ["id": id]))["messages"] as? [Any])?.count == 1, "复用 PID 缓存未失效")
    try "broken".write(toFile: cache, atomically: true, encoding: .utf8)
    _ = try f.result(f.rpc("transcript", ["id": id]))
    _ = try claudeFixture(f, session: next, body: row + "\n", start: "Thu Jan  1 00:00:00 1970")
    try require(f.error(try f.rpc("transcript", ["id": id])) == "transcript_unavailable", "procStart 错误时未拒绝")
}

test("transcript：原生查找 pane 子进程") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/sleep"); child.arguments = ["20"]
    try child.run(); defer { child.terminate(); child.waitUntilExit() }
    let pid = child.processIdentifier
    _ = try claudeFixture(f, pid: pid, session: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", body: #"{"type":"user","message":{"content":"child"}}"# + "\n")
    let found = try f.result(f.rpc("transcript", ["id": id]))
    try require((found["messages"] as? [[String: Any]])?.first?["text"] as? String == "child", "未找到子进程记录")
}

test("transcript context：0.16.6 Claude 的用量、窗口推算、压缩与无关记录") {
    // Synthetic records in the shapes Claude Code 2.1.327 writes (measured 2026-11-18: the status
    // line's current_usage equals input + cache creation + cache read of the newest assistant record).
    func line(_ object: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
    func assistant(_ model: String, input: Int, create: Int, read: Int, output: Int = 7, side: Bool = false) throws -> String {
        try line(["type": "assistant", "isSidechain": side, "timestamp": "2026-11-18T08:00:00.000Z",
                  "message": ["id": "msg_x", "model": model, "role": "assistant", "content": [["type": "text", "text": "ok"]],
                              "usage": ["input_tokens": input, "cache_creation_input_tokens": create, "cache_read_input_tokens": read, "output_tokens": output]]])
    }
    let user = try line(["type": "user", "message": ["role": "user", "content": "please check the usage numbers"]])
    let toolResult = try line(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": "\"usage\": {\"input_tokens\": 5}"]]]])
    // Claude Code's own status line for this shape: 1M window, used 5% → 95% left.
    var c = TranscriptProbe.context(agent: "claude", jsonl: try assistant("claude-opus-5-5", input: 2, create: 23_879, read: 29_279) + "\n" + user + "\n" + toolResult + "\n")
    try require(c?["used"] as? Int == 53_160 && c?["window"] as? Int == 1_000_000 && c?["left"] as? Int == 95 && c?["source"] as? String == "claude-estimate" && c?["compacted"] == nil,
                "最新 assistant 的 usage（不含输出），1M 窗口：\(c ?? [:])")
    // Haiku 4.5 (status line: 200k, used 22%): 78 left.
    c = TranscriptProbe.context(agent: "claude", jsonl: try assistant("claude-haiku-4-5-20251001", input: 10, create: 43_006, read: 0) + "\n")
    try require(c?["window"] as? Int == 200_000 && c?["left"] as? Int == 78, "Haiku 4.5 窗口 200k：\(c ?? [:])")
    // The newest record wins; sidechain, synthetic and zero-usage records are skipped.
    let older = try assistant("claude-fable-5-2", input: 1, create: 0, read: 400_000)
    let side = try assistant("claude-haiku-4-5", input: 9, create: 0, read: 0, side: true)
    let synthetic = try assistant("<synthetic>", input: 0, create: 0, read: 0)
    c = TranscriptProbe.context(agent: "claude", jsonl: [older, side, synthetic, user].joined(separator: "\n") + "\n")
    try require(c?["used"] as? Int == 400_001 && c?["left"] as? Int == 60, "跳过子代理与 synthetic：\(c ?? [:])")
    // Missing usage: no figure at all (the field is left out, the phone hides the meter).
    let noUsage = try line(["type": "assistant", "message": ["model": "claude-opus-5-5", "content": [["type": "text", "text": "hi"]]]])
    try require(TranscriptProbe.context(agent: "claude", jsonl: noUsage + "\n" + user + "\n") == nil, "没有 usage 时不给 context")
    try require(TranscriptProbe.context(agent: "claude", jsonl: "") == nil && TranscriptProbe.context(agent: "claude", jsonl: "not json\n{\"usage\":\n") == nil, "空记录或坏行不给 context")
    // Unknown model: the count only, no window, no percentage.
    c = TranscriptProbe.context(agent: "claude", jsonl: try assistant("some-proxy-model", input: 1_000, create: 0, read: 0) + "\n")
    try require(c?["used"] as? Int == 1_000 && c?["window"] == nil && c?["left"] == nil, "未知模型只给用量：\(c ?? [:])")
    // Compaction after the last call: `compacted`, no figure; a call after it brings a new one.
    let summary = try line(["type": "user", "isCompactSummary": true, "message": ["role": "user", "content": "This session is being continued…"]])
    let boundary = try line(["type": "system", "subtype": "compact_boundary", "content": "Conversation compacted", "compactMetadata": ["trigger": "manual", "preTokens": 180_000]])
    let big = try assistant("claude-opus-5-5", input: 1, create: 0, read: 180_000)
    for marker in [summary, boundary] {
        c = TranscriptProbe.context(agent: "claude", jsonl: big + "\n" + marker + "\n" + user + "\n")
        try require(c?["compacted"] as? Bool == true && c?["used"] == nil && c?["left"] == nil, "压缩后旧数字作废：\(c ?? [:])")
    }
    c = TranscriptProbe.context(agent: "claude", jsonl: [big, boundary, summary, try assistant("claude-opus-5-5", input: 3, create: 20_000, read: 10_000)].joined(separator: "\n") + "\n")
    try require(c?["used"] as? Int == 30_003 && c?["left"] as? Int == 97, "压缩后的新调用重新计数：\(c ?? [:])")
    // Window table.
    let windows: [(String, Int?)] = [("claude-opus-5-5", 1_000_000), ("claude-opus-5", 1_000_000), ("claude-sonnet-5-5", 1_000_000), ("claude-opus-4-6", 1_000_000),
        ("claude-sonnet-4-6", 1_000_000), ("claude-haiku-5-5", 1_000_000), ("claude-fable-5-2", 1_000_000), ("claude-mythos-5-1", 1_000_000),
        ("claude-sonnet-4-5-20250929", 200_000), ("claude-sonnet-4-5[1m]", 1_000_000), ("claude-opus-4-1-20250805", 200_000), ("claude-opus-4-20250514", 200_000),
        ("claude-3-5-sonnet-20241022", 200_000), ("us.anthropic.claude-opus-4-6-v1", 1_000_000), ("opus[1m]", 1_000_000), ("gpt-6", nil), ("", nil)]
    for (model, window) in windows { try require(TranscriptProbe.claudeWindow(model) == window, "窗口推算 \(model)：\(String(describing: TranscriptProbe.claudeWindow(model)))") }
    try require(TranscriptProbe.claudeWindow("claude-sonnet-4-5", used: 250_000) == 1_000_000 && TranscriptProbe.claudeWindow("claude-sonnet-4-5", used: 1_200_000) == nil,
                "已用超过推算窗口：改按 1M，超过 1M 不给窗口")
}

test("transcript context：0.16.6 Codex 的 token_count、窗口、压缩与空 info") {
    // Shapes measured with codex-cli 0.170.0 (synthetic numbers); its /status said
    // "97% left (25.4K used / 475K)" for total_tokens 25 376 of 475 000.
    func line(_ object: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
    func count(_ total: Int, window: Int? = 475_000) throws -> String {
        var info: [String: Any] = ["total_token_usage": ["input_tokens": total * 3, "total_tokens": total * 3],
                                   "last_token_usage": ["input_tokens": total - 5, "cached_input_tokens": 9_000, "output_tokens": 5, "reasoning_output_tokens": 0, "total_tokens": total],
                                   "last_usage_includes_reasoning": true]
        if let window { info["model_context_window"] = window }
        return try line(["timestamp": "2026-11-18T08:00:00.000Z", "type": "event_msg", "payload": ["type": "token_count", "info": info, "rate_limits": NSNull()]])
    }
    let message = try line(["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "token_count is a word here"]]]])
    var c = TranscriptProbe.context(agent: "codex", jsonl: try count(25_376) + "\n" + message + "\n")
    try require(c?["used"] as? Int == 25_376 && c?["window"] as? Int == 475_000 && c?["left"] as? Int == 97 && c?["source"] as? String == "codex",
                "与 Codex /status 一致：\(c ?? [:])")
    try require(TranscriptProbe.codexLeft(used: 0, window: 258_400) == 100 && TranscriptProbe.codexLeft(used: 300_000, window: 258_400) == 0
                && TranscriptProbe.codexLeft(used: 5_000, window: 10_000) == 0 && TranscriptProbe.codexLeft(used: 12_000, window: 272_000) == 100,
                "Codex 百分比的边界")
    // A count before the first model call has `info: null`: the one before it stands.
    let empty = try line(["type": "event_msg", "payload": ["type": "token_count", "info": NSNull()]])
    c = TranscriptProbe.context(agent: "codex", jsonl: try count(100_000) + "\n" + empty + "\n")
    try require(c?["used"] as? Int == 100_000, "info 为 null 的 token_count 不算：\(c ?? [:])")
    try require(TranscriptProbe.context(agent: "codex", jsonl: empty + "\n" + message + "\n") == nil, "只有空 info：不给 context")
    // No window in the event: the count only.
    c = TranscriptProbe.context(agent: "codex", jsonl: try count(40_000, window: nil) + "\n")
    try require(c?["used"] as? Int == 40_000 && c?["window"] == nil && c?["left"] == nil, "没有窗口只给用量：\(c ?? [:])")
    // Compaction resets; the count Codex writes after it (input 0, total = the new context) counts.
    let compacted = try line(["timestamp": "2026-11-18T08:01:00.000Z", "type": "compacted", "payload": ["message": "", "replacement_history": []]])
    c = TranscriptProbe.context(agent: "codex", jsonl: try count(243_787, window: 258_400) + "\n" + compacted + "\n")
    try require(c?["compacted"] as? Bool == true && c?["used"] == nil, "压缩后旧数字作废：\(c ?? [:])")
    c = TranscriptProbe.context(agent: "codex", jsonl: [try count(243_787, window: 258_400), compacted, try count(41_993, window: 258_400)].joined(separator: "\n") + "\n")
    try require(c?["used"] as? Int == 41_993 && c?["left"] as? Int == 88, "压缩后的新计数：\(c ?? [:])")
}

test("transcript context：0.16.6 整窗与增量回复都带 context，unchanged 不带") {
    let f = try Fixture(), sid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    let id = try transcriptFixture(f)
    let user = #"{"type":"user","message":{"content":"hello"}}"#
    func assistant(_ read: Int) -> String {
        #"{"type":"assistant","message":{"model":"claude-opus-5-5","content":[{"type":"text","text":"hi"}],"usage":{"input_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":\#(read),"output_tokens":3}}}"#
    }
    let path = try claudeFixture(f, session: sid, body: user + "\n")
    func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path)); try handle.seekToEnd(); try handle.write(contentsOf: Data((text + "\n").utf8)); try handle.close()
    }
    let first = try f.result(f.rpc("transcript", ["id": id, "detail": true]))
    try require(first["context"] == nil, "还没有 assistant 记录：不带 context")
    try append(assistant(299_999))
    let whole = try f.result(f.rpc("transcript", ["id": id, "detail": true]))
    let context = whole["context"] as? [String: Any]
    try require(context?["used"] as? Int == 300_000 && context?["window"] as? Int == 1_000_000 && context?["left"] as? Int == 70, "整窗带 context：\(whole["context"] ?? "")")
    try require(try f.result(f.rpc("transcript", ["id": id, "detail": true, "etag": whole["etag"]!]))["context"] == nil, "unchanged 不带 context（客户端保留）")
    try append(user)
    let quiet = try f.result(f.rpc("transcript", ["id": id, "detail": true, "since": whole["cursor"]!]))
    try require(quiet["delta"] as? Bool == true && quiet["context"] == nil, "新行里没有用量：增量不带 context")
    try append(assistant(899_999))
    let delta = try f.result(f.rpc("transcript", ["id": id, "since": quiet["cursor"]!]))
    try require(delta["delta"] as? Bool == true && (delta["context"] as? [String: Any])?["left"] as? Int == 10, "增量带新的 context：\(delta)")
    try append(#"{"type":"system","subtype":"compact_boundary","content":"Conversation compacted"}"#)
    let compacted = try f.result(f.rpc("transcript", ["id": id, "since": delta["cursor"]!]))
    try require((compacted["context"] as? [String: Any])?["compacted"] as? Bool == true, "压缩后增量带 compacted：\(compacted["context"] ?? "")")
    let features = try f.result(f.rpc("hello"))["features"] as? [String] ?? []
    try require(features.contains("transcript_context"), "hello 宣告 transcript_context")
}

test("transcript：Codex 文件描述符缓存随关闭/新记录切换") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let root = f.home + "/.codex/sessions"
    try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    func rollout(_ name: String, text: String) throws -> FileHandle {
        let path = root + "/rollout-" + name + ".jsonl"
        let row: [String: Any] = ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["text": text]]]]
        try (encoded(row) + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        return try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    }
    let first = try rollout("a", text: "first")
    let found = try f.result(f.rpc("transcript", ["id": id]))
    try require(found["agent"] as? String == "codex", "没有识别 Codex")
    try require(try f.result(f.rpc("transcript", ["id": id, "etag": found["etag"]!]))["unchanged"] as? Bool == true, "Codex 缓存不命中")
    try first.close()
    let second = try rollout("b", text: "second"); defer { try? second.close() }
    let changed = try f.result(f.rpc("transcript", ["id": id, "etag": found["etag"]!]))
    try require((changed["messages"] as? [[String: Any]])?.first?["text"] as? String == "second", "仍使用已关闭的 rollout")
}


/// A stand-in agent process (this executable, VIBETERM_TEST_HOLD) holding `file` open, with `environment`.
func holdingProcess(_ file: String, environment: [String: String]) throws -> Process {
    let child = Process(); child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.environment = environment.merging(["VIBETERM_TEST_HOLD": file]) { $1 }
    try child.run()
    return child
}

test("transcript：0.11.4 Codex 的 CODEX_HOME、Claude 的 CLAUDE_CONFIG_DIR 取自 agent 进程自己的环境") {
    // Codex: a rollout under CODEX_HOME (not ~/.codex), held open by a process started with it.
    do {
        let f = try Fixture(), id = try transcriptFixture(f, agent: "codex")
        let codexHome = f.root + "/codex home"
        try FileManager.default.createDirectory(atPath: codexHome + "/sessions/2026/10/28", withIntermediateDirectories: true)
        let rollout = codexHome + "/sessions/2026/10/28/rollout-2026-10-28T00-00-00-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee.jsonl"
        let row: [String: Any] = ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["text": "来自 CODEX_HOME"]]]]
        try (encoded(row) + "\n").write(toFile: rollout, atomically: true, encoding: .utf8)
        let child = try holdingProcess(rollout, environment: ["CODEX_HOME": codexHome])
        defer { child.terminate(); child.waitUntilExit() }
        var found: [String: Any] = [:]
        for _ in 0..<40 {
            found = try f.rpc("transcript", ["id": id])
            if found["ok"] as? Bool == true { break }
            usleep(100_000)
        }
        let result = try f.result(found)
        try require(result["agent"] as? String == "codex" && (result["messages"] as? [[String: Any]])?.first?["text"] as? String == "来自 CODEX_HOME",
                    "CODEX_HOME 下的 rollout：\(result)")
        let cache = try json(String(contentsOfFile: f.root + "/state/transcripts/" + id + ".json", encoding: .utf8))
        try require(cache["configDir"] as? String == codexHome, "缓存记下 agent 自己的目录：\(cache)")
        try require(try f.result(f.rpc("transcript", ["id": id, "etag": result["etag"]!]))["unchanged"] as? Bool == true, "缓存命中")
        // The model catalog comes from that folder too.
        let catalog: [String: Any] = ["models": [["slug": "gpt-6-astra", "display_name": "GPT-6-Astra", "visibility": "list", "priority": 1]]]
        try JSONSerialization.data(withJSONObject: catalog).write(to: URL(fileURLWithPath: codexHome + "/models_cache.json"))
        let models = try f.result(f.rpc("models", ["id": id]))
        try require(models["source"] as? String == "catalog" && (models["models"] as? [[String: Any]])?.first?["id"] as? String == "gpt-6-astra", "CODEX_HOME 的模型目录：\(models)")
    }
    // Claude: its status file and transcript under CLAUDE_CONFIG_DIR.
    do {
        let f = try Fixture(), id = try transcriptFixture(f)
        let config = f.root + "/claude config", sid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeee1"
        try FileManager.default.createDirectory(atPath: config + "/sessions", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: config + "/projects/-fixture", withIntermediateDirectories: true)
        try (#"{"type":"user","message":{"content":"来自 CLAUDE_CONFIG_DIR"}}"# + "\n").write(toFile: config + "/projects/-fixture/\(sid).jsonl", atomically: true, encoding: .utf8)
        let child = try holdingProcess("/dev/null", environment: ["CLAUDE_CONFIG_DIR": config])
        defer { child.terminate(); child.waitUntilExit() }
        try encoded(["sessionId": sid]).write(toFile: config + "/sessions/\(child.processIdentifier).json", atomically: true, encoding: .utf8)
        var found: [String: Any] = [:]
        for _ in 0..<40 {
            found = try f.rpc("transcript", ["id": id])
            if found["ok"] as? Bool == true { break }
            usleep(100_000)
        }
        let result = try f.result(found)
        try require(result["agent"] as? String == "claude" && (result["messages"] as? [[String: Any]])?.first?["text"] as? String == "来自 CLAUDE_CONFIG_DIR",
                    "CLAUDE_CONFIG_DIR 下的记录：\(result)")
    }
}

test("models：0.11.4 Codex 的「本会话用过」取自 rollout 尾部的 turn_context（最新在前、去重、名称取目录）") {
    let f = try Fixture(), id = try transcriptFixture(f, agent: "codex")
    try FileManager.default.createDirectory(atPath: f.home + "/.codex/sessions", withIntermediateDirectories: true)
    let cache: [String: Any] = ["models": [["slug": "gpt-6-astra", "display_name": "GPT-6-Astra", "visibility": "list", "priority": 1]]]
    try JSONSerialization.data(withJSONObject: cache).write(to: URL(fileURLWithPath: f.home + "/.codex/models_cache.json"))
    let records: [[String: Any]] = [
        ["type": "turn_context", "payload": ["model": "gpt-6-luna", "effort": "low"]],
        ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["text": "{\"type\":\"turn_context\",\"payload\":{\"model\":\"fake-in-text\"}}"]]]],
        ["type": "turn_context", "payload": ["model": "gpt-6-astra", "effort": "high"]],
        ["type": "turn_context", "payload": ["model": "bad model!"]],
        ["type": "turn_context", "payload": ["model": "gpt-6-luna", "effort": "medium"]],
    ]
    let path = f.home + "/.codex/sessions/rollout-seen.jsonl"
    try (try records.map(encoded).joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path)); defer { try? handle.close() }
    let r = try f.result(f.rpc("models", ["id": id]))
    let seen = (r["seen"] as? [[String: Any]])?.map { "\($0["id"] as? String ?? "")=\($0["name"] as? String ?? "")" } ?? []
    try require(r["agent"] as? String == "codex" && seen == ["gpt-6-luna=gpt-6-luna", "gpt-6-astra=GPT-6-Astra"], "Codex 本会话用过：\(seen)")
}

test("transcript：0.11.4 Codex 的 update_plan 是待办卡片（与 TodoWrite 同形）；compacted 记录是压缩提示") {
    // Shapes measured with codex-cli 0.163 (synthetic content).
    let plan = #"{"explanation":"synthetic plan","plan":[{"step":"Alpha step","status":"completed"},{"step":"Beta step","status":"in_progress"},{"step":"Gamma step","status":"pending"}]}"#
    let records: [[String: Any]] = [
        ["timestamp": "2026-10-28T02:31:39.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "make a plan"]]]],
        ["timestamp": "2026-10-28T02:31:39.345Z", "type": "response_item", "payload": ["type": "function_call", "id": "fc_7", "name": "update_plan", "arguments": plan, "call_id": "call_7"]],
        ["timestamp": "2026-10-28T02:31:39.366Z", "type": "response_item", "payload": ["type": "function_call_output", "call_id": "call_7", "output": "Plan updated"]],
        ["timestamp": "2026-10-28T02:31:40.000Z", "type": "response_item", "payload": ["type": "function_call", "name": "update_plan", "arguments": "not json", "call_id": "call_8"]],
        ["timestamp": "2026-10-28T02:32:00.000Z", "type": "compacted", "payload": ["message": "", "replacement_history": [["type": "message", "role": "user", "content": [["type": "input_text", "text": "替换历史不显示"]]]]]],
        ["timestamp": "2026-10-28T02:32:01.000Z", "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "继续"]]]],
    ]
    let jsonl = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
    let detail = TranscriptProbe.parse(agent: "codex", jsonl: jsonl, detail: true)
    try require(detail.map { $0["role"] as? String ?? "" } == ["user", "todos", "result", "tool", "note", "assistant"], "角色序列：\(detail.map { $0["role"] as? String ?? "" })")
    try require(detail[1]["text"] as? String == "☑ Alpha step\n▶ Beta step\n☐ Gamma step" && detail[1]["tool"] as? String == "update_plan" && detail[1]["call"] as? String == "call_7",
                "update_plan 与 TodoWrite 同形：\(detail[1])")
    try require(detail[3]["tool"] as? String == "update_plan", "不是计划的参数仍是普通工具行：\(detail[3])")
    try require(detail[4]["text"] as? String == "对话已压缩（上文仍可查看）" && detail[4]["time"] as? String == "2026-10-28T02:32:00.000Z", "压缩提示：\(detail[4])")
    let plain = TranscriptProbe.parse(agent: "codex", jsonl: jsonl)
    try require(plain.map { $0["role"] as? String ?? "" } == ["user", "tool", "tool", "note", "assistant"] && plain[3]["text"] as? String == "对话已压缩（上文仍可查看）",
                "不带 detail：工具行照旧，压缩提示同样出现：\(plain.map { $0["role"] as? String ?? "" })")
}

test("transcript：0.16.2 Codex 0.166 的中断记录、网页搜索与它自己注入的标签") {
    // Shapes measured with codex-cli 0.166 (synthetic content): Esc writes `turn_aborted`
    // (reason "interrupted"); `web_search_call` has no output record; user messages Codex wraps
    // in snake_case tags (`<external_codex_apps_open_page …>`, `<skill>`) are not the user's.
    let records: [[String: Any]] = [
        ["timestamp": "2026-11-03T04:00:00.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<external_codex_apps_open_page app=\"x\">\nhidden\n</external_codex_apps_open_page>"]]]],
        ["timestamp": "2026-11-03T04:00:00.100Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<skill>\nhidden too\n</skill>"]]]],
        ["timestamp": "2026-11-03T04:00:01.000Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<div>shown</div> and count to 20"]]]],
        ["timestamp": "2026-11-03T04:00:02.000Z", "type": "response_item", "payload": ["type": "web_search_call", "id": "ws_1", "status": "completed", "action": ["type": "search", "query": "codex hooks trust"]]],
        ["timestamp": "2026-11-03T04:00:03.000Z", "type": "response_item", "payload": ["type": "custom_tool_call", "name": "exec", "input": "text(await tools.exec_command({cmd:\"seq 20\"}))", "call_id": "call_1"]],
        ["timestamp": "2026-11-03T04:00:04.000Z", "type": "event_msg", "payload": ["type": "turn_aborted", "turn_id": "t1", "reason": "interrupted"]],
        ["timestamp": "2026-11-03T04:00:05.000Z", "type": "event_msg", "payload": ["type": "turn_aborted", "turn_id": "t2", "reason": "replaced"]],
        ["timestamp": "2026-11-03T04:00:06.000Z", "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "stopped"]]]],
    ]
    let jsonl = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
    let detail = TranscriptProbe.parse(agent: "codex", jsonl: jsonl, detail: true)
    try require(detail.map { $0["role"] as? String ?? "" } == ["user", "tool", "tool", "note", "assistant"], "角色序列：\(detail.map { $0["role"] as? String ?? "" })")
    try require(detail[0]["text"] as? String == "<div>shown</div> and count to 20", "只有真正的用户消息显示：\(detail[0])")
    try require(detail[1]["text"] as? String == "搜索：codex hooks trust" && detail[1]["tool"] as? String == "web_search" && detail[1]["call"] == nil, "网页搜索一行，没有 call（不会成为待完成的步骤）：\(detail[1])")
    try require(detail[2]["text"] as? String == "shell：seq 20" && detail[2]["call"] as? String == "call_1", "exec 的命令：\(detail[2])")
    try require(detail[3]["text"] as? String == "已中断（Esc）" && detail[3]["time"] as? String == "2026-11-03T04:00:04.000Z", "只有 interrupted 的 turn_aborted 成为提示：\(detail[3])")
    let plain = TranscriptProbe.parse(agent: "codex", jsonl: jsonl)
    try require(plain.map { $0["role"] as? String ?? "" } == ["user", "tool", "tool", "note", "assistant"] && plain[1]["tool"] == nil, "不带 detail：同样的序列：\(plain.map { $0["role"] as? String ?? "" })")
}

test("list 的等待核对：Codex 0.166 的脚注（hooks 审核、选择器、推理档、登录页）算对话框，它的状态行不算") {
    let dialog = "  Hooks need review\n  6 hooks are new or changed.\n\n› 1. Review hooks\n  2. Trust all and continue\n  3. Continue without trusting (hooks won't run)\n\n  enter confirm · esc skip\n"
    try require(ScreenProbe.choiceFooterVisible(dialog), "Hooks need review")
    try require(ScreenProbe.choiceFooterVisible("  Select Model and Effort\n\n  1. GPT-6.1-Sol\n› 2. GPT-6-Astra (current)\n\n  enter select · esc back\n"), "/model")
    try require(ScreenProbe.choiceFooterVisible("  Select Reasoning Level for GPT-6-Astra\n\n› 1. Low\n  2. Medium (default)\n\n  enter default · s session · esc back\n"), "推理档")
    try require(ScreenProbe.choiceFooterVisible("  Choose how you want to use Codex.\n\n› 1. Sign in with ChatGPT\n  2. Sign in with Device Code\n\n  Press enter to continue\n"), "登录页")
    try require(ScreenProbe.choiceFooterVisible("  Update Model Permissions\n\n  1. Ask for approval\n› 3. Full Access (current)\n\n  enter select ·\n  esc back\n"), "窄屏折行的脚注")
    try require(!ScreenProbe.choiceFooterVisible("› 1. Sign in\n\n  GPT-6-Astra high Fast · /tmp  ⚠ 2 warnings · f2 to view\n"), "composer 的状态行不是脚注")
    try require(!ScreenProbe.choiceFooterVisible("› 1. Sign in\n\n  tab to queue message                100% context left\n"), "输入中的状态行不是脚注")
    try require(!ScreenProbe.choiceFooterVisible("• Working (9s • esc to interrupt)\n› Ask Codex to do anything\n  enter select · esc back\n"), "没有带光标的选项行就不是对话框")
}

test("list 的等待核对（构建 104）：Claude Code 2.1.3xx 的「Tab to amend · Esc to cancel」与各种折行、组合；打的字冒充不了") {
    // The real screen (android/core/src/test/resources/alert-screen-claude-bash-2.1.txt, Claude Code 2.1).
    let real = """
     Bash command
     Create empty file b.txt
    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
     touch /tmp/kt-android-test/b.txt
    ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
     Do you want to proceed?
     ❯ 1. Yes
       2. Yes, and always allow access to
          /tmp/kt-android-test from this project
       3. Yes, and switch to auto mode · auto mode
          handles these prompts for you
       4. No

     Tab to amend · Esc to cancel

    """
    try require(ScreenProbe.choiceFooterVisible(real), "Claude Code 2.1 的真实屏幕（反序脚注）")
    let head = " Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n"
    for footer in [" Esc to cancel · Tab to amend", " Tab to amend · Esc to cancel", " Tab to amend ·\n Esc to cancel",
                   " Tab to\n amend · Esc to cancel", " Tab to amend · ctrl+g to edit in vim · Esc to cancel",
                   " Enter to confirm · Tab to amend · Esc to cancel", " TAB TO AMEND • ESC TO CANCEL"] {
        try require(ScreenProbe.choiceFooterVisible(head + footer + "\n"), "脚注：\(footer)")
    }
    for footer in [" Tab to amend", " Tab to amend · ↑/↓ to navigate", " Tab to amend · Esc to cancel · rm -rf /tmp/x",
                   " Tab to amend · Esc to", " Tab to amend · · Esc to cancel"] {
        try require(!ScreenProbe.choiceFooterVisible(head + footer + "\n"), "不算脚注：\(footer)")
    }
    // Typed into Claude Code's input box: its border and status line sit below the text.
    let typed = "❯ 1. Yes\n\n╭──────────────────────────────╮\n│ > Tab to amend · Esc to cancel │\n╰──────────────────────────────╯\n  ? for shortcuts\n"
    try require(!ScreenProbe.choiceFooterVisible(typed), "输入框里打的字")
    try require(!ScreenProbe.choiceFooterVisible("> Tab to amend · Esc to cancel\n"), "没有带光标的选项行")
    try require(!ScreenProbe.choiceFooterVisible(head + " Tab to amend · Esc to cancel\n  ⏵⏵ auto mode on (shift+tab to cycle)\n"), "脚注之下还有别的行")
}

test("状态：缺失主文件+坏备份拒绝重置；未知 schema 不覆盖好备份；repair 校验一致") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let path = f.root + "/state/sessions.json", bak = path + ".bak"
    let original = try Data(contentsOf: URL(fileURLWithPath: path))
    try original.write(to: URL(fileURLWithPath: bak))
    var invalid = try json(String(decoding: original, as: UTF8.self)); invalid["schema"] = 2
    try encoded(invalid).write(toFile: path, atomically: true, encoding: .utf8)
    let newer = try Data(contentsOf: URL(fileURLWithPath: path))
    // A newer helper's state is read-only (M4): the change is refused, neither file is touched.
    try require(f.error(try f.rpc("rename", ["id": "11111111-2222-4333-8444-555555555555", "title": "fixed"])) == "state_newer", "较新格式被改写")
    try require(try Data(contentsOf: URL(fileURLWithPath: bak)) == original, "未知 schema 覆盖了好备份")
    try require(try Data(contentsOf: URL(fileURLWithPath: path)) == newer, "未知 schema 被旧格式覆盖")
    try FileManager.default.removeItem(atPath: path)
    try "broken".write(toFile: bak, atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("list")) == "state_corrupt", "坏备份自动重置了编号")
    try require(!FileManager.default.fileExists(atPath: path), "自动写了新状态")
    try require(try run(f.host, ["repair"], env: f.env).code != 0, "repair 忽略坏备份")
    try original.write(to: URL(fileURLWithPath: bak))
    try require(try run(f.host, ["repair"], env: f.env).code == 0, "repair 未恢复缺失的主文件")
    try require(try Data(contentsOf: URL(fileURLWithPath: path)) == original, "repair 丢失编号")
    var duplicate = try json(String(decoding: original, as: UTF8.self)); duplicate["next_number"] = 1
    try encoded(duplicate).write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.removeItem(atPath: bak)
    try require(f.error(try f.rpc("list")) == "state_corrupt", "编号回退状态被接受")
}

test("状态：锁等待有界，超时不改元数据") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let path = f.root + "/state/sessions.json", before = try Data(contentsOf: URL(fileURLWithPath: path))
    let fd = open(f.root + "/state/state.lock", O_CREAT | O_RDWR, 0o600)
    try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "无法持有测试锁")
    defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
    let start = ProcessInfo.processInfo.systemUptime
    try require(f.error(try f.rpc("list")) == "lock_timeout", "锁冲突未报超时")
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    try require(elapsed >= 4.9 && elapsed < 8, "锁等待不是 5 秒上限：\(elapsed)")
    try require(try Data(contentsOf: URL(fileURLWithPath: path)) == before, "锁超时改了状态")
}

test("状态：清理过期和坏日期幂等记录，保留新记录") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let path = f.root + "/state/sessions.json"
    var store = try json(String(contentsOfFile: path, encoding: .utf8))
    var requests: [String: Any] = [:]
    for index in 0..<1000 { requests["old-\(index)"] = ["session_id": id, "at": "2000-01-01T00:00:00Z"] }
    requests["bad"] = ["session_id": id, "at": "invalid"]
    requests["current"] = ["session_id": id, "at": ISO8601DateFormatter().string(from: Date())]
    store["requests"] = requests
    try encoded(store).write(toFile: path, atomically: true, encoding: .utf8)
    let replay = try f.result(f.rpc("create", ["agent": "claude", "cwd": f.home], id: "current"))
    try require(replay["replayed"] as? Bool == true, "幂等记录未重放")
    let after = try json(String(contentsOfFile: path, encoding: .utf8))["requests"] as? [String: Any]
    try require(after?.count == 1 && after?["current"] != nil, "幂等表清理错误")
}

test("tmux：list 复用一次探测，故障时不允许 stop/close/卸载误删会话") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, calls = f.root + "/calls"
    let normal = try String(contentsOfFile: stub, encoding: .utf8)
    try (normal + "printf '%s\\n' \"$*\" >> '" + calls + "'\n").write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    _ = try f.result(f.rpc("list"))
    let arguments = try String(contentsOfFile: calls, encoding: .utf8)
    try require(arguments.split(separator: "\n").count == 1, "list 重复启动 tmux 探测")
    try require(arguments.contains("#{pane_id}") && arguments.contains("#{q:session_name}") && !arguments.contains("pane_current_command"), "仍解析未转义的自由文本字段")
    let statePath = f.root + "/state/sessions.json"
    let stateBefore = try String(contentsOfFile: statePath, encoding: .utf8)
    var pending = try json(stateBefore), records = pending["sessions"] as! [[String: Any]]
    records[0]["pane_pid"] = 0; records[0]["tmux_server_pid"] = 0; records[0]["tmux_session_created"] = 0
    pending["sessions"] = records
    try encoded(pending).write(toFile: statePath, atomically: true, encoding: .utf8)
    try require(try run(f.host, ["uninstall-check"], env: f.env).code == 3, "pending create 的 live pane 未阻止卸载")
    try require(try run(f.host, ["stop-server"], env: f.env).code != 0, "pending create 的 live pane 未阻止 stop")
    try stateBefore.write(toFile: statePath, atomically: true, encoding: .utf8)
    try "#!/bin/sh\necho 'error connecting (Permission denied)' >&2\nexit 1\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    try require(f.error(try f.rpc("list")) == "tmux_failed", "探测故障被报告为 gone")
    try require(try run(f.host, ["uninstall-check"], env: f.env).code != 0, "故障允许卸载")
    try require(try run(f.host, ["stop-server"], env: f.env).code != 0, "故障允许 stop-server")
    try require(f.error(try f.rpc("close", ["id": id, "confirm_number": 1])) == "tmux_failed", "故障允许 close")
    let store = try json(String(contentsOfFile: f.root + "/state/sessions.json", encoding: .utf8))
    try require((store["sessions"] as? [Any])?.count == 1, "故障丢了会话记录")
    try FileManager.default.removeItem(atPath: f.socket)
    let missing = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]]
    try require(missing?.first?["state"] as? String == "gone", "无 server 时 list 不正常")
}


test("tmux 报错只按行首判断：socket 路径里的字样不算「会话不存在」") {
    // tmux prints the socket path inside its errors ("error connecting to <path> (<reason>)").
    // A path that happens to contain "no sessions" / "can't find session" must not turn a
    // permission error into "gone" and let close drop a record. Pane PID: none, so close
    // never sweeps this test runner's own session.
    let f = try Fixture(), id = try transcriptFixture(f, pid: 999_999)
    let dir = f.root + "/no sessions can't find session no current target"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let socket = dir + "/s"
    try "stub".write(toFile: socket, atomically: true, encoding: .utf8)
    f.env["VIBETERM_TMUX_SOCKET"] = socket
    let stub = f.env["VIBETERM_TMUX_BIN"]!, reply = f.root + "/reply"
    try "#!/bin/sh\ncat '\(reply)' >&2\nexit 1\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    let records = { () throws -> Int in
        (try json(String(contentsOfFile: f.root + "/state/sessions.json", encoding: .utf8))["sessions"] as? [Any])?.count ?? -1
    }
    try "error connecting to \(socket) (Permission denied)\n".write(toFile: reply, atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("list")) == "tmux_failed", "路径里的字样让 list 把故障当成空 server")
    try require(f.error(try f.rpc("close", ["id": id, "confirm_number": 1])) == "tmux_failed", "路径里的字样让 close 接受了故障")
    try require(try records() == 1, "故障丢了会话记录")
    // Real tmux wording at the start of a line still counts, whatever the path contains.
    try "no server running on \(socket)\n".write(toFile: reply, atomically: true, encoding: .utf8)
    try require((try f.result(f.rpc("list"))["sessions"] as? [[String: Any]])?.first?["state"] as? String == "gone", "无 server 时 list 不正常")
    try "can't find session: vt-11111111222243338444555555555555\n".write(toFile: reply, atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("list")) == "tmux_failed", "list-panes 的 can't find session 不是空 server")
    try require((try f.result(f.rpc("close", ["id": id, "confirm_number": 1])))["closed"] as? Bool == true, "会话不存在时 close 被拒")
    try require(try records() == 0, "close 后记录仍在")
}


test("Tmux.Budget：close 的三步（list-panes、has-session、kill-session）各用完配额，总时长 ≤ 7 s") {
    // R3 review L5: each call gets what is left of the 5 s, at least 1 s; three calls that each
    // run to their timeout add up to 5 + 1 + 1 s, never three full 5 s timeouts.
    let budget = TmuxBudget(TmuxBudget.lockedTimeout, now: 100)
    var now: TimeInterval = 100
    var steps: [TimeInterval] = []
    for _ in 0..<3 { let t = budget.next(now: now); steps.append(t); now += t }
    try require(now - 100 <= 7 && steps == [5, 1, 1], "三步各用完配额：\(steps)，共 \(now - 100) s")
    // A first call that returns at once leaves the rest to the next ones; the floor still holds.
    let quick = TmuxBudget(TmuxBudget.lockedTimeout, now: 0)
    try require(quick.next(now: 0.5) == 4.5 && quick.next(now: 4.8, floor: 1) == 1 && quick.next(now: 9) == 1, "剩余配额与下限")
}

test("close：tmux 卡住时 5 秒内拒绝并保留记录，不占状态锁 30 秒（三次 tmux 调用共用 5 秒）") {
    let f = try Fixture(), id = try transcriptFixture(f, pid: 999_999)
    let stub = f.env["VIBETERM_TMUX_BIN"]!
    let records = { () throws -> Int in
        (try json(String(contentsOfFile: f.root + "/state/sessions.json", encoding: .utf8))["sessions"] as? [Any])?.count ?? -1
    }
    // "*": tmux answers nothing at all. Before 0.11.3 each call had its own 5 s (list-panes, then
    // has-session: 10 s); now one budget covers them and a list-panes timeout refuses at once.
    for (hung, pattern) in [("has-session", "*has-session*"), ("kill-session", "*kill-session*"), ("整个 tmux", "*")] {
        try """
        #!/bin/sh
        case "$*" in
          \(pattern)) exec /bin/sleep 40 ;;
          *has-session*) exit 0 ;;
          *) echo 'error connecting (Permission denied)' >&2; exit 1 ;;
        esac
        """.write(toFile: stub, atomically: true, encoding: .utf8)
        _ = chmod(stub, 0o755)
        let start = Date()
        let response = try f.rpc("close", ["id": id, "confirm_number": 1])
        try require(f.error(response) == "tmux_failed", "\(hung) 卡住时 close 未拒绝")
        let elapsed = Date().timeIntervalSince(start)
        try require(elapsed < 8, "\(hung) 卡住时 close 占锁 \(elapsed) s")
        try require(try records() == 1, "\(hung) 卡住时丢了会话记录")
        // E-6 (0.16.1): a timeout says so in `detail` (the message is unchanged), so the phone can
        // retry instead of sending the user to doctor.
        try require((response["error"] as? [String: Any])?["detail"] as? String == "timeout", "\(hung) 卡住时 detail 不是 timeout：\(response)")
    }
    // tmux answering with an error (not a timeout) carries no detail.
    try "#!/bin/sh\necho 'error connecting (Permission denied)' >&2\nexit 1\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    let refused = try f.rpc("close", ["id": id, "confirm_number": 1])
    try require(f.error(refused) == "tmux_failed" && (refused["error"] as? [String: Any])?["detail"] == nil, "tmux 报错时不应带 timeout：\(refused)")
}


test("安装：自定义标签的已有配对升级不提示重新 pair；强制保留不终止空 server") {
    let f = try Fixture()
    let install = repoRoot() + "/scripts/install.sh", uninstall = repoRoot() + "/scripts/uninstall.sh"
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz"
    let first = try run("/bin/sh", [install, "--prefix-home", f.home], env: f.env)
    try require(first.code == 0, "安装失败：\(first.out)\(first.err)")
    try require(try run(f.host, ["authorize", key, "--label", "my-phone"], env: f.env).code == 0, "授权失败")
    let upgraded = try run("/bin/sh", [install, "--prefix-home", f.home], env: f.env)
    try require(upgraded.code == 0 && upgraded.out.contains("现有手机配对已保留") && !upgraded.out.contains(" pair"), "升级仍提示配对")
    _ = try transcriptFixture(f)
    let statePath = f.root + "/state/sessions.json"
    var state = try json(String(contentsOfFile: statePath, encoding: .utf8)); state["sessions"] = []
    try encoded(state).write(toFile: statePath, atomically: true, encoding: .utf8)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, marker = f.root + "/killed"
    let original = try String(contentsOfFile: stub, encoding: .utf8)
    try (original + "case \"$*\" in *kill-server*) touch '" + marker + "';; esac\n").write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    let removed = try run("/bin/sh", [uninstall, "--prefix-home", f.home, "--force-keep-sessions"], env: f.env)
    try require(removed.code == 0 && !FileManager.default.fileExists(atPath: marker), "force-keep-sessions 仍终止了 server")
}

test("本地 CLI：doctor 包装透传参数、无参数命令拒绝多余输入、close 接受无补零编号") {
    let f = try Fixture()
    let bin = f.home + "/.local/bin/vibeterm"
    try FileManager.default.createDirectory(atPath: (bin as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try "#!/bin/sh\nprintf '%s\\n' \"$@\"\n".write(toFile: bin, atomically: true, encoding: .utf8)
    _ = chmod(bin, 0o755)
    let doctor = try run("/bin/sh", [repoRoot() + "/scripts/doctor.sh", "--port", "2222"], env: f.env)
    try require(doctor.out == "doctor\n--port\n2222\n", "doctor 参数被丢弃")
    for action in ["list", "version", "repair", "fingerprint", "inbox", "uninstall-check"] {
        try require(try run(f.host, [action, "unexpected"], env: f.env).code == 2, "\(action) 忽略多余参数")
    }
    _ = try transcriptFixture(f)
    let cancelled = try run(f.host, ["close", "1"], env: f.env, input: "2\n")
    try require(cancelled.code == 2, "错误确认编号被接受")
    let closed = try run(f.host, ["close", "1"], env: f.env, input: "1\n")
    try require(closed.code == 0 && closed.out.contains("已结束 01"), "无补零确认未接受")
}


test("hello：两个 agent 共用一次登录 shell 初始化") {
    let f = try Fixture(), bin = f.home + "/agent-bin", calls = f.root + "/shell-calls"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    for agent in ["claude", "codex"] { try FileManager.default.createSymbolicLink(atPath: bin + "/" + agent, withDestinationPath: "/usr/bin/true") }
    let shell = getpwuid(getuid())?.pointee.pw_shell.flatMap { String(cString: $0) } ?? "/bin/zsh"
    let profile = shell.hasSuffix("/bash") ? ".bash_profile" : ".zprofile"
    try "export PATH='\(bin):/usr/bin:/bin'\nprintf 'called\\n' >> '\(calls)'\n".write(toFile: f.home + "/" + profile, atomically: true, encoding: .utf8)
    let agents = try f.result(f.rpc("hello"))["agents"] as? [String: [String: Any]] ?? [:]
    try require(agents["claude"]?["via"] as? String == "login" && agents["codex"]?["via"] as? String == "login", "agent 发现结果错误")
    try require(try String(contentsOfFile: calls, encoding: .utf8) == "called\n", "hello 重复初始化登录 shell")
}

test("E-3：只装一个 agent 的 Mac：「未找到」也缓存 60 s，连续两次 hello 只跑 2 个 shell 而不是 4 个") {
    let f = try Fixture(), bin = f.home + "/agent-bin", calls = f.root + "/shell-calls"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: bin + "/claude", withDestinationPath: "/usr/bin/true")
    let shell = getpwuid(getuid())?.pointee.pw_shell.flatMap { String(cString: $0) } ?? "/bin/zsh"
    let profile = shell.hasSuffix("/bash") ? ".bash_profile" : ".zprofile"
    try "export PATH='\(bin):/usr/bin:/bin'\nprintf 'called\\n' >> '\(calls)'\n".write(toFile: f.home + "/" + profile, atomically: true, encoding: .utf8)
    func shells() -> Int { ((try? String(contentsOfFile: calls, encoding: .utf8)) ?? "").split(separator: "\n").count }
    func hello() throws -> (claude: Bool, codex: Bool) {
        let agents = try f.result(f.rpc("hello"))["agents"] as? [String: [String: Any]] ?? [:]
        return (agents["claude"]?["found"] as? Bool == true, agents["codex"]?["found"] as? Bool == true)
    }
    // The first hello: the login shell, then the interactive one for the agent still missing.
    try require(try hello() == (true, false), "agent 发现结果错误")
    try require(shells() == 2, "第一次 hello 应各跑一次登录与交互 shell：\(shells())")
    // The second: the cache answers for both, the missing one included (0.12.0 probed again).
    try require(try hello() == (true, false), "缓存的结果错误")
    try require(shells() == 2, "第二次 hello 重跑了 shell：\(shells())")
    let cachePath = f.root + "/state/agents.json"
    var cache = try json(String(contentsOfFile: cachePath, encoding: .utf8))
    let until = cache["missing_until"] as? Double ?? 0
    try require(until - Date().timeIntervalSince1970 > 30 && until - Date().timeIntervalSince1970 <= 60, "missing_until 不在 60 s 内：\(cache)")
    // Once "not found" has expired the agents are probed again (the found one is still valid).
    cache["missing_until"] = Date().timeIntervalSince1970 - 1
    try encoded(cache).write(toFile: cachePath, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(atPath: bin + "/codex", withDestinationPath: "/usr/bin/true")
    try require(try hello() == (true, true), "过期后没有重新探测")
    try require(shells() == 3, "过期后应只多跑一次登录 shell：\(shells())")
    // agy is not installed here: a missing agy alone (0.18.1) writes no `missing_until`, so the
    // next hellos keep the 10-minute cache instead of probing the shells every minute.
    try require(try json(String(contentsOfFile: cachePath, encoding: .utf8))["missing_until"] == nil, "只缺 agy 时不应写 missing_until")
    _ = try hello()
    try require(shells() == 3, "只缺 agy 时 hello 又跑了 shell：\(shells())")
}

test("E-1：rename 的 list-panes 在状态锁外：tmux 慢时并发 list 不等状态锁") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, slow = f.root + "/slow"
    let name = "vt-11111111222243338444555555555555"
    // The first tmux call after the marker appears takes 3 s (and removes the marker): that is
    // rename's list-panes, which used to run under the state lock. 3 s, not 4: the helper gives
    // list-panes 5 s, and on a loaded Mac the stub's own start-up ate the 1 s margin (build 60's
    // regression run: rename itself timed out, tmux_failed/timeout); list must still answer in
    // under 2 s while rename sleeps.
    try """
    #!/bin/sh
    if [ -f '\(slow)' ]; then rm -f '\(slow)'; sleep 3; fi
    printf '123\\t\(name)\\t123\\t\(getpid())\\t0\\t0\\t%%0\\t0\\t120x40\\n'
    """.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    try "".write(toFile: slow, atomically: true, encoding: .utf8)
    let p = Process(), stdin = Pipe(), stdout = Pipe()
    p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["rpc"]; p.environment = f.env
    p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
    try p.run()
    stdin.fileHandleForWriting.write(Data(try encoded(["v": 1, "op": "rename", "params": ["id": id, "title": "renamed"]]).utf8))
    try stdin.fileHandleForWriting.close()
    for _ in 0..<100 where FileManager.default.fileExists(atPath: slow) { usleep(50_000) }
    try require(!FileManager.default.fileExists(atPath: slow), "rename 没有进入 list-panes")
    let began = Date()
    let list = try f.rpc("list")
    let elapsed = Date().timeIntervalSince(began)
    try require(list["ok"] as? Bool == true, "rename 进行中 list 失败：\(list)")
    try require(elapsed < 2, "list 等了 \(elapsed) s（状态锁被 rename 的 list-panes 占着）")
    try require(((try f.result(list))["sessions"] as? [[String: Any]])?.first?["title"] as? String == "renamed", "list 没有看到新标题（标题应在锁内先写入）")
    let renamed = try f.result(try json(String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)))
    p.waitUntilExit()
    try require(renamed["title"] as? String == "renamed" && renamed["state"] as? String == "running", "rename 结果错误：\(renamed)")
}

test("E-4：rpc 读请求有期限：半截请求、管道保持打开时在期限内回 bad_request（detail timeout）；完整请求照旧") {
    let f = try Fixture()
    f.env["VIBETERM_TEST_RPC_READ_SECONDS"] = "1"
    let p = Process(), stdin = Pipe(), stdout = Pipe()
    p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["rpc"]; p.environment = f.env
    p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
    let started = Date()
    try p.run()
    stdin.fileHandleForWriting.write(Data(#"{"v":1,"op":"hel"#.utf8))   // never finished, never closed
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let elapsed = Date().timeIntervalSince(started)
    let response = try json(String(decoding: output, as: UTF8.self))
    try require(f.error(response) == "bad_request" && (response["error"] as? [String: Any])?["detail"] as? String == "timeout", "半截请求没有按期限拒绝：\(response)")
    try require(elapsed >= 1 && elapsed < 5, "期限 1 s 却等了 \(elapsed) s")
    try? stdin.fileHandleForWriting.close()
    // A request that arrives whole in several pieces, then EOF: answered as before.
    let slow = Process(), slowIn = Pipe(), slowOut = Pipe()
    slow.executableURL = URL(fileURLWithPath: f.host); slow.arguments = ["rpc"]; slow.environment = f.env
    slow.standardInput = slowIn; slow.standardOutput = slowOut; slow.standardError = FileHandle.nullDevice
    try slow.run()
    slowIn.fileHandleForWriting.write(Data(#"{"v":1,"#.utf8)); usleep(200_000)
    slowIn.fileHandleForWriting.write(Data(#""op":"hello"}"#.utf8)); try slowIn.fileHandleForWriting.close()
    let hello = try json(String(decoding: slowOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    slow.waitUntilExit()
    try require((try f.result(hello))["protocol"] as? Int == 1, "分段到达的完整请求失败：\(hello)")
    try require(f.error(try f.raw("")) == "bad_request", "空请求不再拒绝")
}

test("D-6：听写上下文的记录窗口：首窗凑够一半（400 字）即停；默认只有 256 KiB 与 1 MiB 两窗，不再读 4 MiB") {
    let f = try Fixture(), dir = f.root + "/transcripts"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    func record(_ role: String, _ text: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["type": role, "message": ["role": role, "content": [["type": "text", "text": text]]]]), as: UTF8.self)
    }
    // ~4 KiB records without conversation text, as Claude Code's own request logs are.
    let filler = String(decoding: try JSONSerialization.data(withJSONObject: ["type": "file-history-snapshot", "data": String(repeating: "x", count: 4000)]), as: UTF8.self)
    let said = try record("user", String(repeating: "甲", count: 500))
    func write(_ name: String, before: Int, after: Int) throws -> String {
        let path = dir + "/" + name
        let body = (Array(repeating: filler, count: before) + [said] + Array(repeating: filler, count: after)).joined(separator: "\n") + "\n"
        try body.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
    // Conversation text within the newest 256 KiB (500 chars ≥ 400): the first window is enough.
    let near = TranscriptProbe.recentText(path: try write("near.jsonl", before: 700, after: 10), agent: "claude")
    try require(near.windows == [256 * 1024] && (near.text?.count ?? 0) == 500, "首窗够用仍扩窗：\(near.windows) \(near.text?.count ?? -1)")
    // None in the newest 256 KiB, some within 1 MiB: two windows.
    let middle = TranscriptProbe.recentText(path: try write("middle.jsonl", before: 700, after: 100), agent: "claude")
    try require(middle.windows == [256 * 1024, 1024 * 1024] && (middle.text?.count ?? 0) == 500, "第二窗未读或多读：\(middle.windows)")
    // Only beyond 1 MiB: still two windows (the 4 MiB window is gone), and no text.
    let far = TranscriptProbe.recentText(path: try write("far.jsonl", before: 10, after: 700), agent: "claude")
    try require(far.windows == [256 * 1024, 1024 * 1024] && far.text == "", "仍读 4 MiB 窗：\(far.windows) \(far.text ?? "nil")")
    // A small file: one window (it starts at 0).
    let small = TranscriptProbe.recentText(path: try write("small.jsonl", before: 1, after: 1), agent: "claude")
    try require(small.windows == [256 * 1024] && (small.text?.count ?? 0) == 500, "小文件多读：\(small.windows)")
}


test("create：创建失败且清理无法确认时保留编号、请求与会话记录") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!
    let script = """
    #!/bin/sh
    case "$*" in
      *show-options*) echo off; echo "123 3.6a" ;;
      *display-message*) echo 123 ;;
      *-V*) echo 'tmux 3.6a' ;;
      *new-session*) echo 'failed creation probe' >&2; exit 1 ;;
      *has-session*) echo 'error connecting (Permission denied)' >&2; exit 1 ;;
      *) exit 1 ;;
    esac
    """
    try script.write(toFile: stub, atomically: true, encoding: .utf8); _ = chmod(stub, 0o755)
    // The system looks at a new script the first time it runs: with a busy Mac longer than the
    // probe waits (2 s), and then the create is refused before it has written anything.
    _ = try run(stub, ["-V"], env: f.env)
    let reply = try f.rpc("create", ["agent": "claude", "cwd": f.home], id: "uncertain")
    try require(f.error(reply) == "tmux_failed", "创建错误未返回")
    let store = try json(String(contentsOfFile: f.root + "/state/sessions.json", encoding: .utf8))
    try require((store["sessions"] as? [Any])?.count == 2 && store["next_number"] as? Int == 3, "可能运行的会话被丢弃：\(reply) \(store)")
    try require((store["requests"] as? [String: Any])?["uncertain"] != nil, "幂等记录被丢弃")
}


test("卸载：预检查后新建的会话阻止停止 server 和删除助手") {
    let f = try Fixture()
    let install = repoRoot() + "/scripts/install.sh", uninstall = repoRoot() + "/scripts/uninstall.sh"
    try require(try run("/bin/sh", [install, "--prefix-home", f.home], env: f.env).code == 0, "安装失败")
    _ = try transcriptFixture(f)
    let state = f.root + "/state/sessions.json", pending = f.root + "/incoming-state.json"
    try FileManager.default.copyItem(atPath: state, toPath: pending)
    var empty = try json(String(contentsOfFile: state, encoding: .utf8)); empty["sessions"] = []
    try encoded(empty).write(toFile: state, atomically: true, encoding: .utf8)
    let installed = f.home + "/.local/share/vibeterm/bin/vibe-host", original = f.root + "/original-host"
    try FileManager.default.copyItem(atPath: installed, toPath: original)
    let wrapper = """
    #!/bin/sh
    if [ "$1" = uninstall-check ]; then
      '\(original)' "$@" || exit $?
      /bin/cp '\(pending)' '\(state)'
      exit 0
    fi
    exec '\(original)' "$@"
    """
    try FileManager.default.removeItem(atPath: installed)
    try wrapper.write(toFile: installed, atomically: true, encoding: .utf8); _ = chmod(installed, 0o755)
    let removed = try run("/bin/sh", [uninstall, "--prefix-home", f.home], env: f.env)
    try require(removed.code != 0 && removed.err.contains("卸载已取消"), "卸载未重新检查会话")
    try require(FileManager.default.fileExists(atPath: installed), "卸载删除了仍需使用的助手")
}


test("授权文件不可读：authorize 不覆盖其他公钥，deauthorize 不虚报成功") {
    let f = try Fixture(), auth = f.home + "/.ssh/authorized_keys"
    let original = "unrelated-key must survive\n"
    try original.write(toFile: auth, atomically: true, encoding: .utf8); _ = chmod(auth, 0o000)
    defer { _ = chmod(auth, 0o600) }
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz"
    try require(try run(f.host, ["authorize", key], env: f.env).code != 0, "不可读文件被当成空文件")
    try require(try run(f.host, ["deauthorize", "--all"], env: f.env).code != 0, "不可读文件虚报撤权成功")
    _ = chmod(auth, 0o600)
    try require(try String(contentsOfFile: auth, encoding: .utf8) == original, "损坏了其他公钥")
}


test("hello：原生滚动一次 tmux 探测，拒绝缺失绑定、会话覆盖和不完整输出") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, output = f.root + "/scroll-output", tables = f.root + "/scroll-tables", calls = f.root + "/scroll-calls"
    let bindings = ["bind-key  -T copy-mode User0             send-keys -X cancel",
        "bind-key -T copy-mode-vi User0 send-keys -X cancel",
        nativeScrollWheelBinding.replacingOccurrences(of: "bind -T", with: "bind-key -T").replacingOccurrences(of: "if -F", with: "if-shell -F"),
        nativeScrollWheelDownBinding.replacingOccurrences(of: "bind -T", with: "bind-key -T").replacingOccurrences(of: "if -F", with: "if-shell -F")]
    // Probe 1 (marker, options, sessions); probe 2 only without a marker (the whole key tables).
    try """
    #!/bin/sh
    case "$*" in
      *marker:*) printf '%s\\n' "$*" >> '\(calls)'; cat '\(output)' ;;
      *list-keys*) printf '%s\\n' "$*" >> '\(calls)'; cat '\(tables)' ;;
      *show-options*) echo off; echo "123 3.6a" ;;
      *display-message*) echo 123 ;;
      *-V*) echo 'tmux 3.6a' ;;
      *) exit 1 ;;
    esac
    """.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    // The atomic replacement above is a new executable, so the original warm-up in
    // transcriptFixture no longer applies. Keep first-launch checks out of the real
    // two-second probe budget. -V does not write to the probe log.
    let version = try run(stub, ["-V"], env: f.env)
    try require(version.code == 0 && version.out.contains("tmux 3.6a"), "滚动替身未能启动")
    func ready(_ lines: [String], tables keys: [String] = bindings) throws -> Bool {
        try (lines.joined(separator: "\n") + "\n").write(toFile: output, atomically: true, encoding: .utf8)
        try ((["bind-key -T copy-mode q send-keys -X cancel"] + keys + ["vibeterm-scroll-end"]).joined(separator: "\n") + "\n").write(toFile: tables, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(atPath: calls)
        return try f.result(f.rpc("hello"))["native_scroll"] as? Bool == true
    }
    let options = ["\u{1b}[57300~", "0"]
    try require(try ready(["marker:3"] + options + ["session:0", "vibeterm-scroll-end"]), "带标记的有效配置未启用")
    let args = try String(contentsOfFile: calls, encoding: .utf8)
    try require(args.split(separator: "\n").count == 1 && args.contains("-N") && args.contains("list-sessions"), "带标记时探测未合并或允许重启 server")
    try require(try ready(["marker:4"] + options + ["vibeterm-scroll-end"]), "更新的标记、空 server 未启用")
    try require(try !ready(["marker:2"] + options + ["vibeterm-scroll-end"]), "旧标记仍启用")
    try require(try !ready(["marker:3"] + options + ["session:0", "session:1", "vibeterm-scroll-end"]), "session override 被忽略")
    try require(try !ready(["marker:3"] + options), "缺少结束标记仍启用")
    try require(try !ready(["marker:3", options[0] + " ", "0", "vibeterm-scroll-end"]), "LIVE 字节不精确仍启用")
    try require(try !ready(["marker:3", "0", "vibeterm-scroll-end"]), "user-keys 未设置仍启用")
    // No marker: bindings checked in the tables (padding as tmux 3.7 prints it).
    try require(try ready(["marker:"] + options + ["vibeterm-scroll-end"]), "旧配置绑定齐全未启用")
    try require(try String(contentsOfFile: calls, encoding: .utf8).split(separator: "\n").count == 2, "旧配置应多一次表探测")
    var wrong = bindings; wrong[0] += " ; send-keys User0"
    try require(try !ready(["marker:"] + options + ["vibeterm-scroll-end"], tables: wrong), "LIVE 会进入程序的绑定仍启用")
    try require(try !ready(["marker:"] + options + ["vibeterm-scroll-end"], tables: Array(bindings.dropLast())), "缺少滚轮绑定仍启用")
    try "#!/bin/sh\necho 'error connecting (Connection refused)' >&2\nexit 1\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "失效 socket 仍启用")
}

test("pane 快照：多窗口 LIVE 只查一次；主 pane 退出仍阻止停止/卸载") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, calls = f.root + "/calls", listing = f.root + "/panes"
    let name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    let first = "123\t\(name)\t123\t\(getpid())\t1\t0\t%0\t0\t120x40\n"
    let second = "123\t\(name)\t123\t999999\t0\t0\t%7\t0\t80x24\n"
    try (first + second).write(toFile: listing, atomically: true, encoding: .utf8)
    try """
    #!/bin/sh
    printf '%s\\n' "$*" >> '\(calls)'
    case "$*" in
      *list-panes*) cat '\(listing)' ;;
      *copy-mode*) exit 0 ;;
      *attach-session*) exit 0 ;;
      *) exit 1 ;;
    esac
    """.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    let listed = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(listed.first?["panes"] as? Int == 2 && listed.first?["state"] as? String == "exited", "主 pane 身份/状态或计数被改动")
    try require(try run(f.host, ["stop-server"], env: f.env).code != 0, "仍有活 pane 却停止了 server")
    try require(try run(f.host, ["uninstall-check"], env: f.env).code == 3, "仍有活 pane 却允许卸载")
    try "".write(toFile: calls, atomically: true, encoding: .utf8)
    _ = try f.result(f.rpc("leave_history", ["id": id]))
    var log = try String(contentsOfFile: calls, encoding: .utf8).split(separator: "\n")
    try require(log.count == 2 && log[0].contains("list-panes") && log[1].contains("copy-mode -q -t %0 ; copy-mode -q -t %7"), "LIVE 重复查 panes 或遗漏窗格：\(log)")
    try "".write(toFile: calls, atomically: true, encoding: .utf8)
    try require(try run(f.host, ["attach-id", id], env: f.env).code == 0, "attach 失败")
    log = try String(contentsOfFile: calls, encoding: .utf8).split(separator: "\n")
    // 0.16.1 (E-14): the phone lists panes, hooks and clients in one call. This stub answers it
    // with the panes alone (no markers): the sizing part is skipped, copy-mode runs on its own,
    // and the attach still goes ahead — three calls, list-panes once.
    try require(log.count == 3 && log.filter { $0.contains("list-panes") }.count == 1 && log[0].contains("show-hooks") && log[0].contains("list-clients")
                && log[1].contains("copy-mode -q -t %0 ; copy-mode -q -t %7") && log.last?.contains("attach-session") == true, "attach 未复用快照：\(log)")
    // A vanished extra pane aborts the first batch; refreshing/retrying still clears the survivor.
    try """
    #!/bin/sh
    printf '%s\\n' "$*" >> '\(calls)'
    case "$*" in
      *list-panes*) cat '\(listing)' ;;
      *'copy-mode -q -t %0 ; copy-mode -q -t %7'*) /usr/bin/head -1 '\(listing)' > '\(listing).tmp'; mv '\(listing).tmp' '\(listing)'; exit 1 ;;
      *copy-mode*) exit 0 ;;
      *) exit 1 ;;
    esac
    """.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    _ = try f.result(f.rpc("leave_history", ["id": id]))
    let successScript = try String(contentsOfFile: stub, encoding: .utf8)
    try successScript.replacingOccurrences(of: "*copy-mode*) exit 0", with: "*copy-mode*) exit 1").write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    try require(f.error(try f.rpc("leave_history", ["id": id])) == "tmux_failed", "服务错误被虚报为已返回实时")
    try first.replacingOccurrences(of: "%0", with: "bad-pane").write(toFile: listing, atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("list")) == "tmux_failed", "非法 pane ID 未被拒绝")
}

test("tmux 3.8 已退出 pane 的 pane_pid 为空：按 pane_id 与 session_created 识别") {
    let f = try Fixture(), id = try transcriptFixture(f, pid: 4242)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, listing = f.root + "/panes", state = f.root + "/state/sessions.json"
    let name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    try "#!/bin/sh\ncase \"$*\" in *list-panes*) cat '\(listing)' ;; *) exit 1 ;; esac\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    func listed() throws -> [String: Any] { (try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []).first ?? [:] }
    // Record written before 0.10.10 (no pane_id): server + session_created identify the exited pane.
    try "123\t\(name)\t123\t\t1\t4\t%0\t0\t120x40\n".write(toFile: listing, atomically: true, encoding: .utf8)
    var item = try listed()
    try require(item["state"] as? String == "exited" && item["exit_status"] as? Int == 4 && item["pane_pid"] as? Int == 4242, "空 PID 的退出 pane 未识别：\(item)")
    // A recorded pane id must match; a different pane in a same-named session is not ours.
    var store = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: state))) as! [String: Any]
    var sessions = store["sessions"] as! [[String: Any]]; sessions[0]["pane_id"] = "%0"; store["sessions"] = sessions
    try encoded(store).write(toFile: state, atomically: true, encoding: .utf8)
    try require(try listed()["state"] as? String == "exited", "pane_id 相同却未识别")
    try "123\t\(name)\t123\t\t1\t4\t%5\t0\t120x40\n".write(toFile: listing, atomically: true, encoding: .utf8)
    try require(try listed()["state"] as? String == "gone", "pane_id 不同仍认作原会话")
    // Server or session_created mismatch still means gone; a live pane needs its recorded PID.
    try "123\t\(name)\t124\t\t1\t4\t%0\t0\t120x40\n".write(toFile: listing, atomically: true, encoding: .utf8)
    try require(try listed()["state"] as? String == "gone", "session_created 不同仍认作原会话")
    try "123\t\(name)\t123\t4243\t0\t0\t%0\t0\t120x40\n".write(toFile: listing, atomically: true, encoding: .utf8)
    try require(try listed()["state"] as? String == "gone", "活 pane 的 PID 不同仍认作原会话")
    try "123\t\(name)\t123\t4242\t0\t0\t%0\t0\t120x40\n".write(toFile: listing, atomically: true, encoding: .utf8)
    item = try listed()
    try require(item["state"] as? String == "running" && item["pane_pid"] as? Int == 4242, "活 pane 识别回归：\(item)")
    // An empty PID is only legitimate for an exited pane.
    try "123\t\(name)\t123\t\t0\t0\t%0\t0\t120x40\n".write(toFile: listing, atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("list")) == "tmux_failed", "活 pane 缺 PID 未被拒绝")
}

test("tmux 版本按会话服务判断与报告：服务端与客户端二进制不同") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, server = f.root + "/server-version"
    try "3.6a".write(toFile: server, atomically: true, encoding: .utf8)
    // The server probe asks `#{pid} #{version}` in one line (0.16.1, E-2); doctor's own version
    // query still asks `#{version}` alone.
    try """
    #!/bin/sh
    case "$*" in
      -V) echo 'tmux 3.8' ;;
      *'display-message -p #{pid} #{version}'*) printf '4242 '; cat '\(server)'; echo ;;
      *'display-message -p #{version}'*) cat '\(server)'; echo ;;
      *list-panes*) exit 1 ;;
      *) exit 1 ;;
    esac
    """.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    // A freshly written executable's first exec can take seconds (macOS assesses it); the probe
    // allows 2 s, so run the stub once before it counts.
    try require(try run(stub, ["-V"], env: f.env).code == 0, "tmux fixture warm-up failed")
    let hello = try f.result(f.rpc("hello"))
    var info = hello["tmux"] as? [String: Any] ?? [:]
    try require(info["version"] as? String == "tmux 3.6a" && info["server_version"] as? String == "3.6a"
                && info["binary_version"] as? String == "tmux 3.8", "hello 未报告服务端版本：\(info)")
    try require((hello["server"] as? [String: Any])?["pid"] as? Int == 4242, "hello 未从探测取得 server pid：\(hello["server"] ?? "")")
    var doctor = try run(f.host, ["doctor"], env: f.env).out
    try require(doctor.contains("[ok] tmux") && doctor.contains("会话服务运行的是 tmux 3.6a"), "doctor 未说明服务端版本：\(doctor)")
    // An old server fails the check even though the client binary is new enough.
    try "3.2".write(toFile: server, atomically: true, encoding: .utf8)
    doctor = try run(f.host, ["doctor"], env: f.env).out
    try require(doctor.contains("[fail] tmux"), "旧版服务端未判为过旧：\(doctor)")
    // No server: the binary's own version is what will run.
    try FileManager.default.removeItem(atPath: f.socket)
    info = try f.result(f.rpc("hello"))["tmux"] as? [String: Any] ?? [:]
    try require(info["version"] as? String == "tmux 3.8" && info["server_version"] == nil, "无 server 时版本报告错误：\(info)")
}

test("真实多窗口：主 pane 退出后仍保护运行中的第二窗口", requiresTmux: true) {
    let f = try Fixture(), made = try f.create(), id = made["id"] as! String
    let name = "vt-" + id.replacingOccurrences(of: "-", with: "")
    try require(try f.tm(["new-window", "-d", "-t", "=" + name, "/bin/cat"]).code == 0, "无法新建窗口")
    _ = try f.tm(["send-keys", "-t", "=" + name + ":0.0", "C-d"])
    for _ in 0..<30 {
        if try f.tm(["display-message", "-p", "-t", "=" + name + ":0.0", "#{pane_dead}"]).out == "1\n" { break }
        usleep(50_000)
    }
    try require(try f.tm(["display-message", "-p", "-t", "=" + name + ":0.0", "#{pane_dead}"]).out == "1\n", "主 pane 没有退出，测试前置条件未满足")
    try require(try run(f.host, ["stop-server"], env: f.env).code != 0, "关闭了活窗口")
    try require(try run(f.host, ["uninstall-check"], env: f.env).code == 3, "允许卸载活窗口")
    for target in [":0.0", ":1.0"] { _ = try f.tm(["copy-mode", "-t", "=" + name + target]) }
    _ = try f.result(f.rpc("leave_history", ["id": id]))
    let modes = try f.tm(["list-panes", "-s", "-t", "=" + name, "-F", "#{pane_in_mode}"]).out
    try require(modes == "0\n0\n", "没有清除全部窗口历史模式")
}


test("create 重试：server 消失也重放原编号，已关闭请求不重启 server") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let path = f.root + "/state/sessions.json", calls = f.root + "/calls"
    var store = try json(String(contentsOfFile: path, encoding: .utf8))
    store["requests"] = ["retry": ["session_id": id, "at": Date().ISO8601Format()]]
    try encoded(store).write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.removeItem(atPath: f.socket)
    let stub = f.env["VIBETERM_TMUX_BIN"]!
    try "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(calls)'\nexit 1\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    let replay = try f.result(f.rpc("create", ["agent": "claude", "cwd": f.home], id: "retry"))
    try require(replay["id"] as? String == id && replay["state"] as? String == "gone" && replay["replayed"] as? Bool == true, "server 消失后没有重放")
    store["sessions"] = []
    try encoded(store).write(toFile: path, atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("create", ["agent": "claude", "cwd": f.home, "allow_background_server": true], id: "retry")) == "session_not_found", "已关闭请求的错误不稳定")
    try require(!FileManager.default.fileExists(atPath: calls), "重试不应启动/探测不存在的 server")
    try require(try json(String(contentsOfFile: path, encoding: .utf8))["next_number"] as? Int == 2, "重试消耗编号")
}


test("配置重载：terminal-features 不累加，smallest 和 LIVE 绑定保持", requiresTmux: true) {
    let f = try Fixture()
    let install = try run("/bin/sh", [repoRoot() + "/scripts/install.sh", "--prefix-home", f.home], env: f.env)
    try require(install.code == 0, "安装失败")
    _ = try f.create()
    func features() throws -> String { try f.tm(["show-options", "-s", "terminal-features"]).out }
    let before = try features()
    for _ in 0..<3 { try require(try f.tm(["source-file", f.config]).code == 0, "配置重载失败") }
    try require(try features() == before, "升级重载不断追加 terminal-features")
    try require(try f.tm(["show-options", "-gwv", "window-size"]).out == "smallest\n", "窗口尺寸策略改变")
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == true, "升级后 LIVE 能力丢失")
}


test("create 并发重试：锁内再次检查，两个请求只启动一个 agent") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, created = f.root + "/created", calls = f.root + "/calls"
    try """
    #!/bin/sh
    printf '%s\\n' "$*" >> '\(calls)'
    case "$*" in
      *show-options*) echo off; echo "123 3.6a" ;;
      *display-message*) echo 123 ;;
      *-V*) echo 'tmux 3.6a' ;;
      *new-session*)
        while [ "$#" -gt 0 ]; do
          if [ "$1" = '-s' ]; then printf '%s\\n' "$2" >> '\(created)'; break; fi
          shift
        done
        sleep 0.2 ;;
      *list-panes*)
        name=$(tail -1 '\(created)')
        printf '123\\t%s\\t123\\t99999999\\t0\\t0\\t%%0\\t0\\t120x40\\n' "$name" ;;
      *) exit 1 ;;
    esac
    """.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    // macOS can spend seconds assessing a newly rewritten executable before its first line.
    // Warm the fixture before measuring concurrent create; retain the production probe deadline.
    try require(try run(stub, ["-V"], env: f.env).code == 0, "tmux fixture warm-up failed")
    let input = try encoded(["v": 1, "op": "create", "request_id": "parallel-retry", "params": ["agent": "claude", "cwd": f.home]])
    var jobs: [(Process, Pipe)] = []
    for _ in 0..<2 {
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["rpc"]; p.environment = f.env
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
        try p.run(); stdin.fileHandleForWriting.write(Data(input.utf8)); try stdin.fileHandleForWriting.close()
        jobs.append((p, stdout))
    }
    var results: [[String: Any]] = []
    for (process, output) in jobs {
        let response = try json(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        process.waitUntilExit()
        try require(response["ok"] as? Bool == true, "并发请求失败：\(response)；tmux 调用：\((try? String(contentsOfFile: calls, encoding: .utf8)) ?? "无")")
        results.append(try f.result(response))
    }
    try require(Set(results.compactMap { $0["id"] as? String }).count == 1, "并发请求创建了不同会话")
    try require(results.filter { $0["replayed"] as? Bool == true }.count == 1, "并发请求没有重放")
    try require(try String(contentsOfFile: created, encoding: .utf8).split(separator: "\n").count == 1, "重复启动 agent")
}

test("doctor：损坏状态明确报错，检查不恢复文件、不改权限、不等待写锁") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    try FileManager.default.removeItem(atPath: f.socket)
    let stateDir = f.root + "/state", primary = stateDir + "/sessions.json", backup = primary + ".bak"
    try FileManager.default.moveItem(atPath: primary, toPath: backup)
    _ = chmod(stateDir, 0o750)
    let fd = open(stateDir + "/state.lock", O_CREAT | O_RDWR, 0o600)
    try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "测试锁")
    defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
    let checks = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    try require(checks.contains { $0["id"] as? String == "orphans" }, "持写锁时 doctor 未读取原子快照")
    try require(!FileManager.default.fileExists(atPath: primary), "doctor 恢复了主文件")
    var info = stat(); _ = stat(stateDir, &info)
    try require(info.st_mode & 0o777 == 0o750, "doctor 改了目录权限")
    try "broken".write(toFile: backup, atomically: true, encoding: .utf8)
    let broken = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    try require(broken.contains { $0["id"] as? String == "state" && $0["status"] as? String == "fail"
        && ($0["message"] as? String ?? "").contains("vibeterm repair") }, "doctor 隐藏状态损坏或未给出下一步")
    try require(try String(contentsOfFile: backup, encoding: .utf8) == "broken", "doctor 改写了损坏文件")
}

test("真实 PTY：尺寸、原生滚动、LIVE 与会话生命周期", requiresTmux: true) {
    // The expanded suite now includes upgrade/uninstall races as well as interactive PTYs.
    // Keep individual subprocess deadlines; allow the entire suite to finish under Xcode load.
    let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/tmux_pty.py", "-v"], timeout: 300)
    try require(result.code == 0, "PTY 端到端检查失败：\(result.out)\(result.err)")
    print(result.err.trimmingCharacters(in: .whitespacesAndNewlines))
}

test("put：I/O 故障注入、16 路上传与超长 Unicode 文件名") {
    let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/inbox_io.py", "-v"], timeout: 90)
    try require(result.code == 0, "收件故障检查失败：\(result.out)\(result.err)")
    print(result.err.trimmingCharacters(in: .whitespacesAndNewlines))
}

test("hooks：状态、注入、清理和隔离登录项") {
    let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/hooks.py", "-v"], timeout: 300)   // 0.16.6: + lock-screen alert cases
    try require(result.code == 0, "hook 检查失败：\(result.out)\(result.err)")
    print(result.err.trimmingCharacters(in: .whitespacesAndNewlines))
}

test("终端助手：只用官方 CLI、关闭工具、用户文本只走 stdin、结果解析与错误分类") {
    let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/shell_assist.py"], timeout: 300)
    try require(result.code == 0, "终端助手检查失败：\(result.out)\(result.err)")
    print(result.out.trimmingCharacters(in: .whitespacesAndNewlines))
}

test("shell 会话回车检查：规则与手机一致，真实 zsh 里整理、拦截、保留用户启动文件") {
    for (line, code, out) in [("ls ——all｜head －n 3。", ShellCheck.confirm, "ls --all|head -n 3"), ("ls ——all －n 3。", ShellCheck.tidied, "ls --all -n 3"), ("echo \"hi", ShellCheck.held, "引号 \" 没有闭合"),
                              ("ls -la", 0, ""), ("for x in a b; do", 0, ""), ("ls |", 0, ""), ("done", ShellCheck.held, "多了 done，前面没有对应的开头")] {
        let r = ShellCheck.check(line)
        try require(r.0 == code && (r.1 == out || r.1.hasSuffix("\0" + out)), "shell-check \(line) → \(r)")
    }
    let result = try command("/usr/bin/python3", [repoRoot() + "/mac/tests/zsh_enter.py"], timeout: 120)
    try require(result.code == 0, "zsh 回车检查失败：\(result.out)\(result.err)")
}


// MARK: Remote files (docs/REMOTE_FILES.md)

func runRaw(_ file: String, _ args: [String], env: [String: String], input: Data) throws -> (code: Int32, out: Data) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: file); p.arguments = args; p.environment = env
    let out = Pipe(), stdin = Pipe()
    p.standardOutput = out; p.standardError = Pipe(); p.standardInput = stdin
    try p.run()
    let writer = Thread { stdin.fileHandleForWriting.write(input); try? stdin.fileHandleForWriting.close() }
    writer.start()
    let output = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, output)
}
func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func realPathOf(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path.replacingOccurrences(of: "/tmp/", with: "/private/tmp/") }

/// A project folder with the awkward cases: non-ASCII names, links in and out, loops, secrets.
final class FilesFixture {
    let f: Fixture
    let proj: String, outside: String, real: String
    init() throws {
        f = try Fixture()
        proj = f.home + "/proj"; outside = f.root + "/outside"
        let fm = FileManager.default
        for d in [proj + "/sub dir", proj + "/empty", proj + "/keys", proj + "/.ssh", outside] { try fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        try "第一行\n你好 world\n".write(toFile: proj + "/中文 文件.md", atomically: true, encoding: .utf8)
        try "import os\nprint('Needle here')\n".write(toFile: proj + "/sub dir/a.py", atomically: true, encoding: .utf8)
        try "TOKEN=needle\n".write(toFile: proj + "/.env", atomically: true, encoding: .utf8)
        try "TOKEN=\n".write(toFile: proj + "/.env.example", atomically: true, encoding: .utf8)
        try "-----BEGIN-----\n".write(toFile: proj + "/id_rsa", atomically: true, encoding: .utf8)
        try "-----BEGIN-----\n".write(toFile: proj + "/keys/server.pem", atomically: true, encoding: .utf8)
        try "Host needle\n".write(toFile: proj + "/.ssh/config", atomically: true, encoding: .utf8)
        try "secret\n".write(toFile: outside + "/s.txt", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: proj + "/link-out", withDestinationPath: outside)
        try fm.createSymbolicLink(atPath: proj + "/link-in", withDestinationPath: proj + "/sub dir")
        try fm.createSymbolicLink(atPath: proj + "/broken", withDestinationPath: proj + "/nowhere")
        try fm.createSymbolicLink(atPath: proj + "/loop1", withDestinationPath: proj + "/loop2")
        try fm.createSymbolicLink(atPath: proj + "/loop2", withDestinationPath: proj + "/loop1")
        try fm.createSymbolicLink(atPath: proj + "/sub dir/again", withDestinationPath: proj)
        real = realPathOf(proj)
    }
    var scope: [String: Any] { ["root": proj] }
    func rpc(_ op: String, _ params: [String: Any]) throws -> [String: Any] { try f.rpc(op, params) }
    func list(_ path: String, _ extra: [String: Any] = [:]) throws -> [String: Any] {
        try rpc("fs_list", ["scope": scope, "path": path].merging(extra) { $1 })
    }
    func get(_ request: [String: Any], env extra: [String: String] = [:]) throws -> (header: [String: Any], body: Data, code: Int32) {
        var env = f.env; for (k, v) in extra { env[k] = v }
        let r = try runRaw(f.host, ["file-get"], env: env, input: Data((try encoded(request) + "\n").utf8))
        guard let newline = r.out.firstIndex(of: 10) else { throw Failure("file-get 没有头：\(String(decoding: r.out, as: UTF8.self))") }
        return (try json(String(decoding: r.out[..<newline], as: UTF8.self)), Data(r.out[(newline + 1)...]), r.code)
    }
    func put(_ header: [String: Any], _ body: Data) throws -> [String: Any] {
        let r = try runRaw(f.host, ["file-put"], env: f.env, input: Data((try encoded(header) + "\n").utf8) + body)
        return try json(String(decoding: r.out, as: UTF8.self))
    }
    func temps(_ dir: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir))?.filter { $0.contains(".kitestring-") } ?? []
    }
}

test("files：授权根目录、越界与符号链接、敏感文件、中文空格、空目录、撤销后拒绝") {
    let x = try FilesFixture(), f = x.f
    try require(f.error(try x.list("")) == "root_not_allowed", "未授权的目录可读")
    let added = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    try require((added["root"] as? [String: Any])?["path"] as? String == x.real && added["host_id"] as? String != nil, "授权结果：\(added)")
    try require(f.error(try x.rpc("fs_root_add", ["path": "/"])) == "root_not_allowed", "整盘可授权")
    try require(f.error(try x.rpc("fs_root_add", ["path": "proj"])) == "invalid_path", "相对路径可授权")
    try require(f.error(try x.rpc("fs_root_add", ["path": x.proj + "/中文 文件.md"])) == "not_a_directory", "文件可授权")
    try require(f.error(try x.rpc("fs_root_add", ["path": f.home + "/.ssh"])) == "sensitive", ".ssh 可授权")
    try require(f.error(try x.rpc("fs_root_add", ["path": f.root + "/state"])) == "sensitive", "助手状态目录可授权")
    let hello = try f.result(f.rpc("hello"))
    try require((hello["features"] as? [String])?.starts(with: ["files", "models", "feedback"]) == true && hello["helper_version"] as? String == helperVersion, "hello 缺 features：\(hello)")

    let listing = try f.result(x.list(""))
    try require(listing["host_id"] as? String == hello["host_id"] as? String && listing["root"] as? String == x.real && listing["path"] as? String == "", "列表的机器与根：\(listing)")
    let entries = listing["entries"] as? [[String: Any]] ?? []
    func entry(_ name: String) -> [String: Any] { entries.first { $0["name"] as? String == name } ?? [:] }
    let names = entries.map { $0["name"] as? String ?? "" }
    try require(Array(names.prefix(6)) == [".ssh", "empty", "keys", "link-in", "sub dir", "broken"] || Array(names.prefix(5)) == [".ssh", "empty", "keys", "link-in", "sub dir"], "目录在前（含指向目录的链接）：\(names)")
    try require(entry("link-out")["outside"] as? Bool == true && entry("link-out")["target_kind"] as? String == "dir", "越界链接：\(entry("link-out"))")
    try require(entry("broken")["broken"] as? Bool == true && entry("loop1")["broken"] as? Bool == true, "断链与循环链接：\(entry("broken")) \(entry("loop1"))")
    try require(entry(".env")["sensitive"] as? Bool == true && entry(".env.example")["sensitive"] == nil && entry("id_rsa")["sensitive"] as? Bool == true && entry(".ssh")["sensitive"] as? Bool == true, "敏感标记")
    try require(entry(".env")["hidden"] as? Bool == true && entry("中文 文件.md")["hidden"] as? Bool == false && entry("中文 文件.md")["size"] as? Int == "第一行\n你好 world\n".utf8.count, "隐藏与大小")
    try require(entry("中文 文件.md")["mtime"] is Double || entry("中文 文件.md")["mtime"] is NSNumber, "mtime 为数字")
    let empty = try f.result(x.list("empty"))
    try require((empty["entries"] as? [Any])?.isEmpty == true && empty["total"] as? Int == 0 && empty["next_offset"] is NSNull, "空目录：\(empty)")
    try require(f.error(try x.list("../outside")) == "outside_root" && f.error(try x.list(x.outside)) == "outside_root", "目录外可列")
    try require(f.error(try x.list("../not-there-at-all")) == "outside_root", "目录外不存在的路径应同样报越界，不泄露是否存在")
    try require(f.error(try x.list("link-out")) == "outside_root", "指向目录外的链接可列")
    try require(f.error(try x.list("nope")) == "not_found" && f.error(try x.list("中文 文件.md")) == "not_a_directory", "不存在/不是目录")
    try require(f.error(try x.list("loop1")) == "invalid_path", "循环链接：\(try x.list("loop1"))")
    let viaLink = try f.result(x.list("link-in"))
    try require(viaLink["path"] as? String == "sub dir", "目录内链接解析为真实路径：\(viaLink)")
    try require(f.error(try x.list(".ssh")) == "sensitive" && f.error(try x.list("keys")) != "sensitive", "敏感目录不列内容")
    try require(f.error(try x.list("a\u{0}b")) == "invalid_path" && f.error(try x.list("a\nb")) == "invalid_path", "控制字符未拒绝")
    try require(f.error(try x.rpc("fs_list", ["scope": ["root": x.proj, "session": "x"], "path": ""])) == "bad_request", "scope 两个键未拒绝")

    let stat = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": "中文 文件.md", "hash": true]))
    let body = Data("第一行\n你好 world\n".utf8)
    try require(stat["sha256"] as? String == sha256Hex(body) && stat["text_hint"] as? String == "text" && stat["kind"] as? String == "file" && stat["mtime_ns"] is Int, "stat：\(stat)")
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": ".env", "hash": true])) == "sensitive", "敏感文件可取哈希")
    let envStat = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": ".env"]))
    try require(envStat["sensitive"] as? Bool == true && envStat["text_hint"] == nil, "敏感文件不读开头：\(envStat)")
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "link-out/s.txt"])) == "outside_root", "经链接越界可读")

    // The helper's own files stay closed even inside an authorized folder.
    _ = try f.result(x.rpc("fs_root_add", ["path": f.home]))
    try require(f.error(try f.rpc("fs_list", ["scope": ["root": f.home], "path": ".local/share/vibeterm"])) == "sensitive", "助手安装目录可列")
    _ = try f.result(x.rpc("fs_root_add", ["path": f.root]))
    try require(f.error(try f.rpc("fs_list", ["scope": ["root": f.root], "path": "state"])) == "sensitive", "助手状态目录可列")
    let roots = try f.result(x.rpc("fs_roots", [:]))
    try require((roots["roots"] as? [[String: Any]])?.count == 3 && roots["home"] as? String == { var b = [CChar](repeating: 0, count: Int(PATH_MAX) + 1); return realpath(f.home, &b) == nil ? f.home : String(cString: b) }(), "根目录列表与 home（解析后的路径，与根目录可比）：\(roots)")
    // "~/…" is the Mac user's home, then checked against the root like any other path.
    let tilde = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": "~/proj/中文 文件.md"]))
    try require(tilde["path"] as? String == "中文 文件.md", "~ 展开：\(tilde)")
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "~"])) == "outside_root" && f.error(try x.list("~/.ssh")) == "outside_root", "~ 展开后仍按根目录限定")
    try require(try x.get(["v": 1, "scope": x.scope, "path": "~/proj/中文 文件.md"]).body == body, "file-get 的 ~ 展开")
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "~other/x"])) == "not_found", "~user 不展开（按相对路径处理）")

    try require(try f.result(x.rpc("fs_root_remove", ["path": x.proj]))["removed"] as? Bool == true, "撤销失败")
    try require(f.error(try x.list("")) == "root_not_allowed", "撤销后仍可读")
    try require(try x.get(["v": 1, "scope": x.scope, "path": "中文 文件.md"]).header["error"] != nil, "撤销后仍可下载")
}

test("files：权限不足的目录与文件、超大目录分页与枚举上限") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    let locked = x.proj + "/locked"
    try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: true)
    try "x".write(toFile: x.proj + "/noread.txt", atomically: true, encoding: .utf8)
    _ = chmod(locked, 0); _ = chmod(x.proj + "/noread.txt", 0)
    defer { _ = chmod(locked, 0o755); _ = chmod(x.proj + "/noread.txt", 0o644) }
    try require(f.error(try x.list("locked")) == "permission_denied", "无权限目录：\(try x.list("locked"))")
    try require((try x.get(["v": 1, "scope": x.scope, "path": "noread.txt"]).header["error"] as? [String: Any])?["code"] as? String == "permission_denied", "无权限文件")
    try require((try f.result(x.list("")))["entries"] != nil, "父目录仍可列")

    let big = x.proj + "/big"
    try FileManager.default.createDirectory(atPath: big, withIntermediateDirectories: true)
    for i in 0..<1200 { _ = FileManager.default.createFile(atPath: big + "/f\(i).txt", contents: nil) }
    let first = try f.result(x.list("big", ["limit": 500]))
    try require((first["entries"] as? [[String: Any]])?.count == 500 && first["next_offset"] as? Int == 500 && first["total"] as? Int == 1200 && first["truncated"] as? Bool == false, "第一页：\(first["total"] ?? "")")
    let names = (first["entries"] as? [[String: Any]] ?? []).prefix(3).map { $0["name"] as? String ?? "" }
    try require(names == ["f0.txt", "f1.txt", "f2.txt"], "Finder 顺序（数字按大小）：\(names)")
    let last = try f.result(x.list("big", ["limit": 500, "offset": 1000]))
    try require((last["entries"] as? [Any])?.count == 200 && last["next_offset"] is NSNull, "最后一页")
    try require(f.error(try x.list("big", ["limit": 501])) == "bad_request" && f.error(try x.list("big", ["limit": true])) == "bad_request", "limit 校验")
    f.env["VIBETERM_TEST_FILES_LIST_CAP"] = "1000"
    let capped = try f.result(x.list("big"))
    try require(capped["truncated"] as? Bool == true && capped["total"] as? Int == 1000, "枚举上限：\(capped["total"] ?? "")")
}

test("files：名称与内容搜索、跳过依赖目录与敏感文件、不跟随链接、上限与预算") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    let fm = FileManager.default
    try fm.createDirectory(atPath: x.proj + "/node_modules/pkg", withIntermediateDirectories: true)
    try "x".write(toFile: x.proj + "/node_modules/pkg/文件.js", atomically: true, encoding: .utf8)
    try fm.createDirectory(atPath: x.proj + "/.hidden", withIntermediateDirectories: true)
    try "x".write(toFile: x.proj + "/.hidden/文件.txt", atomically: true, encoding: .utf8)
    func search(_ params: [String: Any]) throws -> [String: Any] { try f.result(x.rpc("fs_search", ["scope": x.scope].merging(params) { $1 })) }
    let byName = try search(["query": "文件"])
    let paths = (byName["results"] as? [[String: Any]] ?? []).map { $0["path"] as? String ?? "" }
    try require(paths == ["中文 文件.md"], "名称搜索（跳过 node_modules 与隐藏目录，不跟随 again 链接）：\(paths)")
    try require(byName["truncated"] as? Bool == false && byName["host_id"] != nil, "搜索结果字段")
    let hidden = try search(["query": "文件", "hidden": true])
    try require(Set((hidden["results"] as? [[String: Any]] ?? []).map { $0["path"] as? String ?? "" }) == ["中文 文件.md", ".hidden/文件.txt"], "隐藏项可选")
    let wide = try search(["query": "ＡＰＹ".lowercased().replacingOccurrences(of: "ａｐｙ", with: "Ａ.ＰＹ")])
    try require((wide["results"] as? [[String: Any]])?.first?["path"] as? String == "sub dir/a.py", "全角/大小写不敏感：\(wide)")
    let content = try search(["query": "NEEDLE", "mode": "content", "hidden": true])
    let hits = content["results"] as? [[String: Any]] ?? []
    try require(hits.count == 1 && hits[0]["path"] as? String == "sub dir/a.py" && hits[0]["line"] as? Int == 2 && hits[0]["snippet"] as? String == "print('Needle here')", "内容搜索（.env 与 .ssh 不读）：\(hits)")
    for i in 0..<30 { try "x".write(toFile: x.proj + "/hit-\(i).txt", atomically: true, encoding: .utf8) }
    let limited = try search(["query": "hit-", "limit": 5])
    try require((limited["results"] as? [Any])?.count == 5 && limited["stopped"] as? String == "limit" && limited["truncated"] as? Bool == true, "结果上限：\(limited["stopped"] ?? "")")
    f.env["VIBETERM_TEST_FILES_SEARCH_ENTRIES"] = "10"
    let budget = try search(["query": "zzz"])
    try require(budget["stopped"] as? String == "entries" && budget["scanned"] as? Int == 10, "访问项预算：\(budget)")
    f.env.removeValue(forKey: "VIBETERM_TEST_FILES_SEARCH_ENTRIES")
    try require(f.error(try x.rpc("fs_search", ["scope": x.scope, "query": "  "])) == "bad_request" && f.error(try x.rpc("fs_search", ["scope": x.scope, "query": "a", "mode": "regex"])) == "bad_request", "参数校验")
    try require(f.error(try x.rpc("fs_search", ["scope": x.scope, "query": "a", "path": "link-out"])) == "outside_root", "越界起点")
}

test("files：file-get 全文、区间、版本核对、非普通文件、敏感文件、读取中变短") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    var bytes = Data(count: 600_000)
    for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 7) }
    try bytes.write(to: URL(fileURLWithPath: x.proj + "/sub dir/blob.bin"))
    let full = try x.get(["v": 1, "scope": x.scope, "path": "link-in/blob.bin"])
    let head = full.header["result"] as? [String: Any] ?? [:]
    try require(full.body == bytes && head["length"] as? Int == bytes.count && head["path"] as? String == "sub dir/blob.bin" && head["mtime_ns"] is Int && full.code == 0, "全文：\(full.header)")
    let range = try x.get(["v": 1, "scope": x.scope, "path": "sub dir/blob.bin", "offset": 1000, "length": 5000])
    try require(range.body == bytes[1000..<6000], "区间")
    let tail = try x.get(["v": 1, "scope": x.scope, "path": "sub dir/blob.bin", "offset": 599_990, "length": 100])
    try require(tail.body == bytes[599_990...] && (tail.header["result"] as? [String: Any])?["length"] as? Int == 10, "超出文件尾按实际长度")
    let same = try x.get(["v": 1, "scope": x.scope, "path": "sub dir/blob.bin", "expect": ["mtime_ns": head["mtime_ns"]!, "size": bytes.count]])
    try require(same.body == bytes, "版本一致")
    func code(_ r: (header: [String: Any], body: Data, code: Int32)) -> String { (r.header["error"] as? [String: Any])?["code"] as? String ?? "" }
    try require(code(try x.get(["v": 1, "scope": x.scope, "path": "sub dir/blob.bin", "expect": ["mtime_ns": 1, "size": bytes.count]])) == "changed", "版本不一致未拒绝")
    try require(code(try x.get(["v": 1, "scope": x.scope, "path": "sub dir"])) == "is_a_directory", "目录")
    _ = mkfifo(x.proj + "/pipe", 0o600)
    try require(code(try x.get(["v": 1, "scope": x.scope, "path": "pipe"])) == "not_regular", "FIFO 不读（不阻塞）")
    try require(code(try x.get(["v": 1, "scope": x.scope, "path": ".env"])) == "sensitive" && code(try x.get(["v": 1, "scope": x.scope, "path": "keys/server.pem"])) == "sensitive", "敏感文件可下载")
    try require(code(try x.get(["v": 1, "scope": x.scope, "path": "link-out/s.txt"])) == "outside_root" && code(try x.get(["v": 1, "scope": x.scope, "path": x.outside + "/s.txt"])) == "outside_root", "越界可下载")
    try require(code(try x.get(["v": 1, "scope": x.scope, "path": "sub dir/blob.bin", "length": 300 * 1024 * 1024])) == "too_large", "超长读取")
    try require(code(try x.get(["v": 1, "scope": x.scope, "path": "sub dir/blob.bin", "offset": 700_000])) == "bad_request", "offset 越过文件尾")

    // The file shrinks while it is being sent: fewer bytes than announced and a failing exit.
    var large = Data(count: 8 * 1024 * 1024)
    for i in stride(from: 0, to: large.count, by: 4096) { large[i] = 1 }
    try large.write(to: URL(fileURLWithPath: x.proj + "/large.bin"))
    let p = Process(); p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["file-get"]; p.environment = f.env
    let out = Pipe(), stdin = Pipe(); p.standardOutput = out; p.standardInput = stdin; p.standardError = Pipe()
    try p.run()
    stdin.fileHandleForWriting.write(Data((try encoded(["v": 1, "scope": x.scope, "path": "large.bin"]) + "\n").utf8)); try stdin.fileHandleForWriting.close()
    var received = Data()
    while !received.contains(10) { let chunk = out.fileHandleForReading.availableData; if chunk.isEmpty { break }; received += chunk }
    _ = truncate(x.proj + "/large.bin", 1024)
    received += out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let announced = (try json(String(decoding: received[..<received.firstIndex(of: 10)!], as: UTF8.self))["result"] as? [String: Any])?["length"] as? Int ?? 0
    try require(announced == large.count && received.count - received.firstIndex(of: 10)! - 1 < large.count && p.terminationStatus != 0, "变短的文件应少字节且非零退出（\(p.terminationStatus)）")
}

test("files：file-put 保存（版本核对、权限与扩展属性保留、冲突、硬链接、校验、中断不留残件）与新建（不覆盖、改名）") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    let file = x.proj + "/sub dir/a.py"
    _ = chmod(file, 0o640)
    _ = setxattr(file, "com.kitestring.test", "v", 1, 0, 0)
    func version(_ path: String) throws -> [String: Any] {
        let s = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": path, "hash": true]))
        return ["mtime_ns": s["mtime_ns"]!, "size": s["size"]!, "sha256": s["sha256"]!]
    }
    func save(_ path: String, _ body: Data, expect: [String: Any]?, size: Int? = nil, digest: String? = nil) throws -> [String: Any] {
        var h: [String: Any] = ["v": 1, "op": "save", "scope": x.scope, "path": path, "size": size ?? body.count, "sha256": digest ?? sha256Hex(body)]
        if let expect { h["expect"] = expect }
        return try x.put(h, body)
    }
    let v1 = try version("sub dir/a.py")
    let new = Data("print('saved')\r\n".utf8)
    let saved = try f.result(save("link-in/a.py", new, expect: v1))
    try require(FileManager.default.contents(atPath: file) == new && saved["path"] as? String == "sub dir/a.py" && saved["sha256"] as? String == sha256Hex(new), "保存内容：\(saved)")
    let attrs = try FileManager.default.attributesOfItem(atPath: file)
    try require((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o640, "权限未保留")
    var value = [UInt8](repeating: 0, count: 4)
    try require(getxattr(file, "com.kitestring.test", &value, 4, 0, 0) == 1, "扩展属性未保留")
    try require(FileManager.default.fileExists(atPath: x.proj + "/link-in") && (try? FileManager.default.destinationOfSymbolicLink(atPath: x.proj + "/link-in")) != nil, "经链接保存后链接仍在")
    let v2 = try version("sub dir/a.py")
    try require(v2["mtime_ns"] as? Int == saved["mtime_ns"] as? Int, "返回的新版本与磁盘一致")
    // The Mac side changed it since: refused, with the current version.
    try "edited on the mac\n".write(toFile: file, atomically: false, encoding: .utf8)
    let conflict = try save("sub dir/a.py", Data("phone\n".utf8), expect: v2)
    let current = (conflict["error"] as? [String: Any])?["current"] as? [String: Any] ?? [:]
    try require(f.error(conflict) == "conflict" && current["sha256"] as? String == sha256Hex(Data("edited on the mac\n".utf8)) && current["size"] as? Int == 18 && current["mtime_ns"] is Int, "冲突：\(conflict)")
    try require(String(decoding: FileManager.default.contents(atPath: file)!, as: UTF8.self) == "edited on the mac\n", "冲突时被覆盖")
    try require(f.error(try save("sub dir/a.py", Data("x".utf8), expect: nil)) == "bad_request", "缺 expect 可保存")
    let v3 = try version("sub dir/a.py")
    try require(f.error(try save("sub dir/a.py", Data("x".utf8), expect: v3, digest: String(repeating: "0", count: 64))) == "checksum_mismatch", "校验失败")
    try require(f.error(try save("sub dir/a.py", Data("x".utf8), expect: v3, size: 5)) == "incomplete", "截断")
    try require(f.error(try save("sub dir/a.py", Data(), expect: v3, size: 300 * 1024 * 1024)) == "too_large", "超限")
    try require(x.temps(x.proj + "/sub dir").isEmpty, "失败的保存留下临时文件：\(x.temps(x.proj + "/sub dir"))")
    try require(String(decoding: FileManager.default.contents(atPath: file)!, as: UTF8.self) == "edited on the mac\n", "失败的保存改动了文件")
    try require(f.error(try save(".env", Data("x".utf8), expect: ["mtime_ns": 1, "size": 1, "sha256": String(repeating: "0", count: 64)])) == "sensitive", "敏感文件可写")
    // Over the hash limit: never saved from the phone (its version could not be checked).
    let huge = x.proj + "/huge.log"
    _ = FileManager.default.createFile(atPath: huge, contents: nil); _ = truncate(huge, off_t(65 * 1024 * 1024))
    try require(f.error(try save("huge.log", Data("x".utf8), expect: ["mtime_ns": 1, "size": 65 * 1024 * 1024, "sha256": String(repeating: "0", count: 64)])) == "too_large", "超过 64 MB 的文件可保存")
    try require(f.error(try save("~/proj/sub dir/a.py", Data("x".utf8), expect: ["mtime_ns": 1, "size": 1, "sha256": String(repeating: "0", count: 64)])) == "conflict", "保存的 ~ 展开")
    _ = link(file, x.proj + "/hard.py")
    try require(f.error(try save("sub dir/a.py", Data("x".utf8), expect: try version("sub dir/a.py"))) == "hard_linked", "硬链接未拒绝")
    _ = unlink(x.proj + "/hard.py")

    // Changed on the Mac while the phone's bytes were arriving: the check after receiving refuses.
    let v4 = try version("sub dir/a.py")
    let body = Data(repeating: 65, count: 2 * 1024 * 1024)
    let p = Process(); p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["file-put"]; p.environment = f.env
    let out = Pipe(), stdin = Pipe(); p.standardOutput = out; p.standardInput = stdin; p.standardError = Pipe()
    try p.run()
    let header: [String: Any] = ["v": 1, "op": "save", "scope": x.scope, "path": "sub dir/a.py", "size": body.count, "sha256": sha256Hex(body), "expect": v4]
    stdin.fileHandleForWriting.write(Data((try encoded(header) + "\n").utf8) + body.prefix(1024 * 1024))
    usleep(300_000)
    try "changed during upload\n".write(toFile: file, atomically: false, encoding: .utf8)
    stdin.fileHandleForWriting.write(body.suffix(from: 1024 * 1024)); try stdin.fileHandleForWriting.close()
    let reply = try json(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)); p.waitUntilExit()
    try require(f.error(reply) == "conflict" && String(decoding: FileManager.default.contents(atPath: file)!, as: UTF8.self) == "changed during upload\n", "上传期间被改动仍覆盖：\(reply)")
    try require(x.temps(x.proj + "/sub dir").isEmpty, "冲突后留下临时文件")

    // New files: never overwrite; rename on request; Chinese and spaces kept.
    func create(_ dir: String, _ name: String, _ body: Data, _ onConflict: String? = nil) throws -> [String: Any] {
        var h: [String: Any] = ["v": 1, "op": "create", "scope": x.scope, "path": dir, "name": name, "size": body.count, "sha256": sha256Hex(body)]
        if let onConflict { h["on_conflict"] = onConflict }
        return try x.put(h, body)
    }
    let pdf = Data("%PDF-1.4\n".utf8)
    let made = try f.result(create("sub dir", "报告 1.pdf", pdf))
    try require(made["path"] as? String == "sub dir/报告 1.pdf" && made["renamed"] as? Bool == false && FileManager.default.contents(atPath: x.proj + "/sub dir/报告 1.pdf") == pdf, "新建：\(made)")
    let mode = (try FileManager.default.attributesOfItem(atPath: x.proj + "/sub dir/报告 1.pdf")[.posixPermissions] as? NSNumber)?.intValue ?? 0
    try require(mode & 0o600 == 0o600 && mode & 0o022 == 0, "新文件权限按 umask：\(String(mode, radix: 8))")
    try require(f.error(try create("sub dir", "报告 1.pdf", Data("other".utf8))) == "exists" && FileManager.default.contents(atPath: x.proj + "/sub dir/报告 1.pdf") == pdf, "同名被覆盖")
    let renamed = try f.result(create("sub dir", "报告 1.pdf", Data("other".utf8), "rename"))
    try require(renamed["path"] as? String == "sub dir/报告 1 2.pdf" && renamed["renamed"] as? Bool == true, "改名：\(renamed)")
    for bad in ["a/b.txt", "..", ".", "", "  ", "a\u{0}b", String(repeating: "长", count: 100)] {
        try require(f.error(try create("sub dir", bad, Data("x".utf8))) == "invalid_path", "非法文件名被接受：\(bad.prefix(10))")
    }
    try require(f.error(try create("", ".env", Data("x".utf8))) == "sensitive" && f.error(try create("keys", "a.txt", Data("x".utf8))) != "sensitive", "敏感文件名")
    try require(f.error(try create("link-out", "x.txt", Data("x".utf8))) == "outside_root", "越界写入")
    try require(f.error(try create("中文 文件.md", "x.txt", Data("x".utf8))) == "not_a_directory", "写入文件当目录")
    try require(f.error(try create("sub dir", "cut.txt", Data("x".utf8), nil)) == "", "正常新建")
    var h: [String: Any] = ["v": 1, "op": "create", "scope": x.scope, "path": "sub dir", "name": "half.txt", "size": 10, "sha256": sha256Hex(Data("0123456789".utf8))]
    try require(f.error(try x.put(h, Data("01234".utf8))) == "incomplete" && !FileManager.default.fileExists(atPath: x.proj + "/sub dir/half.txt") && x.temps(x.proj + "/sub dir").isEmpty, "中断的上传留下文件")
    h["op"] = "delete"
    try require(f.error(try x.put(h, Data())) == "bad_request", "未知 op")
}

test("构建 86：对话里的文件链接（scope file）不需授权即可只读打开；敏感、~/Library、目录浏览、写入一律拒绝") {
    let x = try FilesFixture(), f = x.f
    let hello = try f.result(f.rpc("hello"))
    try require((hello["features"] as? [String])?.contains("file_link") == true, "hello 缺 file_link")
    func code(_ r: (header: [String: Any], body: Data, code: Int32)) -> String { (r.header["error"] as? [String: Any])?["code"] as? String ?? "" }
    // Outside every authorized folder (none is authorized here), by absolute path and by ~/.
    let doc = x.outside + "/s.txt"
    let stat = try f.result(x.rpc("fs_stat", ["scope": ["file": doc], "path": ""]))
    try require(stat["kind"] as? String == "file" && stat["path"] as? String == "" && stat["root"] as? String == realPathOf(doc) && stat["text_hint"] as? String == "text", "链接文件的 stat：\(stat)")
    let got = try x.get(["v": 1, "scope": ["file": doc], "path": ""])
    try require(got.body == Data("secret\n".utf8) && got.code == 0, "链接文件的 file-get：\(got.header)")
    let viaTilde = try x.get(["v": 1, "scope": ["file": "~/proj/中文 文件.md"], "path": ""])
    try require(String(decoding: viaTilde.body, as: UTF8.self) == "第一行\n你好 world\n", "~/ 展开：\(viaTilde.header)")
    let viaLink = try f.result(x.rpc("fs_stat", ["scope": ["file": x.proj + "/link-out/s.txt"], "path": ""]))
    try require(viaLink["root"] as? String == realPathOf(doc), "经链接按真实路径：\(viaLink)")
    // Only that one file: another path under the same scope is outside it.
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": doc], "path": x.proj + "/中文 文件.md"])) == "outside_root", "单文件范围可读别的文件")
    try require(code(try x.get(["v": 1, "scope": ["file": doc], "path": "../../h/proj/中文 文件.md"])) == "outside_root", "单文件范围可用相对路径读别处")
    // Secrets: by name, by a folder on the way, by a link's own name, the helper's files, ~/Library.
    for secret in [x.proj + "/.env", x.proj + "/id_rsa", x.proj + "/keys/server.pem", x.proj + "/.ssh/config", f.root + "/state/host.json"] {
        try require(f.error(try x.rpc("fs_stat", ["scope": ["file": secret], "path": ""])) == "sensitive", "敏感文件经链接可读：\(secret)")
        try require(code(try x.get(["v": 1, "scope": ["file": secret], "path": ""])) == "sensitive", "敏感文件经链接可下载：\(secret)")
    }
    try FileManager.default.createSymbolicLink(atPath: x.proj + "/.env.local", withDestinationPath: doc)
    try require(code(try x.get(["v": 1, "scope": ["file": x.proj + "/.env.local"], "path": ""])) == "sensitive", "名为 .env 的链接可下载")
    let library = f.home + "/Library", icloud = library + "/Mobile Documents/com~apple~CloudDocs"
    try FileManager.default.createDirectory(atPath: library + "/Cookies", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: icloud, withIntermediateDirectories: true)
    try "c\n".write(toFile: library + "/Cookies/Cookies.binarycookies", atomically: true, encoding: .utf8)
    try "i\n".write(toFile: icloud + "/note.txt", atomically: true, encoding: .utf8)
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": library + "/Cookies/Cookies.binarycookies"], "path": ""])) == "sensitive", "~/Library 经链接可读")
    try require(try x.get(["v": 1, "scope": ["file": icloud + "/note.txt"], "path": ""]).body == Data("i\n".utf8), "iCloud 云盘里的文件应可读")
    // Malformed, missing, the whole disk.
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": "relative.txt"], "path": ""])) == "invalid_path", "相对路径")
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": x.proj + "/a\nb"], "path": ""])) == "invalid_path", "控制字符")
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": x.proj + "/nope.txt"], "path": ""])) == "not_found", "不存在")
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": "/"], "path": ""])) == "root_not_allowed", "整盘")
    // A folder: stat says so (the phone then opens the browser); no listing, search or download.
    let folder = try f.result(x.rpc("fs_stat", ["scope": ["file": x.proj + "/sub dir"], "path": ""]))
    try require(folder["kind"] as? String == "dir", "目录的 stat：\(folder)")
    try require(f.error(try x.rpc("fs_list", ["scope": ["file": x.proj + "/sub dir"], "path": ""])) == "root_not_allowed", "单文件范围可列目录")
    try require(f.error(try x.rpc("fs_search", ["scope": ["file": x.proj], "query": "needle"])) == "root_not_allowed", "单文件范围可搜索")
    try require(code(try x.get(["v": 1, "scope": ["file": x.proj + "/sub dir"], "path": ""])) == "is_a_directory", "目录可下载")
    // Read-only: no save, no create.
    let body = Data("changed\n".utf8)
    let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
    let save = try x.put(["v": 1, "op": "save", "scope": ["file": doc], "path": "", "size": body.count, "sha256": digest,
                          "expect": ["mtime_ns": stat["mtime_ns"]!, "size": 7, "sha256": digest]], body)
    try require((save["error"] as? [String: Any])?["code"] as? String == "root_not_allowed", "单文件范围可保存：\(save)")
    let create = try x.put(["v": 1, "op": "create", "scope": ["file": x.proj + "/sub dir"], "path": "", "name": "n.txt", "size": body.count, "sha256": digest, "on_conflict": "fail"], body)
    try require((create["error"] as? [String: Any])?["code"] as? String == "root_not_allowed", "单文件范围可新建：\(create)")
    try require((try String(contentsOfFile: doc, encoding: .utf8)) == "secret\n" && !FileManager.default.fileExists(atPath: x.proj + "/sub dir/n.txt"), "文件被改动")
    // Nothing was authorized along the way.
    try require(((try f.result(x.rpc("fs_roots", [:])))["roots"] as? [Any])?.isEmpty == true, "打开链接不应新增授权目录")
}

/// A plain PNG (an opaque gradient-free fill) of the given size, for the thumbnail tests.
func pngFixture(width: Int, height: Int) throws -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let out = NSMutableData()
    let destination = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    try require(CGImageDestinationFinalize(destination), "PNG 生成失败")
    return out as Data
}

test("构建 87：手机发的图片（收件目录）经 scope file 可读、可取缩略图；状态目录其他文件仍拒绝；缩略图有尺寸上限") {
    let x = try FilesFixture(), f = x.f
    let hello = try f.result(f.rpc("hello"))
    try require((hello["features"] as? [String])?.contains("fs_thumb") == true, "hello 缺 fs_thumb")
    func code(_ r: (header: [String: Any], body: Data, code: Int32)) -> String { (r.header["error"] as? [String: Any])?["code"] as? String ?? "" }
    let day = f.root + "/state/inbox/2026-11-24"
    try FileManager.default.createDirectory(atPath: day, withIntermediateDirectories: true)
    let png = try pngFixture(width: 1200, height: 800)
    let image = day + "/120000-image-120000.png"
    try png.write(to: URL(fileURLWithPath: image))
    // The upload itself: stat and download through the one-file scope (0.17.2 refused it: the
    // inbox is inside the helper's state folder).
    let stat = try f.result(x.rpc("fs_stat", ["scope": ["file": image], "path": ""]))
    try require(stat["kind"] as? String == "file" && stat["sensitive"] == nil, "收件目录里的图片 stat：\(stat)")
    try require(try x.get(["v": 1, "scope": ["file": image], "path": ""]).body == png, "收件目录里的图片应可下载")
    // A thumbnail: JPEG, long edge = max, aspect kept, far smaller than the source.
    let thumb = try f.result(x.rpc("fs_thumb", ["scope": ["file": image], "path": "", "max": 300]))
    let data = Data(base64Encoded: thumb["data"] as? String ?? "") ?? Data()
    try require(thumb["width"] as? Int == 300 && thumb["height"] as? Int == 200, "缩略图尺寸：\(thumb["width"] ?? "-")×\(thumb["height"] ?? "-")")
    try require(data.starts(with: [0xFF, 0xD8]) && data.count < 20_000, "缩略图应为小 JPEG：\(data.count) 字节")
    let standard = try f.result(x.rpc("fs_thumb", ["scope": ["file": image], "path": ""]))
    try require(standard["width"] as? Int == 360, "默认上限 360：\(standard["width"] ?? "-")")
    try require(f.error(try x.rpc("fs_thumb", ["scope": ["file": image], "path": "", "max": 4000])) == "bad_request", "上限超过 640 应拒绝")
    // Not an image; a secret; the state folder's other files, even when asked by a path that
    // walks out of the inbox; a link in the inbox that points at them.
    try "plain\n".write(toFile: day + "/120001-notes.txt", atomically: true, encoding: .utf8)
    try require(f.error(try x.rpc("fs_thumb", ["scope": ["file": day + "/120001-notes.txt"], "path": ""])) == "not_image", "文本不是图片")
    try require(f.error(try x.rpc("fs_thumb", ["scope": ["file": x.proj + "/.env"], "path": ""])) == "sensitive", "敏感文件可取缩略图")
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": f.root + "/state/host.json"], "path": ""])) == "sensitive", "状态目录可读")
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": day + "/../../host.json"], "path": ""])) == "sensitive", "从收件目录走出去可读状态文件")
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": f.root + "/state/inbox"], "path": ""])) == "sensitive", "收件目录本身不应作为文件打开")
    try FileManager.default.createSymbolicLink(atPath: day + "/120002-host.png", withDestinationPath: f.root + "/state/host.json")
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": day + "/120002-host.png"], "path": ""])) == "sensitive", "收件目录里的链接指向状态文件")
    // Still one file: the scope reaches no neighbour, writes nothing, authorizes nothing.
    try require(f.error(try x.rpc("fs_stat", ["scope": ["file": image], "path": day + "/120001-notes.txt"])) == "outside_root", "单文件范围可读邻居")
    try require(f.error(try x.rpc("fs_list", ["scope": ["file": image], "path": ""])) == "root_not_allowed", "可列收件目录")
    try require(((try f.result(x.rpc("fs_roots", [:])))["roots"] as? [Any])?.isEmpty == true, "不应新增授权目录")
    // A thumbnail elsewhere follows the same rules as stat (an ordinary linked file).
    let outside = x.outside + "/pic.png"
    try png.write(to: URL(fileURLWithPath: outside))
    try require((try f.result(x.rpc("fs_thumb", ["scope": ["file": outside], "path": ""])))["height"] as? Int == 240, "普通位置的图片缩略图")
}

test("files：会话目录作为根、未知会话、整盘会话拒绝；ssh-gate 放行 file-get/file-put") {
    let x = try FilesFixture(), f = x.f
    let id = "11111111-2222-4333-8444-555555555555"
    func store(cwd: String) throws {
        let record: [String: Any] = ["id": id, "number": 1, "agent": "claude", "title": "t", "cwd": cwd, "created_at": "2026-10-13T00:00:00Z",
                                     "tmux_name": "vt-11111111222243338444555555555555", "tmux_server_pid": 1, "tmux_session_created": 1, "pane_pid": 1]
        try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
        try encoded(["schema": 1, "host_id": id, "next_number": 2, "sessions": [record], "requests": [:], "recent_dirs": []])
            .write(toFile: f.root + "/state/sessions.json", atomically: true, encoding: .utf8)
    }
    try store(cwd: x.proj)
    let listed = try f.result(f.rpc("fs_list", ["scope": ["session": id], "path": "sub dir"]))
    try require(listed["root"] as? String == x.real && listed["host_id"] as? String == id, "会话根：\(listed)")
    let roots = try f.result(f.rpc("fs_roots", ["session": id]))
    try require((roots["session_root"] as? [String: Any])?["path"] as? String == x.real, "fs_roots 带会话根：\(roots)")
    try require(f.error(try f.rpc("fs_list", ["scope": ["session": "22222222-2222-4333-8444-555555555555"], "path": ""])) == "session_not_found", "未知会话")
    try require(f.error(try f.rpc("fs_list", ["scope": ["session": "x"], "path": ""])) == "invalid_id", "无效会话 ID")
    let got = try x.get(["v": 1, "scope": ["session": id], "path": "中文 文件.md"])
    try require(got.body == Data("第一行\n你好 world\n".utf8), "会话根下载")
    try store(cwd: "/")
    try require(f.error(try f.rpc("fs_list", ["scope": ["session": id], "path": ""])) == "root_not_allowed", "整盘会话可浏览")
    try store(cwd: x.proj)
    var env = f.env
    env["SSH_ORIGINAL_COMMAND"] = "vibe-host file-get"
    let viaGate = try runRaw(f.host, ["ssh-gate"], env: env, input: Data((try encoded(["v": 1, "scope": ["session": id], "path": "中文 文件.md"]) + "\n").utf8))
    try require(viaGate.code == 0 && viaGate.out.count > 20, "ssh-gate file-get")
    env["SSH_ORIGINAL_COMMAND"] = ".local/share/vibeterm/bin/vibe-host file-put"
    let viaPut = try runRaw(f.host, ["ssh-gate"], env: env, input: Data((try encoded(["v": 1, "op": "create", "scope": ["session": id], "path": "", "name": "gate.txt", "size": 1, "sha256": sha256Hex(Data("g".utf8))]) + "\n").utf8) + Data("g".utf8))
    try require(viaPut.code == 0 && FileManager.default.contents(atPath: x.proj + "/gate.txt") == Data("g".utf8), "ssh-gate file-put：\(String(decoding: viaPut.out, as: UTF8.self))")
    for input in ["vibe-host file-get x", "vibe-host file-get;ls", "vibe-host file-getx", "vibe-host file-put ../x"] {
        env["SSH_ORIGINAL_COMMAND"] = input
        try require(try run(f.host, ["ssh-gate"], env: env).code == 126, "非法命令被接受：\(input)")
    }
    // The local CLI.
    let allowed = try run(f.host, ["files", "allow", x.outside], env: f.env)
    try require(allowed.code == 0 && allowed.out.contains(realPathOf(x.outside)), "files allow：\(allowed.out)\(allowed.err)")
    try require(try run(f.host, ["files"], env: f.env).out.contains(realPathOf(x.outside)), "files 列表")
    try require(try run(f.host, ["files", "revoke", x.outside], env: f.env).code == 0 && !(try run(f.host, ["files"], env: f.env).out.contains(realPathOf(x.outside))), "files revoke")
}

test("transcript：异常 timestamp 也受回复字节预算限制") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let record: [String: Any] = ["type": "assistant", "timestamp": String(repeating: "x", count: 4_300_000),
        "message": ["role": "assistant", "content": [["type": "text", "text": "hello"]]]]
    _ = try claudeFixture(f, session: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", body: try encoded(record) + "\n")
    let reply = try f.rpc("transcript", ["id": id, "detail": true])
    try require(JSONSerialization.data(withJSONObject: reply).count < 2_700_000, "timestamp 不得绕过预算")
}

test("transcript detail：Read 行范围溢出不使助手崩溃") {
    let f = try Fixture(), id = try transcriptFixture(f)
    let record: [String: Any] = ["type": "assistant", "message": ["role": "assistant", "content": [
        ["type": "tool_use", "id": "overflow", "name": "Read", "input": ["offset": Int.max, "limit": 2]]]]]
    _ = try claudeFixture(f, session: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", body: try encoded(record) + "\n")
    let reply = try f.result(f.rpc("transcript", ["id": id, "detail": true]))
    try require((reply["messages"] as? [[String: Any]])?.count == 1, "异常范围仍返回工具条目")
}

test("transcript detail：工具调用带 files（Claude Read/Write/Edit，Codex apply_patch）") {
    let f = try Fixture(), id = try transcriptFixture(f)
    func line(_ r: [String: Any]) throws -> String { try encoded(r) }
    let records: [[String: Any]] = [
        ["type": "assistant", "message": ["role": "assistant", "content": [
            ["type": "tool_use", "id": "t1", "name": "Read", "input": ["file_path": "/Users/x/proj/README.md"]],
            ["type": "tool_use", "id": "t2", "name": "Write", "input": ["file_path": "out/报告 1.md", "content": "# 报告"]],
            ["type": "tool_use", "id": "t3", "name": "Edit", "input": ["file_path": "src/a.swift", "old_string": "a", "new_string": "b"]],
            ["type": "tool_use", "id": "t4", "name": "NotebookEdit", "input": ["notebook_path": "n.ipynb", "new_source": "x"]],
            ["type": "tool_use", "id": "t5", "name": "Read", "input": ["file_path": "bad\npath"]],
            ["type": "tool_use", "id": "t6", "name": "Bash", "input": ["command": "ls"]]]]]]
    _ = try claudeFixture(f, session: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", body: try records.map(line).joined(separator: "\n") + "\n")
    let m = try f.result(f.rpc("transcript", ["id": id, "detail": true]))["messages"] as? [[String: Any]] ?? []
    let files = m.map { $0["files"] as? [String] }
    try require(files.count == 6 && files[0] == ["/Users/x/proj/README.md"] && files[1] == ["out/报告 1.md"] && files[2] == ["src/a.swift"] && files[3] == ["n.ipynb"] && files[4] == nil && files[5] == nil, "Claude files：\(files)")
    let plain = try f.result(f.rpc("transcript", ["id": id]))["messages"] as? [[String: Any]] ?? []
    try require(plain.allSatisfy { $0["files"] == nil }, "非 detail 模式不带 files")

    let g = try Fixture(), cid = try transcriptFixture(g)
    let root = g.home + "/.codex/sessions"
    try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    let patch = "*** Begin Patch\n*** Add File: docs/新 文件.md\n+hi\n*** Update File: src/b.swift\n*** Move to: src/c.swift\n@@\n-a\n+b\n*** Delete File: old.txt\n*** End Patch\n"
    let rows: [[String: Any]] = [
        ["type": "response_item", "payload": ["type": "custom_tool_call", "name": "apply_patch", "call_id": "c1", "input": patch]],
        ["type": "response_item", "payload": ["type": "function_call", "name": "apply_patch", "call_id": "c2", "arguments": try encoded(["input": "*** Begin Patch\n*** Update File: x.py\n*** End Patch"])]],
        ["type": "response_item", "payload": ["type": "local_shell_call", "call_id": "c3", "action": ["command": ["apply_patch", "*** Begin Patch\n*** Add File: y.txt\n*** End Patch"]]]],
        ["type": "response_item", "payload": ["type": "function_call", "name": "shell", "call_id": "c4", "arguments": "{\"command\":[\"ls\"]}"]]]
    try (try rows.map(line).joined(separator: "\n") + "\n").write(toFile: root + "/rollout-p.jsonl", atomically: true, encoding: .utf8)
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: root + "/rollout-p.jsonl")); defer { try? handle.close() }
    let r = try g.result(g.rpc("transcript", ["id": cid, "detail": true]))
    let cm = r["messages"] as? [[String: Any]] ?? []
    try require(r["agent"] as? String == "codex" && cm.map { $0["files"] as? [String] } == [["docs/新 文件.md", "src/b.swift", "src/c.swift"], ["x.py"], ["y.txt"], nil], "Codex files：\(cm.map { $0["files"] ?? "nil" })")
}


test("files：评审回归——敏感会话根、经链接的缺失路径、无权限项计入枚举上限、片段字节上限、长文件名") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "link-out/missing.txt"])) == "outside_root"
                && f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "link-out/s.txt"])) == "outside_root", "经越界链接的缺失与存在路径应同样报越界")
    // A folder that can be read but not searched: every name fails fstatat, and still counts.
    let big = x.proj + "/nosearch"
    try FileManager.default.createDirectory(atPath: big, withIntermediateDirectories: true)
    for i in 0..<300 { _ = FileManager.default.createFile(atPath: big + "/f\(i)", contents: nil) }
    _ = chmod(big, 0o444); defer { _ = chmod(big, 0o755) }
    f.env["VIBETERM_TEST_FILES_LIST_CAP"] = "100"
    let capped = try f.result(x.list("nosearch"))
    try require(capped["truncated"] as? Bool == true && (capped["unreadable"] as? Int ?? 0) <= 100, "无权限项也计入上限：\(capped["unreadable"] ?? "") \(capped["truncated"] ?? "")")
    f.env.removeValue(forKey: "VIBETERM_TEST_FILES_LIST_CAP")
    let heavy = "needle" + String(repeating: "a" + String(repeating: "\u{0301}", count: 3000), count: 50)
    try heavy.write(toFile: x.proj + "/heavy.txt", atomically: true, encoding: .utf8)
    let hits = (try f.result(x.rpc("fs_search", ["scope": x.scope, "query": "needle", "mode": "content"])))["results"] as? [[String: Any]] ?? []
    let snippet = hits.first { $0["path"] as? String == "heavy.txt" }?["snippet"] as? String ?? ""
    try require(!snippet.isEmpty && snippet.utf8.count <= 800, "片段字节上限：\(snippet.utf8.count)")
    let emoji = String(repeating: "😀", count: 60) + ".txt"   // 244 bytes: legal, and so must be its temporary file
    let made = try x.put(["v": 1, "op": "create", "scope": x.scope, "path": "", "name": emoji, "size": 1, "sha256": sha256Hex(Data("e".utf8))], Data("e".utf8))
    try require(f.error(made) == "" && FileManager.default.fileExists(atPath: x.proj + "/" + emoji), "长文件名：\(made)")
    // A session rooted in a secret folder is refused like an authorized one would be.
    let id = "11111111-2222-4333-8444-555555555555"
    let record: [String: Any] = ["id": id, "number": 1, "agent": "claude", "title": "t", "cwd": x.proj + "/.ssh", "created_at": "2026-10-13T00:00:00Z",
                                 "tmux_name": "vt-11111111222243338444555555555555", "tmux_server_pid": 1, "tmux_session_created": 1, "pane_pid": 1]
    try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    try encoded(["schema": 1, "host_id": id, "next_number": 2, "sessions": [record], "requests": [:], "recent_dirs": []]).write(toFile: f.root + "/state/sessions.json", atomically: true, encoding: .utf8)
    try require(f.error(try f.rpc("fs_list", ["scope": ["session": id], "path": ""])) == "sensitive", "会话目录在 .ssh 内仍可浏览")
    try require((try x.get(["v": 1, "scope": ["session": id], "path": "config"]).header["error"] as? [String: Any])?["code"] as? String == "sensitive", "会话目录在 .ssh 内可下载")
}

test("files：评审回归——传输停顿超时、SIGTERM 清理临时文件、陈旧临时文件回收、并发保存只成功一个") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    f.env["VIBETERM_TEST_FILES_IDLE_SECONDS"] = "1"
    func start(_ args: [String]) throws -> (Process, Pipe, Pipe) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: f.host); p.arguments = args; p.environment = f.env
        let out = Pipe(), input = Pipe(); p.standardOutput = out; p.standardInput = input; p.standardError = Pipe()
        try p.run(); return (p, out, input)
    }
    func waitExit(_ p: Process, _ seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while p.isRunning && Date() < end { usleep(50_000) }
        return !p.isRunning
    }
    // Upload stalls (channel open, no bytes): incomplete within the idle limit, nothing left behind.
    let body = Data(repeating: 66, count: 100_000)
    let header: [String: Any] = ["v": 1, "op": "create", "scope": x.scope, "path": "sub dir", "name": "stall.bin", "size": body.count, "sha256": sha256Hex(body)]
    let (up, upOut, upIn) = try start(["file-put"])
    upIn.fileHandleForWriting.write(Data((try encoded(header) + "\n").utf8) + body.prefix(1000))
    try require(waitExit(up, 8), "停顿的上传没有超时")
    try require(f.error(try json(String(decoding: upOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))) == "incomplete" && x.temps(x.proj + "/sub dir").isEmpty, "超时后未清理")
    try? upIn.fileHandleForWriting.close()
    // Download whose reader stops reading: the helper gives up instead of blocking forever.
    _ = FileManager.default.createFile(atPath: x.proj + "/big.bin", contents: Data(count: 16 * 1024 * 1024))
    let (down, _, downIn) = try start(["file-get"])
    downIn.fileHandleForWriting.write(Data((try encoded(["v": 1, "scope": x.scope, "path": "big.bin"]) + "\n").utf8)); try downIn.fileHandleForWriting.close()
    try require(waitExit(down, 10) && down.terminationStatus == 3, "不读取的下载没有结束（\(down.isRunning)）")
    // SIGTERM in the middle of an upload removes its temporary file.
    f.env["VIBETERM_TEST_FILES_IDLE_SECONDS"] = "30"
    let (killed, _, killedIn) = try start(["file-put"])
    killedIn.fileHandleForWriting.write(Data((try encoded(header) + "\n").utf8) + body.prefix(1000))
    var appeared = false
    for _ in 0..<100 where !appeared { appeared = !x.temps(x.proj + "/sub dir").isEmpty; if !appeared { usleep(50_000) } }
    killed.terminate()
    try require(appeared && waitExit(killed, 5) && x.temps(x.proj + "/sub dir").isEmpty, "SIGTERM 后留下临时文件：\(x.temps(x.proj + "/sub dir"))")
    // A day-old temporary file (helper killed outright) is swept by the next transfer there.
    // Only our exact names, a day old, and not held by a running transfer; never a user's file.
    let dir = x.proj + "/sub dir/"
    let stale = dir + ".kitestring-\(UUID().uuidString.lowercased()).tmp", fresh = dir + ".kitestring-\(UUID().uuidString.lowercased()).tmp"
    let held = dir + ".kitestring-\(UUID().uuidString.lowercased()).tmp", users = dir + ".kitestring-notes.tmp"
    for path in [stale, fresh, held, users] { _ = FileManager.default.createFile(atPath: path, contents: Data("x".utf8)) }
    let unmarked = dir + ".kitestring-\(UUID().uuidString.lowercased()).tmp"   // a user's file that only looks like ours
    _ = FileManager.default.createFile(atPath: unmarked, contents: Data("x".utf8))
    for path in [stale, held, fresh] { _ = setxattr(path, "com.kitestring.temp", "1", 1, 0, 0) }
    for path in [stale, held, users, unmarked] { try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: path) }
    let holder = open(held, O_RDONLY); _ = flock(holder, LOCK_EX); defer { _ = close(holder) }
    _ = try x.put(["v": 1, "op": "create", "scope": x.scope, "path": "sub dir", "name": "ok.txt", "size": 1, "sha256": sha256Hex(Data("o".utf8))], Data("o".utf8))
    let fm = FileManager.default
    try require(!fm.fileExists(atPath: stale) && fm.fileExists(atPath: fresh) && fm.fileExists(atPath: held) && fm.fileExists(atPath: users) && fm.fileExists(atPath: unmarked), "陈旧临时文件回收（只删无人持有的、带标记的本工具旧文件）")
    for path in [fresh, held, users, unmarked] { _ = unlink(path) }
    // Two phones save the same version at once: exactly one wins, the other gets a conflict.
    let s = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": "中文 文件.md", "hash": true]))
    let expect: [String: Any] = ["mtime_ns": s["mtime_ns"]!, "size": s["size"]!, "sha256": s["sha256"]!]
    var replies: [String] = []
    var procs: [(Process, Pipe)] = []
    for text in ["first phone\n", "second phone\n"] {
        let data = Data(text.utf8)
        let (p, out, input) = try start(["file-put"])
        input.fileHandleForWriting.write(Data((try encoded(["v": 1, "op": "save", "scope": x.scope, "path": "中文 文件.md", "size": data.count, "sha256": sha256Hex(data), "expect": expect]) + "\n").utf8) + data)
        try input.fileHandleForWriting.close()
        procs.append((p, out))
    }
    for (p, out) in procs { replies.append(f.error(try json(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)))); p.waitUntilExit() }
    try require(replies.sorted() == ["", "conflict"], "并发保存：\(replies)")
    let final = String(decoding: FileManager.default.contents(atPath: x.proj + "/中文 文件.md")!, as: UTF8.self)
    try require(final == "first phone\n" || final == "second phone\n", "并发保存后的内容：\(final)")
    try require(x.temps(x.proj).isEmpty, "并发保存留下临时文件：\(x.temps(x.proj))")
}


test("files：评审回归——请求头慢速输入有总时限、悬空越界链接、上传期间权限或硬链接变化") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    try FileManager.default.createSymbolicLink(atPath: x.proj + "/dangle", withDestinationPath: f.root + "/nothing-here/x")
    try FileManager.default.createSymbolicLink(atPath: x.proj + "/dangle-in", withDestinationPath: x.proj + "/not-yet")
    for path in ["dangle", "dangle/more"] {
        try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": path])) == "outside_root", "悬空的越界链接：\(path)")
    }
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "dangle-in"])) == "not_found" && f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "broken"])) == "not_found", "根内的悬空链接报不存在")
    // A header trickled one byte at a time never outlives one idle period in all.
    f.env["VIBETERM_TEST_FILES_IDLE_SECONDS"] = "1"
    let p = Process(); p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["file-put"]; p.environment = f.env
    let input = Pipe(); p.standardInput = input; p.standardOutput = Pipe(); p.standardError = Pipe()
    try p.run()
    let began = Date()
    for byte in Array("{\"v\":1,\"op\":\"create\"".utf8) where p.isRunning { input.fileHandleForWriting.write(Data([byte])); usleep(300_000) }
    while p.isRunning && Date().timeIntervalSince(began) < 6 { usleep(50_000) }
    try require(!p.isRunning && Date().timeIntervalSince(began) < 4, "慢速请求头没有总时限")
    try? input.fileHandleForWriting.close()
    f.env["VIBETERM_TEST_FILES_IDLE_SECONDS"] = "30"
    // Permissions changed, or a hard link added, while the phone's bytes arrive: refused.
    let file = x.proj + "/sub dir/a.py"
    for change in ["chmod", "link"] {
        _ = chmod(file, 0o644)
        let s = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": "sub dir/a.py", "hash": true]))
        let body = Data(repeating: 67, count: 1024 * 1024)
        let q = Process(); q.executableURL = URL(fileURLWithPath: f.host); q.arguments = ["file-put"]; q.environment = f.env
        let out = Pipe(), stdin = Pipe(); q.standardOutput = out; q.standardInput = stdin; q.standardError = Pipe()
        try q.run()
        let header: [String: Any] = ["v": 1, "op": "save", "scope": x.scope, "path": "sub dir/a.py", "size": body.count, "sha256": sha256Hex(body),
                                     "expect": ["mtime_ns": s["mtime_ns"]!, "size": s["size"]!, "sha256": s["sha256"]!]]
        stdin.fileHandleForWriting.write(Data((try encoded(header) + "\n").utf8) + body.prefix(1000))
        usleep(300_000)
        if change == "chmod" { _ = chmod(file, 0o600) } else { _ = link(file, x.proj + "/second-name.py") }
        stdin.fileHandleForWriting.write(body.suffix(from: 1000)); try stdin.fileHandleForWriting.close()
        let reply = try json(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)); q.waitUntilExit()
        let mode = (try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? NSNumber)?.intValue
        try require(f.error(reply) == (change == "chmod" ? "conflict" : "hard_linked") && FileManager.default.contents(atPath: file) != body
                    && (change != "chmod" || mode == 0o600), "上传期间 \(change)：\(reply) \(String(mode ?? 0, radix: 8))")
        try require(x.temps(x.proj + "/sub dir").isEmpty, "\(change) 后留下临时文件")
        _ = unlink(x.proj + "/second-name.py")
    }
}


test("files：评审回归——上传或保存期间目标文件夹被移出根目录或移进敏感目录：不发布") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    let outside = f.root + "/moved-out-\(UUID().uuidString.prefix(6))"
    for (op, destination) in [("create", outside), ("save", outside), ("create", x.proj + "/.ssh-moved"), ("save", x.proj + "/.ssh")] {
        let folder = x.proj + "/moving"
        try? FileManager.default.removeItem(atPath: folder)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: URL(fileURLWithPath: folder + "/doc.txt"))
        let body = Data(repeating: 65, count: 512 * 1024)
        var header: [String: Any] = ["v": 1, "op": op, "scope": x.scope, "size": body.count, "sha256": sha256Hex(body)]
        if op == "create" { header["path"] = "moving"; header["name"] = "new.txt"; header["on_conflict"] = "fail" }
        else {
            let s = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": "moving/doc.txt", "hash": true]))
            header["path"] = "moving/doc.txt"; header["expect"] = ["mtime_ns": s["mtime_ns"]!, "size": s["size"]!, "sha256": s["sha256"]!]
        }
        let q = Process(); q.executableURL = URL(fileURLWithPath: f.host); q.arguments = ["file-put"]; q.environment = f.env
        let out = Pipe(), stdin = Pipe(); q.standardOutput = out; q.standardInput = stdin; q.standardError = Pipe()
        try q.run()
        stdin.fileHandleForWriting.write(Data((try encoded(header) + "\n").utf8) + body.prefix(1000))
        usleep(300_000)
        // A sensitive destination: a folder named .ssh inside the root (or below one).
        let target = destination.hasSuffix(".ssh-moved") ? x.proj + "/.ssh/moving" : destination
        try? FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: target)
        try FileManager.default.moveItem(atPath: folder, toPath: target)
        stdin.fileHandleForWriting.write(body.suffix(from: 1000)); try stdin.fileHandleForWriting.close()
        let reply = try json(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)); q.waitUntilExit()
        let code = f.error(reply)
        try require(code == "outside_root" || code == "sensitive", "\(op) 期间文件夹移到 \(target)：\(reply)")
        try require(!FileManager.default.fileExists(atPath: target + "/new.txt") && FileManager.default.contents(atPath: target + "/doc.txt") == Data("old".utf8),
                    "\(op)：移走的文件夹里没有写入")
        try require(x.temps(target).isEmpty, "\(op)：没有残留临时文件")
        try? FileManager.default.removeItem(atPath: target)
    }
}

test("files：评审回归——保存提交前（哈希之后、替换之前）文件夹被移出根目录：不替换，原文件不动") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    let folder = x.proj + "/late", outside = f.root + "/late-moved-\(UUID().uuidString.prefix(6))"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try Data("old".utf8).write(to: URL(fileURLWithPath: folder + "/doc.txt"))
    let s = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": "late/doc.txt", "hash": true]))
    let body = Data("new".utf8)
    let header: [String: Any] = ["v": 1, "op": "save", "scope": x.scope, "path": "late/doc.txt", "size": body.count, "sha256": sha256Hex(body),
                                 "expect": ["mtime_ns": s["mtime_ns"]!, "size": s["size"]!, "sha256": s["sha256"]!]]
    var env = f.env; env["VIBETERM_TEST_FILES_COMMIT_PAUSE_MS"] = "600"
    let q = Process(); q.executableURL = URL(fileURLWithPath: f.host); q.arguments = ["file-put"]; q.environment = env
    let out = Pipe(), stdin = Pipe(); q.standardOutput = out; q.standardInput = stdin; q.standardError = Pipe()
    try q.run()
    stdin.fileHandleForWriting.write(Data((try encoded(header) + "\n").utf8) + body); try stdin.fileHandleForWriting.close()
    usleep(250_000)   // the helper is now paused after its checks
    try FileManager.default.moveItem(atPath: folder, toPath: outside)
    let reply = try json(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)); q.waitUntilExit()
    try require(f.error(reply) == "outside_root", "提交前移走：\(reply)")
    try require(FileManager.default.contents(atPath: outside + "/doc.txt") == Data("old".utf8), "移走的文件没有被替换")
    try require(x.temps(outside).isEmpty, "没有残留临时文件：\(x.temps(outside))")
    try? FileManager.default.removeItem(atPath: outside)
}

test("files：评审回归——上传发布前（收完数据之后）文件夹被移出根目录：不发布") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    let folder = x.proj + "/late-up", outside = f.root + "/late-up-moved-\(UUID().uuidString.prefix(6))"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let body = Data("photo".utf8)
    let header: [String: Any] = ["v": 1, "op": "create", "scope": x.scope, "path": "late-up", "name": "图 1.png", "size": body.count,
                                 "sha256": sha256Hex(body), "on_conflict": "fail"]
    var env = f.env; env["VIBETERM_TEST_FILES_COMMIT_PAUSE_MS"] = "600"
    let q = Process(); q.executableURL = URL(fileURLWithPath: f.host); q.arguments = ["file-put"]; q.environment = env
    let out = Pipe(), stdin = Pipe(); q.standardOutput = out; q.standardInput = stdin; q.standardError = Pipe()
    try q.run()
    stdin.fileHandleForWriting.write(Data((try encoded(header) + "\n").utf8) + body); try stdin.fileHandleForWriting.close()
    usleep(250_000)
    try FileManager.default.moveItem(atPath: folder, toPath: outside)
    let reply = try json(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)); q.waitUntilExit()
    try require(f.error(reply) == "outside_root", "发布前移走：\(reply)")
    try require(!FileManager.default.fileExists(atPath: outside + "/图 1.png") && x.temps(outside).isEmpty, "移走的文件夹里没有新文件或临时文件")
    try? FileManager.default.removeItem(atPath: outside)
}

test("files：评审回归——缺失分量后的 .. 越界、SIGTERM 清理不随改名的路径走、提交名不被回收") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    try FileManager.default.createSymbolicLink(atPath: x.proj + "/dotdot", withDestinationPath: x.proj + "/missing/../../../outside/x")
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "dotdot"])) == "outside_root", "缺失分量后的 .. 越界：\(try x.rpc("fs_stat", ["scope": x.scope, "path": "dotdot"]))")
    // The folder is renamed and its old path made a link to elsewhere mid-upload; SIGTERM then
    // removes the temporary file in the real folder, and nothing outside.
    try "keep".write(toFile: x.outside + "/marker.txt", atomically: true, encoding: .utf8)
    let body = Data(repeating: 68, count: 100_000)
    let p = Process(); p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["file-put"]; p.environment = f.env
    let input = Pipe(); p.standardInput = input; p.standardOutput = Pipe(); p.standardError = Pipe()
    try p.run()
    input.fileHandleForWriting.write(Data((try encoded(["v": 1, "op": "create", "scope": x.scope, "path": "sub dir", "name": "t.bin", "size": body.count, "sha256": sha256Hex(body)]) + "\n").utf8) + body.prefix(500))
    var appeared = false
    for _ in 0..<100 where !appeared { appeared = !x.temps(x.proj + "/sub dir").isEmpty; if !appeared { usleep(50_000) } }
    let name = x.temps(x.proj + "/sub dir").first ?? ""
    try FileManager.default.moveItem(atPath: x.proj + "/sub dir", toPath: x.proj + "/moved dir")
    try FileManager.default.createSymbolicLink(atPath: x.proj + "/sub dir", withDestinationPath: x.outside)
    _ = FileManager.default.createFile(atPath: x.outside + "/" + name, contents: Data("outside".utf8))
    p.terminate(); p.waitUntilExit()
    try require(appeared && x.temps(x.proj + "/moved dir").isEmpty, "改名后的目录里留下临时文件")
    try require(FileManager.default.contents(atPath: x.outside + "/" + name) == Data("outside".utf8) && FileManager.default.fileExists(atPath: x.outside + "/marker.txt"), "信号清理删到了根外")
    try? input.fileHandleForWriting.close()
    // A commit name (it may hold the Mac's version after a failed swap) is never swept.
    let commit = x.proj + "/moved dir/.kitestring-commit-\(UUID().uuidString.lowercased()).tmp"
    _ = FileManager.default.createFile(atPath: commit, contents: Data("mac".utf8))
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 86_400)], ofItemAtPath: commit)
    _ = try x.put(["v": 1, "op": "create", "scope": x.scope, "path": "moved dir", "name": "n.txt", "size": 1, "sha256": sha256Hex(Data("n".utf8))], Data("n".utf8))
    try require(FileManager.default.fileExists(atPath: commit), "提交名被回收")
}


test("files：评审回归——敏感名字的链接、保留的临时名前缀、发布的文件不带临时标记") {
    let x = try FilesFixture(), f = x.f
    _ = try f.result(x.rpc("fs_root_add", ["path": x.proj]))
    try FileManager.default.createSymbolicLink(atPath: x.proj + "/deploy.key", withDestinationPath: x.proj + "/中文 文件.md")
    let entry = ((try f.result(x.list("")))["entries"] as? [[String: Any]] ?? []).first { $0["name"] as? String == "deploy.key" } ?? [:]
    try require(entry["sensitive"] as? Bool == true, "列表里敏感名字的链接：\(entry)")
    try require(f.error(try x.rpc("fs_stat", ["scope": x.scope, "path": "deploy.key", "hash": true])) == "sensitive", "敏感名字的链接可取哈希")
    try require((try x.get(["v": 1, "scope": x.scope, "path": "deploy.key"]).header["error"] as? [String: Any])?["code"] as? String == "sensitive", "敏感名字的链接可下载")
    try require(f.error(try x.put(["v": 1, "op": "save", "scope": x.scope, "path": "deploy.key", "size": 1, "sha256": sha256Hex(Data("x".utf8)),
                                   "expect": ["mtime_ns": 1, "size": 1, "sha256": String(repeating: "0", count: 64)]], Data("x".utf8))) == "sensitive", "敏感名字的链接可保存")
    try require(f.error(try x.put(["v": 1, "op": "create", "scope": x.scope, "path": "", "name": ".kitestring-\(UUID().uuidString.lowercased()).tmp", "size": 1, "sha256": sha256Hex(Data("x".utf8))], Data("x".utf8))) == "invalid_path", "保留前缀可用作文件名")
    let made = try f.result(x.put(["v": 1, "op": "create", "scope": x.scope, "path": "", "name": "plain.txt", "size": 1, "sha256": sha256Hex(Data("p".utf8))], Data("p".utf8)))
    try require(made["path"] as? String == "plain.txt" && getxattr(x.proj + "/plain.txt", "com.kitestring.temp", nil, 0, 0, 0) < 0, "新建的文件带着临时标记")
    let s = try f.result(x.rpc("fs_stat", ["scope": x.scope, "path": "plain.txt", "hash": true]))
    _ = try f.result(x.put(["v": 1, "op": "save", "scope": x.scope, "path": "plain.txt", "size": 1, "sha256": sha256Hex(Data("q".utf8)),
                            "expect": ["mtime_ns": s["mtime_ns"]!, "size": s["size"]!, "sha256": s["sha256"]!]], Data("q".utf8)))
    try require(getxattr(x.proj + "/plain.txt", "com.kitestring.temp", nil, 0, 0, 0) < 0 && x.temps(x.proj).isEmpty, "保存后的文件带着临时标记或留下提交名")
}

// MARK: models (0.10.0)

test("transcript：Claude 记录带 model/effort，/model 与 /effort 的输出成为带结果的 note") {
    let records: [[String: Any]] = [
        ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "你好"]]]],
        ["type": "assistant", "effort": "high", "perTurnEffort": "high", "requestedModel": "claude-opus-5-5",
         "message": ["role": "assistant", "model": "claude-opus-5-5", "content": [["type": "text", "text": "回答一"], ["type": "tool_use", "name": "Bash", "input": ["command": "ls"]]]]],
        ["type": "user", "message": ["role": "user", "content": "<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>sonnet</command-args>"]],
        ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Set model to `Sonnet 5.5` and saved as your default for new sessions</local-command-stdout>"]],
        ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Set effort level to low (saved as your default for new sessions): Quick, straightforward implementation</local-command-stdout>"]],
        ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Kept model as `Fable 5.1`</local-command-stdout>"]],
        ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>Effort level set to auto</local-command-stdout>"]],
        ["type": "user", "message": ["role": "user", "content": "<local-command-stdout>已清空</local-command-stdout>"]],
        ["type": "assistant", "effort": "low", "message": ["role": "assistant", "model": "<synthetic>", "content": [["type": "text", "text": "本地生成"]]]],
    ]
    let jsonl = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
    let out = TranscriptProbe.parse(agent: "claude", jsonl: jsonl)
    try require(out.count == 10, "条数：\(out.count) \(out.map { $0["role"] as? String ?? "" })")
    try require(out[0]["model"] == nil && out[0]["effort"] == nil, "用户记录不带 model")
    try require(out[1]["model"] as? String == "claude-opus-5-5" && out[1]["effort"] as? String == "high", "回复带 model/effort：\(out[1])")
    try require(out[2]["model"] as? String == "claude-opus-5-5" && out[2]["role"] as? String == "tool", "工具调用也带本回合的 model：\(out[2])")
    try require(out[3]["text"] as? String == "/model sonnet" && out[3]["model_name"] == nil, "命令本身是 user 条目")
    try require(out[4]["role"] as? String == "note" && out[4]["model_name"] as? String == "Sonnet 5.5" && out[4]["effort"] == nil, "/model 的输出：\(out[4])")
    try require(out[5]["role"] as? String == "note" && out[5]["effort"] as? String == "low" && out[5]["model_name"] == nil, "/effort 的输出：\(out[5])")
    try require(out[6]["model_name"] as? String == "Fable 5.1", "Kept model as：\(out[6])")
    try require(out[7]["effort"] as? String == "auto", "Effort level set to auto：\(out[7])")
    try require(out[8]["model_name"] == nil && out[8]["effort"] == nil, "无关输出不带结果")
    try require(out[9]["model"] == nil && out[9]["effort"] as? String == "low", "<synthetic> 不算模型：\(out[9])")
    let detail = TranscriptProbe.parse(agent: "claude", jsonl: jsonl, detail: true)
    try require(detail.filter { $0["role"] as? String == "tool" }.first?["model"] as? String == "claude-opus-5-5", "detail 模式的工具行也带 model")
}

test("feedback：手机的反馈存成本机私有文件，只收代码与耗时，vibeterm feedback 列出与查看") {
    let f = try Fixture()
    let session = UUID().uuidString
    let events: [[String: Any]] = [["t": 1_760_000_000, "kind": "connect", "code": "attached", "ms": 820], ["t": 1_760_000_100, "kind": "dictation", "code": "final"]]
    let saved = try f.result(f.rpc("feedback", ["category": "bug", "text": "停止录音后很久才出字\n第二行",
        "context": ["app_version": "0.2.0", "build": "31", "os": "iOS 26.1", "device": "iPhone16,1", "secret": "x"],
        "session": session, "events": events]))
    let id = saved["id"] as? String ?? ""
    let path = f.root + "/state/feedback/" + id + ".json"
    var info = stat()
    try require(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600, "反馈文件私有：\(path)")
    let record = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any] ?? [:]
    try require(record["text"] as? String == "停止录音后很久才出字\n第二行" && record["category"] as? String == "bug" && record["session"] as? String == session.lowercased(), "内容：\(record)")
    try require((record["context"] as? [String: String]) == ["app_version": "0.2.0", "build": "31", "os": "iOS 26.1", "device": "iPhone16,1"], "只留已知的版本字段：\(record["context"] ?? "")")
    try require((record["events"] as? [[String: Any]])?.count == 2 && (record["events"] as? [[String: Any]])?.first?["ms"] as? Int == 820, "诊断记录：\(record["events"] ?? "")")
    for bad: [String: Any] in [["text": "  "], ["text": "x", "category": "rant"], ["text": String(repeating: "长", count: 5001)],
                               ["text": "x", "events": [["t": 1, "kind": "connect", "code": "Has Space"]]], ["text": "x", "session": "../x"],
                               ["text": "x", "context": ["os": String(repeating: "o", count: 81)]]] {
        try require(f.error(try f.rpc("feedback", bad)) == "bad_request", "应拒收：\(bad.keys.sorted())")
    }
    let list = try run(f.host, ["feedback"], env: f.env)
    try require(list.code == 0 && list.out.contains(id) && list.out.contains("问题  停止录音后很久才出字（附 2 条诊断）"), "列表：\(list.out)")
    let shown = try run(f.host, ["feedback", "show", id], env: f.env)
    try require(shown.code == 0 && shown.out.contains("\"build\" : \"31\""), "查看一条：\(shown.out)")
    try require(try run(f.host, ["feedback", "show", "../../x"], env: f.env).code != 0, "编号不能越出反馈目录")
}

test("dictate：会话最近的对话文字作为听写上下文（只取用户与回复、去掉工具、最新 800 字）") {
    let filler = String(repeating: "旧", count: 900)
    let records: [[String: Any]] = [
        ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": filler]]]],
        ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "Kestrelwood 的订单"]]]],
        ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "已查到\n\n  Taller 2 的排产"], ["type": "tool_use", "name": "Bash", "input": ["command": "secret-tool-output"]]]]],
    ]
    let jsonl = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
    let context = TranscriptProbe.dictationContext(agent: "claude", jsonl: jsonl)
    try require(context.hasSuffix("Kestrelwood 的订单 已查到 Taller 2 的排产"), "最新的对话在末尾、空白合并：\(context.suffix(60))")
    try require(context.count == 800 && context.hasPrefix("旧"), "最多 800 字：\(context.count)")
    try require(!context.contains("secret-tool-output"), "不含工具调用")
    try require(TranscriptProbe.dictationContext(agent: "claude", jsonl: "").isEmpty, "空记录没有上下文")
}

test("transcript：Codex 的 turn_context / thread_settings_applied 给之后的回复打上 model/effort") {
    let records: [[String: Any]] = [
        ["timestamp": "2026-10-14T06:00:00Z", "type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_settings": ["model": "gpt-6-astra", "reasoning_effort": "high"]]],
        ["timestamp": "2026-10-14T06:00:01Z", "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "跑测试"]]]],
        ["timestamp": "2026-10-14T06:00:02Z", "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "通过。"]]]],
        ["timestamp": "2026-10-14T06:01:00Z", "type": "turn_context", "payload": ["model": "gpt-6-luna", "effort": "low", "cwd": "/x"]],
        ["timestamp": "2026-10-14T06:01:01Z", "type": "response_item", "payload": ["type": "function_call", "name": "shell", "arguments": "{\"cmd\":\"ls\"}", "call_id": "c1"]],
        ["timestamp": "2026-10-14T06:01:02Z", "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "列好了。"]]]],
        ["timestamp": "2026-10-14T06:01:03Z", "type": "turn_context", "payload": ["model": 5, "effort": "Bad Value"]],
        ["timestamp": "2026-10-14T06:01:04Z", "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "仍是上一回合的设置"]]]],
    ]
    let jsonl = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
    let out = TranscriptProbe.parse(agent: "codex", jsonl: jsonl)
    try require(out.count == 5, "条数：\(out.count) \(out.map { $0["role"] as? String ?? "" })")
    try require(out[0]["role"] as? String == "user" && out[0]["model"] == nil, "用户条目不带 model")
    try require(out[1]["model"] as? String == "gpt-6-astra" && out[1]["effort"] as? String == "high", "thread_settings_applied 之后的回复：\(out[1])")
    try require(out[2]["role"] as? String == "tool" && out[2]["model"] as? String == "gpt-6-luna" && out[2]["effort"] as? String == "low", "turn_context 之后的工具行：\(out[2])")
    try require(out[3]["model"] as? String == "gpt-6-luna" && out[3]["effort"] as? String == "low", "turn_context 之后的回复：\(out[3])")
    try require(out[4]["model"] as? String == "gpt-6-luna" && out[4]["effort"] as? String == "low", "非法值不覆盖：\(out[4])")
}

test("models：Claude 给别名、档位、settings.json 的默认与本会话用过的模型；Codex 读自己的目录与 config.toml", requiresTmux: true) {
    let f = try Fixture()
    try FileManager.default.createDirectory(atPath: f.home + "/.claude", withIntermediateDirectories: true)
    try "{\"model\":\"opus\",\"effortLevel\":\"high\",\"env\":{\"SECRET_TOKEN\":\"do-not-leak\"}}".write(toFile: f.home + "/.claude/settings.json", atomically: true, encoding: .utf8)
    let made = try f.create()
    let id = made["id"] as! String
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-555555555577"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-m", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let body = """
    {"type":"attachment","attachment":{"type":"model","identity":{"modelId":"claude-opus-5-5","marketingName":"Opus 5.5","knowledgeCutoff":"June 2026"}}}
    {"type":"assistant","message":{"role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"x"}]}}
    {"type":"attachment","attachment":{"type":"model","identity":{"modelId":"claude-sonnet-5-5","marketingName":"Sonnet 5.5","knowledgeCutoff":"June 2026"}}}
    {"type":"attachment","attachment":{"type":"model","identity":{"modelId":"claude-opus-5-5","marketingName":"Opus 5.5","knowledgeCutoff":"June 2026"}}}

    """
    try body.write(toFile: f.home + "/.claude/projects/-tmp-m/\(sid).jsonl", atomically: true, encoding: .utf8)
    let r = try f.result(f.rpc("models", ["id": id]))
    try require(r["agent"] as? String == "claude" && r["source"] as? String == "builtin" && r["persists"] as? Bool == true, "基本字段：\(r)")
    let ids = (r["models"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
    try require(ids.first == "default" && ids.contains("opus") && ids.contains("sonnet") && ids.contains("opusplan"), "Claude 别名：\(ids)")
    let efforts = (r["efforts"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
    try require(efforts == ["low", "medium", "high", "xhigh", "max", "auto"], "档位：\(efforts)")
    let defaults = r["default"] as? [String: Any]
    try require(defaults?["model"] as? String == "opus" && defaults?["effort"] as? String == "high", "settings.json 默认：\(String(describing: defaults))")
    let seen = (r["seen"] as? [[String: Any]])?.map { "\($0["id"] as? String ?? "")=\($0["name"] as? String ?? "")" } ?? []
    try require(seen == ["claude-opus-5-5=Opus 5.5", "claude-sonnet-5-5=Sonnet 5.5"], "本会话用过（最新在前、去重）：\(seen)")
    let reordered = body + #"{"attachment": {"identity": {"marketingName": "Opus New", "modelId": "claude-opus-5-5"}, "type": "model"}, "type": "attachment"}"# + "\n"
        + #"{"type":"user","identity":{"modelId":"fake","marketingName":"Not a model attachment"}}"# + "\n"
    try reordered.write(toFile: f.home + "/.claude/projects/-tmp-m/\(sid).jsonl", atomically: true, encoding: .utf8)
    let updated = try f.result(f.rpc("models", ["id": id]))["seen"] as? [[String: Any]] ?? []
    try require(updated.count == 2 && updated.first?["name"] as? String == "Opus New", "模型记录允许键重排、空白；忽略无关 identity")
    try Data(repeating: 32, count: 1024 * 1024 + 1).write(to: URL(fileURLWithPath: f.home + "/.claude/settings.json"))
    let oversized = try f.result(f.rpc("models", ["id": id]))
    try require((oversized["default"] as? [String: Any])?.isEmpty == true, "过大的设置文件不解析")

    try require(!String(decoding: try JSONSerialization.data(withJSONObject: r), as: UTF8.self).contains("do-not-leak"), "settings.json 其他内容泄露")
    try require(f.error(try f.rpc("models", ["id": "not-a-uuid"])) == "invalid_id", "非法 id")
    // Codex: the catalog cache (hidden models and bad entries skipped, picker order) and config.toml.
    try FileManager.default.createDirectory(atPath: f.home + "/.codex", withIntermediateDirectories: true)
    let cache: [String: Any] = ["fetched_at": "2026-10-14T05:00:00Z", "models": [
        ["slug": "gpt-6-luna", "display_name": "GPT-6-Luna", "visibility": "list", "priority": 4, "description": "Fast and affordable model for easier tasks.",
         "default_reasoning_level": "medium", "supported_reasoning_levels": [["effort": "low", "description": "Fast"], ["effort": "medium", "description": "Balanced"], ["effort": "BAD VALUE"]]],
        ["slug": "gpt-6-astra", "display_name": "GPT-6-Astra", "visibility": "list", "priority": 2, "default_reasoning_level": "medium",
         "supported_reasoning_levels": [["effort": "low"], ["effort": "medium"], ["effort": "high"], ["effort": "xhigh"], ["effort": "max"], ["effort": "ultra"]]],
        ["slug": "gpt-reserve", "display_name": "GPT-Reserve", "visibility": "hide", "priority": 4],
        ["slug": "bad slug!", "display_name": "Bad", "visibility": "list", "priority": 1],
    ]]
    try JSONSerialization.data(withJSONObject: cache).write(to: URL(fileURLWithPath: f.home + "/.codex/models_cache.json"))
    try "model = \"gpt-6-astra\"\nmodel_reasoning_effort = \"high\"\n\n[mcp_servers.x.env]\nOPENAI_API_KEY = \"do-not-leak\"\nmodel = \"nested\"\n".write(toFile: f.home + "/.codex/config.toml", atomically: true, encoding: .utf8)
    let codex = try f.create("codex")
    let c = try f.result(f.rpc("models", ["id": codex["id"]!]))
    let cm = c["models"] as? [[String: Any]] ?? []
    try require(c["agent"] as? String == "codex" && c["source"] as? String == "catalog" && cm.map { $0["id"] as? String ?? "" } == ["gpt-6-astra", "gpt-6-luna"], "Codex 目录（按 priority，隐藏与非法条目不列）：\(cm.map { $0["id"] as? String ?? "" })")
    try require((cm[0]["efforts"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == ["low", "medium", "high", "xhigh", "max", "ultra"] && cm[0]["default_effort"] as? String == "medium", "每个模型自己的档位：\(cm[0])")
    try require((cm[1]["efforts"] as? [[String: Any]])?.count == 2 && cm[1]["description"] as? String == "Fast and affordable model for easier tasks.", "非法档位跳过、描述保留：\(cm[1])")
    let cd = c["default"] as? [String: Any]
    try require(cd?["model"] as? String == "gpt-6-astra" && cd?["effort"] as? String == "high", "config.toml 顶层默认：\(String(describing: cd))")
    try require(!String(decoding: try JSONSerialization.data(withJSONObject: c), as: UTF8.self).contains("do-not-leak"), "config.toml 其他内容泄露")
    try require(!FileManager.default.fileExists(atPath: f.root + "/state/models"), "没有 client_version 的目录不留快照")
    let shell = try f.create("shell")
    try require(f.error(try f.rpc("models", ["id": shell["id"]!])) == "bad_request", "shell 会话应拒绝")
}

/// A Codex models_cache.json as a client writes it (synthetic; Codex's own keys that must never be
/// kept: base_instructions, model_messages, identity).
func codexModelsCache(_ version: String?, fetched: String, _ models: [(slug: String, priority: Int, efforts: [String])]) -> [String: Any] {
    var cache: [String: Any] = ["fetched_at": fetched, "etag": "W/\"x\"", "identity": "do-not-store-identity", "models": models.map { m -> [String: Any] in
        ["slug": m.slug, "display_name": m.slug, "visibility": "list", "priority": m.priority, "default_reasoning_level": "medium",
         "description": "about " + m.slug, "base_instructions": "do-not-store-instructions", "model_messages": ["template": "do-not-store-template"],
         "supported_reasoning_levels": m.efforts.map { ["effort": $0, "description": $0 + " effort"] }]
    }]
    if let version { cache["client_version"] = version }
    return cache
}
func writeCodexCache(_ cache: [String: Any], to dir: String) throws {
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: cache).write(to: URL(fileURLWithPath: dir + "/models_cache.json"), options: .atomic)
}
func codexSnapshots(_ f: Fixture) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: f.root + "/state/models")) ?? []).filter { $0.hasSuffix(".json") }.sorted()
}

test("models：Codex CLI 与 ChatGPT.app 轮流改写 models_cache.json，较新客户端的目录保留 30 天；config 的默认模型总在列表里", requiresTmux: true) {
    let f = try Fixture()
    let dir = f.home + "/.codex", snapshots = f.root + "/state/models"
    let all = ["low", "medium", "high", "xhigh", "max", "ultra"]
    let newer = codexModelsCache("0.177.1", fetched: "2026-12-11T23:00:00Z", [("gpt-6.3-astra", 1, all + ["persistent"]), ("gpt-6.2-astra", 3, all), ("gpt-6-luna", 9, ["low", "medium"])])
    let older = codexModelsCache("0.174.0", fetched: "2026-12-12T06:00:00Z", [("gpt-6.2-astra", 1, all), ("gpt-6-astra", 2, ["low", "high"]), ("gpt-6-luna", 9, ["low", "medium"])])
    try writeCodexCache(newer, to: dir)
    try "model = \"gpt-6.3-astra\"\nmodel_reasoning_effort = \"high\"\n".write(toFile: dir + "/config.toml", atomically: true, encoding: .utf8)
    let codex = try f.create("codex"), id = codex["id"] as! String
    func list() throws -> (ids: [String], models: [[String: Any]], reply: [String: Any]) {
        let r = try f.result(f.rpc("models", ["id": id]))
        let models = r["models"] as? [[String: Any]] ?? []
        return (models.map { $0["id"] as? String ?? "" }, models, r)
    }
    func snapshot() throws -> [String: Any] {
        let files = codexSnapshots(f)
        try require(files.count == 1, "一个 CODEX_HOME 一个快照：\(files)")
        return try json(String(contentsOfFile: snapshots + "/" + files[0], encoding: .utf8))
    }
    func age(_ days: Double) throws {
        var s = try snapshot()
        s["saved_at"] = Date().timeIntervalSince1970 - days * 86400
        try encoded(s).write(toFile: snapshots + "/" + codexSnapshots(f)[0], atomically: true, encoding: .utf8)
    }

    // The newer client writes: its list, and a snapshot of only the picker entries.
    var l = try list()
    try require(l.ids == ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-luna"], "0.177 的目录：\(l.ids)")
    var s = try snapshot()
    try require(s["client_version"] as? String == "0.177.1" && s["fetched_at"] as? String == "2026-12-11T23:00:00Z"
                && (s["models"] as? [[String: Any]])?.first?["priority"] as? Int == 1, "快照记下客户端版本、时间与条目：\(s)")
    let stored = try String(contentsOfFile: snapshots + "/" + codexSnapshots(f)[0], encoding: .utf8)
    try require(!stored.contains("do-not-store") && !stored.contains("etag"), "快照不存 Codex 的指令、模板、身份：\(stored)")
    try require(l.models.allSatisfy { $0["priority"] == nil }, "回复不新增 priority 字段：\(l.models)")
    let fromNewer = l.models

    // The older client rewrites the cache: the newer client's list stays (with its fetched_at).
    try writeCodexCache(older, to: dir)
    l = try list()
    try require(l.ids == ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-luna"] && NSArray(array: l.models).isEqual(to: fromNewer)
                && l.reply["fetched_at"] as? String == "2026-12-11T23:00:00Z", "旧客户端改写后仍列新目录：\(l.ids) \(l.reply["fetched_at"] ?? "")")
    try require(try snapshot()["client_version"] as? String == "0.177.1", "旧客户端不覆盖快照")

    // A still newer client: the live cache wins and the snapshot follows it.
    try writeCodexCache(codexModelsCache("0.178.0", fetched: "2026-12-13T00:00:00Z", [("gpt-6.4-astra", 1, all), ("gpt-6.3-astra", 2, all)]), to: dir)
    l = try list()
    try require(l.ids == ["gpt-6.4-astra", "gpt-6.3-astra"], "更新的客户端：\(l.ids)")
    s = try snapshot()
    try require(s["client_version"] as? String == "0.178.0" && (s["models"] as? [[String: Any]])?.count == 2, "快照跟到 0.178：\(s["client_version"] ?? "")")

    // Age: 29 days still holds the newer list; 31 days does not (the older live list, and the
    // older client's catalog becomes the snapshot).
    try writeCodexCache(older, to: dir)
    try age(29)
    try require(try list().ids == ["gpt-6.4-astra", "gpt-6.3-astra"], "29 天的快照仍有效")
    try age(31)
    l = try list()
    try require(l.ids == ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-astra", "gpt-6-luna"], "过期后用实时目录，默认模型补在最前：\(l.ids)")
    try require(try snapshot()["client_version"] as? String == "0.174.0", "过期的快照被实时目录替换")

    // The configured default missing from the catalog: GPT-6.3-Astra, id and name only (no
    // efforts: nothing says which levels that model supports, though -astra models are listed).
    let synthesized = l.models[0]
    try require(synthesized["name"] as? String == "GPT-6.3-Astra" && synthesized["description"] == nil && synthesized["default_effort"] == nil
                && synthesized["efforts"] == nil && synthesized.count == 2, "补上的默认模型只有 id 与名称：\(synthesized)")
    try require(l.reply["source"] as? String == "catalog" && (l.reply["default"] as? [String: Any])?["model"] as? String == "gpt-6.3-astra", "source 与默认照旧：\(l.reply)")
    // Not a gpt- id: the id is its name.
    try "model = \"o9-mini\"\n".write(toFile: dir + "/config.toml", atomically: true, encoding: .utf8)
    l = try list()
    try require(l.ids.first == "o9-mini" && l.models[0]["name"] as? String == "o9-mini" && l.models[0]["efforts"] == nil, "非 gpt- 的 id 原样作名称：\(l.models[0])")
    try "model = \"gpt-6.3-astra\"\n".write(toFile: dir + "/config.toml", atomically: true, encoding: .utf8)

    // A corrupt snapshot, then a missing one: the live list, and a fresh snapshot of it.
    try "{not json".write(toFile: snapshots + "/" + codexSnapshots(f)[0], atomically: true, encoding: .utf8)
    try require(try list().ids == ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-astra", "gpt-6-luna"], "损坏的快照不影响列表")
    try require(try snapshot()["client_version"] as? String == "0.174.0", "损坏的快照被重写")
    try FileManager.default.removeItem(atPath: snapshots)
    try writeCodexCache(newer, to: dir)
    try require(try list().ids == ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-luna"], "没有快照时用实时目录")
    try require(try snapshot()["client_version"] as? String == "0.177.1", "重新建快照")
    // A snapshot directory the helper cannot write: the live list, silently.
    try FileManager.default.removeItem(atPath: snapshots)
    try "not a directory".write(toFile: snapshots, atomically: true, encoding: .utf8)
    try writeCodexCache(older, to: dir)
    try require(try list().ids == ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6-astra", "gpt-6-luna"], "快照写不了时照旧")
    // A cache without client_version (older Codex) is listed as it is, the snapshot untouched.
    try FileManager.default.removeItem(atPath: snapshots)
    try writeCodexCache(newer, to: dir)
    _ = try list()
    try writeCodexCache(codexModelsCache(nil, fetched: "2026-12-12T07:00:00Z", [("gpt-6-luna", 1, ["low"])]), to: dir)
    try require(try list().ids == ["gpt-6.3-astra", "gpt-6-luna"], "无版本号的目录照旧列出（默认模型补上）：\(try list().ids)")
    try require(try snapshot()["client_version"] as? String == "0.177.1", "无版本号的目录不动快照")
    // A malformed version is no version (it cannot hold the list for 30 days); numbers compare as
    // numbers (0.100 > 0.99) and a pre-release tail is not compared.
    try writeCodexCache(codexModelsCache("999invalid", fetched: "2026-12-12T08:00:00Z", [("gpt-6-luna", 1, ["low"])]), to: dir)
    try require(try list().ids == ["gpt-6.3-astra", "gpt-6-luna"] && (try snapshot()["client_version"] as? String) == "0.177.1", "非法版本号当作没有")
    try FileManager.default.removeItem(atPath: snapshots)
    try writeCodexCache(codexModelsCache("0.100.0-alpha.1", fetched: "2026-12-12T09:00:00Z", [("gpt-7-astra", 1, all)]), to: dir)
    _ = try list()
    try writeCodexCache(codexModelsCache("0.99.9", fetched: "2026-12-12T10:00:00Z", [("gpt-6-luna", 1, ["low"])]), to: dir)
    try require(try list().ids == ["gpt-6.3-astra", "gpt-7-astra"], "0.100.0-alpha.1 比 0.99.9 新（默认模型补上）")
    try require(try snapshot()["client_version"] as? String == "0.100.0-alpha.1", "数值比较")

    // The reply stays within 40 models when the default is added; more than 16 levels all listed.
    try FileManager.default.removeItem(atPath: snapshots)
    let many = (0..<20).map { "e" + String(UnicodeScalar(UInt8(97 + $0))) }   // ea…et: 20 valid level ids
    try writeCodexCache(codexModelsCache("0.174.0", fetched: "2026-12-12T11:00:00Z",
                                         (1...40).map { ("gpt-5.\($0)-astra", $0, $0 == 1 ? ["BAD"] + many : ["low"]) }), to: dir)
    l = try list()
    try require(l.ids.count == 40 && l.ids.first == "gpt-6.3-astra" && l.ids[1] == "gpt-5.1-astra" && !l.ids.contains("gpt-5.40-astra"),
                "补上默认后仍 ≤ 40 条，丢掉最末一条：\(l.ids.count) \(l.ids.suffix(2))")
    try require((l.models[1]["efforts"] as? [[String: Any]])?.count == 20, "16 档以上的合法档位全部列出（非法的跳过）")
}

test("models：两个助手进程同时读到新旧两份目录，快照总落在较新客户端（按快照加锁）", requiresTmux: true) {
    let f = try Fixture()
    let dir = f.home + "/.codex"
    let newer = codexModelsCache("0.177.1", fetched: "2026-12-11T23:00:00Z", [("gpt-6.3-astra", 1, ["low"])])
    let older = codexModelsCache("0.174.0", fetched: "2026-12-12T06:00:00Z", [("gpt-6.2-astra", 1, ["low"])])
    try writeCodexCache(older, to: dir)
    let codex = try f.create("codex"), id = codex["id"] as! String
    let request = try encoded(["v": 1, "op": "models", "params": ["id": id]])
    func spawn(_ n: Int) throws -> [Process] {
        try (0..<n).map { _ in
            let p = Process(), input = Pipe()
            p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["rpc"]; p.environment = f.env
            p.standardInput = input; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run()
            try input.fileHandleForWriting.write(contentsOf: Data(request.utf8)); try input.fileHandleForWriting.close()
            return p
        }
    }
    for round in 0..<3 {
        try? FileManager.default.removeItem(atPath: f.root + "/state/models")
        // Older readers still running while newer readers start (the newer cache stays until they
        // are done, so at least they read it); then older readers again.
        try writeCodexCache(older, to: dir)
        let first = try spawn(4)
        try writeCodexCache(newer, to: dir)
        let second = try spawn(4)
        for p in second { p.waitUntilExit() }
        try writeCodexCache(older, to: dir)
        let third = try spawn(4)
        for p in first + third { p.waitUntilExit() }
        let files = codexSnapshots(f)
        try require(files.count == 1, "一个快照：\(files)")
        let s = try json(String(contentsOfFile: f.root + "/state/models/" + files[0], encoding: .utf8))
        try require(s["client_version"] as? String == "0.177.1", "第 \(round) 轮：快照是较新客户端的：\(s["client_version"] ?? "")")
        let ids = (try f.result(f.rpc("models", ["id": id]))["models"] as? [[String: Any]])?.map { $0["id"] as? String ?? "" }
        try require(ids == ["gpt-6.3-astra"], "第 \(round) 轮：旧客户端的目录在时列新目录：\(ids ?? [])")
    }
}

test("models：Codex 目录快照按 CODEX_HOME 分开") {
    let f = try Fixture(), id = try transcriptFixture(f, agent: "codex")
    let all = ["low", "medium", "high"]
    // ~/.codex: the newer client's catalog, seen first (no rollout is open, so ~/.codex is read).
    try writeCodexCache(codexModelsCache("0.177.1", fetched: "2026-12-11T23:00:00Z", [("gpt-6.3-astra", 1, all)]), to: f.home + "/.codex")
    let first = try f.result(f.rpc("models", ["id": id]))
    try require((first["models"] as? [[String: Any]])?.first?["id"] as? String == "gpt-6.3-astra", "~/.codex 的目录：\(first)")
    // Another CODEX_HOME with an older client's catalog: listed as it is, its own snapshot.
    let codexHome = f.root + "/codex home"
    try FileManager.default.createDirectory(atPath: codexHome + "/sessions/2026/12/12", withIntermediateDirectories: true)
    try writeCodexCache(codexModelsCache("0.174.0", fetched: "2026-12-12T06:00:00Z", [("gpt-6.2-astra", 1, all)]), to: codexHome)
    let rollout = codexHome + "/sessions/2026/12/12/rollout-2026-12-12T00-00-00-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee.jsonl"
    let row: [String: Any] = ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["text": "x"]]]]
    try (encoded(row) + "\n").write(toFile: rollout, atomically: true, encoding: .utf8)
    let child = try holdingProcess(rollout, environment: ["CODEX_HOME": codexHome])
    defer { child.terminate(); child.waitUntilExit() }
    for _ in 0..<40 {
        if try f.rpc("transcript", ["id": id])["ok"] as? Bool == true { break }
        usleep(100_000)
    }
    let other = try f.result(f.rpc("models", ["id": id]))
    try require((other["models"] as? [[String: Any]])?.map { $0["id"] as? String ?? "" } == ["gpt-6.2-astra"], "另一个 CODEX_HOME 不借 ~/.codex 的快照：\(other)")
    try require(codexSnapshots(f).count == 2, "两个 CODEX_HOME 两份快照：\(codexSnapshots(f))")
}

test("set_model：Claude 走 /model、/effort 文本命令并从屏幕确认；参数校验", requiresTmux: true) {
    let f = try Fixture()
    // A stand-in Claude Code: answers the two commands with its wording, rejects an unknown model.
    // Its input line is "❯ " with the typed text after it (the terminal's own echo), as Claude's.
    let script = f.home + "/fake-claude"
    let py = #"""
    #!/usr/bin/env python3
    import sys
    print("❯ Try something", flush=True)
    while True:
        print("❯ ", end="", flush=True)
        line = sys.stdin.readline()
        if not line: break
        line = line.rstrip("\n")
        if line.startswith("/model "):
            name = line.split(" ", 1)[1]
            if name == "sonnet": print("❯ " + line + "\n  ⎿  Set model to `Sonnet 5.5` and saved as your default for new sessions", flush=True)
            elif name == "fable": print("❯ " + line + "\n  ⎿  Kept model as `Fable 5.1`", flush=True)
            else: print("❯ " + line + "\n  ⎿  Unknown model '" + name + "'", flush=True)
        elif line.startswith("/effort "):
            level = line.split(" ", 1)[1]
            if level in ("low", "medium", "high"): print("❯ " + line + "\n  ⎿  Set effort level to " + level + " (saved as your default for new sessions): Quick", flush=True)
            elif level == "huge": print("❯ " + line + "\n  ⎿  Invalid argument: huge. Valid options are: low, medium, high, xhigh, max, auto", flush=True)
            else: print("❯ " + line + "\n  ⎿  Unknown effort '" + level + "' — use low, medium, high or default", flush=True)
        elif line.startswith("/fill "):
            print("\n".join("filler %d" % i for i in range(int(line.split(" ", 1)[1]))), flush=True)
        else: print("❯ " + line, flush=True)
    """#
    try py.write(toFile: script, atomically: true, encoding: .utf8)   // the literal's own indentation is already stripped
    _ = chmod(script, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_claude"] = script
    let made = try f.create()
    let id = made["id"] as! String
    func screen(_ made: [String: Any]) throws -> String {
        let name = "vt-" + (made["id"] as! String).replacingOccurrences(of: "-", with: "")
        return try f.tm(["capture-pane", "-p", "-t", "=" + name + ":0.0"]).out
    }
    for _ in 0..<50 where !(try screen(made)).contains("Try something") { usleep(100_000) }
    let both = try f.result(f.rpc("set_model", ["id": id, "model": "sonnet", "effort": "low"]))
    let applied = both["applied"] as? [String: Any]
    try require(both["verified"] as? Bool == true && both["queued"] as? Bool == false && applied?["model"] as? String == "sonnet"
                && applied?["model_name"] as? String == "Sonnet 5.5" && applied?["effort"] as? String == "low", "模型+档位：\(both)")
    try require((both["note"] as? String ?? "").contains("Set model to") && (both["note"] as? String ?? "").contains("Set effort level to low"), "note 带 Claude 原话：\(both["note"] ?? "")")
    // Build 85 (slow log: 7 of 17 switches took 5.2 s): switching back to a model whose earlier
    // confirmation sits on the top row. The answer scrolls it off as the same words arrive at the
    // bottom; comparing only the visible screen saw no new line and waited out the 5 s.
    let fakePane = "=vt-" + id.replacingOccurrences(of: "-", with: "") + ":0.0"
    func fill(_ n: Int) throws {
        _ = try f.tm(["send-keys", "-t", fakePane, "-l", "/fill \(n)"]); _ = try f.tm(["send-keys", "-t", fakePane, "Enter"])
        for _ in 0..<30 where !(try screen(made)).contains("filler \(n - 1)") { usleep(100_000) }
        usleep(200_000)
    }
    try fill(45)
    _ = try f.result(f.rpc("set_model", ["id": id, "model": "sonnet"]))
    let rows = (try screen(made)).components(separatedBy: "\n")
    // Typing the command and its Enter scroll one more line than it prints.
    if let row = rows.lastIndex(where: { $0.contains("Set model to `Sonnet") }), row > 1 { try fill(row - 1) }
    try require((try screen(made)).components(separatedBy: "\n").first?.contains("Set model to `Sonnet") == true, "准备：旧确认在第一行：\(try screen(made).prefix(200))")
    let started = Date()
    let again = try f.result(f.rpc("set_model", ["id": id, "model": "sonnet"]))
    try require(again["verified"] as? Bool == true && Date().timeIntervalSince(started) < 3,
                "切回同一个模型、旧确认刚好滚出屏幕时也认得新确认（\(String(format: "%.1f", Date().timeIntervalSince(started))) 秒）：\(again)")
    let keptModel = try f.result(f.rpc("set_model", ["id": id, "model": "fable"]))
    try require(keptModel["verified"] as? Bool == true && (keptModel["applied"] as? [String: Any])?["model_name"] as? String == "Fable 5.1", "Kept model as 也算确认：\(keptModel)")
    try require(f.error(try f.rpc("set_model", ["id": id, "model": "sonet"])) == "model_rejected", "未知模型应报 model_rejected")
    try require(f.error(try f.rpc("set_model", ["id": id, "effort": "ultra"])) == "model_rejected", "未知档位应报 model_rejected")
    try require(f.error(try f.rpc("set_model", ["id": id, "effort": "huge"])) == "model_rejected", "Claude 2.1.3xx 的 Invalid argument 也是拒绝")
    // Text already in the input box: Enter would send it with the command (measured with Claude
    // Code: "/effort high只回复 A2", both lost). Not pressed; the command erased, the draft kept.
    let pane = "=vt-" + id.replacingOccurrences(of: "-", with: "") + ":0.0"
    _ = try f.tm(["send-keys", "-t", pane, "-l", "草稿abc"])
    usleep(300_000)
    try require(f.error(try f.rpc("set_model", ["id": id, "effort": "low"])) == "input_not_empty", "输入框有字时不切换")
    usleep(300_000)
    let kept = try screen(made).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    try require(kept.trimmingCharacters(in: .whitespaces) == "❯ 草稿abc", "命令已删掉、草稿原样留在输入框：\(kept)")
    try require(!(try screen(made)).contains("❯ 草稿abc/effort"), "没有按 Enter 把两者一起发出")
    _ = try f.tm(["send-keys", "-t", pane, "C-u"])
    try require(f.error(try f.rpc("set_model", ["id": id])) == "bad_request", "缺参数")
    try require(f.error(try f.rpc("set_model", ["id": id, "model": "opus; rm -rf /"])) == "bad_request", "非法 model 字符串")
    try require(f.error(try f.rpc("set_model", ["id": id, "effort": "Low"])) == "bad_request", "非法 effort 字符串")
    try require(f.error(try f.rpc("set_model", ["id": id, "model": 3])) == "bad_request", "model 非字符串")
    let shell = try f.create("shell")
    try require(f.error(try f.rpc("set_model", ["id": shell["id"]!, "model": "opus"])) == "bad_request", "shell 会话应拒绝")
    // No answer on screen (a Claude that is busy and queues the command): typed, not verified.
    let silent = f.home + "/silent-claude"
    try "#!/usr/bin/env python3\nimport sys\nwhile True:\n    print(\"❯ \", end=\"\", flush=True)\n    if not sys.stdin.readline(): break\n"
        .write(toFile: silent, atomically: true, encoding: .utf8)
    _ = chmod(silent, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_claude"] = silent
    let quiet = try f.create()
    usleep(800_000)
    let typed = try f.result(f.rpc("set_model", ["id": quiet["id"]!, "model": "opus"]))
    try require(typed["verified"] as? Bool == false && (typed["applied"] as? [String: Any])?["model"] as? String == "opus", "无回应时如实说未确认：\(typed)")
    // 0.11.3: a Claude still starting (its input line drawn 2 s late, as under load) is waited for;
    // typed earlier, the echo would land before the prompt ("/model opus❯ ") and never be confirmed.
    let late = f.home + "/late-claude"
    try "#!/usr/bin/env python3\nimport sys, time\ntime.sleep(2)\nwhile True:\n    print(\"❯ \", end=\"\", flush=True)\n    line = sys.stdin.readline()\n    if not line: break\n    print(\"❯ \" + line.rstrip() + \"\\n  ⎿  Set model to `Opus 5.5`\", flush=True)\n"
        .write(toFile: late, atomically: true, encoding: .utf8)
    _ = chmod(late, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_claude"] = late
    let starting = try f.create()
    let waited = try f.result(f.rpc("set_model", ["id": starting["id"]!, "model": "opus"]))
    try require(waited["verified"] as? Bool == true && (waited["applied"] as? [String: Any])?["model_name"] as? String == "Opus 5.5", "等到输入行再输入：\(waited)")
    // R3 review L4: what Claude draws while it starts (before its input line) is not its answer.
    // The screen to compare against is read once the input line is there: an old 「Set model to」
    // line from the start-up must not confirm a command Claude never answered.
    let stale = f.home + "/stale-claude"
    try "#!/usr/bin/env python3\nimport sys, time\ntime.sleep(0.5)\nprint(\"  ⎿  Set model to `Old 1.0`\", flush=True)\ntime.sleep(1.5)\nwhile True:\n    print(\"❯ \", end=\"\", flush=True)\n    if not sys.stdin.readline(): break\n"
        .write(toFile: stale, atomically: true, encoding: .utf8)
    _ = chmod(stale, 0o755)
    f.env["VIBETERM_AGENT_OVERRIDE_claude"] = stale
    let restarting = try f.create()
    let unanswered = try f.result(f.rpc("set_model", ["id": restarting["id"]!, "model": "opus"]))
    try require(unanswered["verified"] as? Bool == false && (unanswered["applied"] as? [String: Any])?["model_name"] == nil,
                "启动期间画出的旧 Set model to 不算这次的确认：\(unanswered)")
    // No input line at all: input_unconfirmed, and nothing typed into the terminal.
    f.env["VIBETERM_AGENT_OVERRIDE_claude"] = "/bin/cat"
    let blank = try f.create()
    try require(f.error(try f.rpc("set_model", ["id": blank["id"]!, "model": "opus"])) == "input_unconfirmed", "没有输入行应报 input_unconfirmed")
    try require(!(try screen(blank)).contains("/model"), "没有输入行时不该往终端里打字：\(try screen(blank))")
}

test("set_model：Codex 走它的选择器——读屏找行、方向键、Enter，两步都核对；忙时不动键盘", requiresTmux: true) {
    let f = try Fixture()
    // A stand-in Codex TUI: its /model picker, two steps (plus "More reasoning…"), cursor moved
    // with the arrow keys, the confirmation line it prints, its footer while a task runs.
    let script = f.home + "/fake-codex"
    let py = #"""
    #!/usr/bin/env python3
    import sys, tty, termios, os
    models = [("GPT-6.1-Sol", "Latest workhorse model for coding and everyday work."), ("GPT-6-Astra", "Frontier intelligence for the most demanding work."),
              ("GPT-6-Sol", "Previous generation workhorse model."), ("GPT-6-Luna", "Fast and affordable model for easier tasks.")]
    efforts = [("Low", "Fast responses with lighter reasoning"), ("Medium", "Balances speed"), ("High", "Greater depth"), ("Extra high", "Extra high depth"), ("More reasoning…", "Max and Ultra consume usage limits faster")]
    more = [("Max", "Maximum reasoning depth"), ("Ultra", "Maximum reasoning with automatic task delegation")]
    current = 1
    startup = sys.argv[0].endswith("-startup")
    busy = sys.argv[0].endswith("-busy")   # the tmux server keeps its first environment: the variant is a file name
    def show(lines):
        sys.stdout.write("\033[2J\033[H" + "\r\n".join(lines) + "\r\n"); sys.stdout.flush()  # raw mode: no OPOST, so CR by hand
    def footer():
        return "  GPT-6-Astra high fast · /tmp" + ("  (0s • esc to interrupt)" if busy else "")
    nocursor = sys.argv[0].endswith("-nocursor")
    def place(row, text):   # as Codex 0.163: the cursor sits in the composer, after its text
        if not nocursor: sys.stdout.write("\033[%d;%dH" % (row, 3 + len(text))); sys.stdout.flush()
    def composer(text=""):
        # Empty, the composer shows a dimmed placeholder (SGR 2), as Codex 0.163 does.
        show(["  >_ OpenAI Codex (v0.162.1)", "› " + (text or "\033[2mAsk Codex to do anything\033[0m"), footer()]); place(2, text)
    def picker(title, rows, cursor, marker, hint):
        out = ["  " + title]
        for i, (name, desc) in enumerate(rows):
            mark = ""
            if i == marker: mark = " (current)" if title.startswith("Select Model") else " (default)"
            out.append(("› " if i == cursor else "  ") + str(i + 1) + ". " + name + mark + "   " + desc)
        out.append("  " + hint); show(out)
    state = "composer"; cursor = 0; chosen = 0; buf = ""
    def redraw():
        if state == "model": picker("Select Model and Effort", models, cursor, current, "enter select · esc back")
        elif state == "effort": picker("Select Reasoning Level for " + models[chosen][0], efforts, cursor, 1, "enter default · s session · esc back")
        else: picker("Select Reasoning Level for " + models[chosen][0], more, cursor, -1, "enter default · s session · esc back")
    def finish(level):
        global state, current
        current = chosen; state = "composer"
        slug = models[chosen][0].lower(); eff = level.lower().replace("extra high", "xhigh")
        show(["  >_ OpenAI Codex (v0.162.1)", "• Model changed to " + slug + " " + eff, "› \033[2mAsk Codex to do anything\033[0m", "  " + models[chosen][0] + " " + eff + " fast · /tmp"]); place(3, "")
    fd = sys.stdin.fileno(); old = termios.tcgetattr(fd); tty.setraw(fd)
    def rd():
        return os.read(fd, 1).decode("utf-8", "ignore")   # unbuffered, so select() below sees what is really pending
    composer()
    try:
        while True:
            ch = rd()
            if not ch: break
            if ch == "\x1b":
                import select
                nxt = rd() if select.select([fd], [], [], 0.05)[0] else ""
                if nxt == "[":
                    key = rd()
                    if state in ("model", "effort", "more"):
                        rows = models if state == "model" else efforts if state == "effort" else more
                        if key == "B": cursor = min(cursor + 1, len(rows) - 1)
                        if key == "A": cursor = max(cursor - 1, 0)
                        redraw()
                    continue
                state = "composer"; buf = ""; composer(); continue
            if ch in ("\r", "\n"):
                if state == "composer":
                    if buf.strip() == "/model" and startup: state = "startup"; show(["Waiting for startup", "esc to interrupt"])
                    elif buf.strip() == "/model": state = "model"; cursor = current; redraw()
                    else: composer()
                    buf = ""
                elif state == "model": chosen = cursor; state = "effort"; cursor = 1; redraw()
                elif state == "effort":
                    if cursor == 4: state = "more"; cursor = 0; redraw()
                    else: finish(efforts[cursor][0])
                elif state == "more": finish(more[cursor][0])
                continue
            if state == "composer": buf += ch; composer(buf)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
    """#
    try py.write(toFile: script, atomically: true, encoding: .utf8)   // the literal's own indentation is already stripped
    _ = chmod(script, 0o755)
    func screen(_ made: [String: Any]) throws -> String {
        let name = "vt-" + (made["id"] as! String).replacingOccurrences(of: "-", with: "")
        return try f.tm(["capture-pane", "-p", "-t", "=" + name + ":0.0"]).out
    }
    f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
    let made = try f.create("codex")
    let id = made["id"] as! String
    for _ in 0..<30 where !(try screen(made)).contains("Ask Codex") { usleep(100_000) }
    let r = try f.result(f.rpc("set_model", ["id": id, "model": "gpt-6-luna", "effort": "xhigh"]))
    let applied = r["applied"] as? [String: Any]
    try require(r["verified"] as? Bool == true && applied?["model"] as? String == "gpt-6-luna" && applied?["effort"] as? String == "xhigh"
                && applied?["model_name"] as? String == "GPT-6-Luna", "Luna + extra high：\(r)")
    try require((r["note"] as? String) == "Model changed to gpt-6-luna xhigh", "note 是 Codex 的确认行：\(r["note"] ?? "")")
    let ultra = try f.result(f.rpc("set_model", ["id": id, "model": "gpt-6.1-sol", "effort": "ultra"]))
    try require(ultra["verified"] as? Bool == true && (ultra["applied"] as? [String: Any])?["effort"] as? String == "ultra" && (ultra["applied"] as? [String: Any])?["model"] as? String == "gpt-6.1-sol", "More reasoning… 下的 Ultra：\(ultra)")
    let keep = try f.result(f.rpc("set_model", ["id": id, "effort": "low"]))
    try require((keep["applied"] as? [String: Any])?["model"] as? String == "gpt-6.1-sol" && (keep["applied"] as? [String: Any])?["effort"] as? String == "low", "只改档位：模型取当前行：\(keep)")
    try require(f.error(try f.rpc("set_model", ["id": id, "model": "gpt-9-nova", "effort": "low"])) == "model_not_listed", "不在列表里的模型")
    usleep(300_000)
    let after = try screen(made)
    try require(after.contains("Ask Codex to do anything") && !after.contains("Select Model"), "拒绝后选择器已退出：\(after)")
    // Busy Codex: nothing is typed (Esc would interrupt it).
    try FileManager.default.copyItem(atPath: script, toPath: script + "-busy")
    f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script + "-busy"
    let busy = try f.create("codex")
    for _ in 0..<30 where !(try screen(busy)).contains("Ask Codex") { usleep(100_000) }
    try require(f.error(try f.rpc("set_model", ["id": busy["id"]!, "model": "gpt-6-luna", "effort": "low"])) == "agent_busy", "忙时应报 agent_busy")
    let busyScreen = try screen(busy)
    try require(busyScreen.contains("Ask Codex to do anything") && !busyScreen.contains("/model"), "忙时没有输入任何字：\(busyScreen)")
    try FileManager.default.copyItem(atPath: script, toPath: script + "-startup")
    f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script + "-startup"
    let startup = try f.create("codex")
    for _ in 0..<30 where !(try screen(startup)).contains("Ask Codex") { usleep(100_000) }
    let began = ProcessInfo.processInfo.systemUptime
    try require(f.error(try f.rpc("set_model", ["id": startup["id"]!, "model": "gpt-6-luna"])) == "picker_unavailable", "持续启动必须有界返回")
    let elapsed = ProcessInfo.processInfo.systemUptime - began
    try require(elapsed >= 9 && elapsed < 15, "启动等待不能滑动延长：\(elapsed)")
    try require(try screen(startup).contains("Waiting for startup"), "超时不向正在启动的 agent 发送 Esc")
    // 0.11.4: text the user has in Codex's composer is never sent with /model (nothing is typed),
    // the dimmed placeholder is not text, and with the cursor off the composer nothing is typed.
    f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script
    let drafted = try f.create("codex")
    for _ in 0..<30 where !(try screen(drafted)).contains("Ask Codex") { usleep(100_000) }
    let draftPane = "=vt-" + (drafted["id"] as! String).replacingOccurrences(of: "-", with: "") + ":0.0"
    _ = try f.tm(["send-keys", "-t", draftPane, "-l", "draft abc"])
    for _ in 0..<30 where !(try screen(drafted)).contains("› draft abc") { usleep(100_000) }
    try require(f.error(try f.rpc("set_model", ["id": drafted["id"]!, "model": "gpt-6-luna", "effort": "low"])) == "input_not_empty", "输入框有字时不切换")
    usleep(300_000)
    let draftScreen = try screen(drafted)
    try require(draftScreen.contains("› draft abc") && !draftScreen.contains("/model") && !draftScreen.contains("Select Model"), "草稿原样留着、没有输入 /model：\(draftScreen)")
    try FileManager.default.copyItem(atPath: script, toPath: script + "-nocursor")
    f.env["VIBETERM_AGENT_OVERRIDE_codex"] = script + "-nocursor"
    let away = try f.create("codex")
    for _ in 0..<30 where !(try screen(away)).contains("Ask Codex") { usleep(100_000) }
    try require(f.error(try f.rpc("set_model", ["id": away["id"]!, "model": "gpt-6-luna"])) == "input_unconfirmed", "光标不在输入框：input_unconfirmed")
    try require(!(try screen(away)).contains("/model"), "光标不在输入框时不打字：\(try screen(away))")

}

// MARK: Stage B3 (commercial audit 2026-10-21): K5 M1–M5 M7 M9 M10 S-1 S-2 S-4 S-5 S-6

test("K5：非 POSIX 登录 shell（fish、tcsh）由 /bin/zsh 启动 agent，\"$@\" 参数原样，PATH 取自用户自己的 shell") {
    let f = try Fixture()
    // POSIX shells keep the launch exactly as before.
    let zsh = businessShellLaunch(agentLaunchCommand(agent: "claude", login: false), arguments: ["--settings", "x y"], shell: "/bin/zsh")
    try require(zsh.executable == "/bin/zsh" && zsh.arguments == ["-l", "-i", "-c", "exec claude \"$@\"", "vibeterm", "--settings", "x y"], "zsh 启动方式被改动：\(zsh)")
    try require(businessShellLaunch("x", shell: "/opt/homebrew/bin/bash").executable == "/opt/homebrew/bin/bash", "bash 应直接启动")
    // A fake fish: understands only `-l -c '<printenv PATH>'`, as a non-POSIX shell would refuse "$@".
    let bin = f.root + "/user bin", fish = f.root + "/fish"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    try "#!/bin/sh\nprintf 'agent:'; for a in \"$@\"; do printf '[%s]' \"$a\"; done; printf '\\n'\n".write(toFile: bin + "/claude", atomically: true, encoding: .utf8)
    _ = chmod(bin + "/claude", 0o755)
    try """
    #!/bin/sh
    printf 'fish greeting\\n'
    if [ "$1" = -l ] && [ "$2" = -c ] && [ "$3" = '/usr/bin/printenv PATH' ]; then printf '%s\\n' '\(bin):/usr/bin:/bin'; exit 0; fi
    echo "fish: \\$@ is not supported" >&2; exit 127
    """.write(toFile: fish, atomically: true, encoding: .utf8)
    _ = chmod(fish, 0o755)
    let launch = businessShellLaunch(agentLaunchCommand(agent: "claude", login: false), arguments: ["--permission-mode", "auto", "a'b $HOME"], shell: fish)
    try require(launch.executable == "/bin/zsh" && launch.arguments.first == "-l" && launch.arguments.contains(fish), "fish 用户没有改由 /bin/zsh 启动：\(launch)")
    try require(!launch.arguments[2].contains(fish) && !launch.arguments[2].contains("auto"), "用户数据进入了命令文本")
    let env = ["HOME": f.home, "PATH": "/usr/bin:/bin"]
    let r = try command(launch.executable, launch.arguments, environment: env, timeout: 20)
    try require(r.code == 0 && r.out.contains("agent:[--permission-mode][auto][a'b $HOME]"), "fish 用户的 agent 没有按参数启动：\(r.out) \(r.err)")
    // tcsh: -l only on its own, so the PATH probe runs without it.
    let tcsh = f.root + "/tcsh"
    try "#!/bin/sh\n[ \"$1\" = -c ] && [ \"$2\" = '/usr/bin/printenv PATH' ] && { printf '%s\\n' '\(bin):/usr/bin:/bin'; exit 0; }\nexit 1\n".write(toFile: tcsh, atomically: true, encoding: .utf8)
    _ = chmod(tcsh, 0o755)
    let t = businessShellLaunch("exec claude \"$@\"", arguments: ["one"], shell: tcsh)
    let tr = try command(t.executable, t.arguments, environment: env, timeout: 20)
    try require(tr.code == 0 && tr.out.contains("agent:[one]"), "tcsh 用户的 agent 没有启动：\(tr.out) \(tr.err)")
    try require(interactiveShellArguments("/bin/tcsh") == ["-l"] && interactiveShellArguments("/opt/homebrew/bin/fish") == ["-l", "-i"], "shell 会话参数")
    // A user shell that reports nothing usable leaves zsh's own login PATH.
    let broken = f.root + "/nu"
    try "#!/bin/sh\nexit 1\n".write(toFile: broken, atomically: true, encoding: .utf8); _ = chmod(broken, 0o755)
    let b = businessShellLaunch("printf '%s' \"$PATH\"", shell: broken)
    let br = try command(b.executable, b.arguments, environment: env, timeout: 20)
    try require(br.code == 0 && br.out.contains("/usr/bin"), "用户 shell 失败时 PATH 被清空：\(br.out)")
}

test("M1：tmux.conf 的 @vibeterm-config 标记决定原生滚动；无标记的旧配置在整张表里核对绑定（tmux 3.7 起不再按键打印）", requiresTmux: true) {
    let f = try Fixture()
    // Not running: the installed file decides; a marked config needs only the marker and two options.
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "旧 v2 配置不应启用")
    try ("# VibeTerm managed tmux config v3\nset -g remain-on-exit on\nset -g exit-empty off\n" + nativeScrollMarkedLines.joined(separator: "\n") + "\n").write(toFile: f.config, atomically: true, encoding: .utf8)
    let marked = try f.result(f.rpc("hello"))
    try require(marked["native_scroll"] as? Bool == true && marked["tmux_config_marker"] as? Bool == true, "带标记的配置未启用：\(marked)")
    // Running: the server's own values decide.
    try require(try run(f.host, ["start"], env: f.env).code == 0, "start 失败")
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == true, "运行中的带标记配置未启用")
    _ = try f.tm(["set-option", "-g", "assume-paste-time", "1"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "粘贴猜测打开时不应启用")
    _ = try f.tm(["set-option", "-g", "assume-paste-time", "0"])
    _ = try f.tm(["set-option", "-g", "@vibeterm-config", "2"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "旧版本标记不应启用")
    // No marker at all: the old line-by-line check, on the whole tables.
    _ = try f.tm(["set-option", "-gu", "@vibeterm-config"])
    let legacy = try f.result(f.rpc("hello"))
    try require(legacy["native_scroll"] as? Bool == false && legacy["tmux_config_marker"] as? Bool == false, "无标记且无绑定仍启用")
    let wheel = f.root + "/legacy.conf"
    try ([nativeScrollWheelBinding, nativeScrollWheelDownBinding, "bind -T copy-mode User0 send-keys -X cancel", "bind -T copy-mode-vi User0 send-keys -X cancel"].joined(separator: "\n") + "\n").write(toFile: wheel, atomically: true, encoding: .utf8)
    _ = try f.tm(["source-file", wheel])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == true, "旧配置绑定齐全时未启用（tmux \(try f.tm(["-V"]).out)）")
    _ = try f.tm(["bind-key", "-T", "copy-mode", "User0", "select-pane", "-t", "nowhere", ";", "send-keys", "-X", "cancel"])
    try require(try f.result(f.rpc("hello"))["native_scroll"] as? Bool == false, "旧配置退出键被改写仍启用")
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
    let doctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    let conf = doctor.first { $0["id"] as? String == "tmux_conf" } ?? [:]
    try require((conf["message"] as? String ?? "").contains("@vibeterm-config"), "doctor 没有提示缺少标记：\(conf)")
}

test("M2：create 在 tmux 里等待时 hello/list 不等状态锁；close 结束 tmux 时也不占锁") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let stub = f.env["VIBETERM_TMUX_BIN"]!, created = f.root + "/created", slow = f.root + "/slow"
    try """
    #!/bin/sh
    case "$*" in
      *show-options*) echo off; echo "123 3.6a" ;;
      *display-message*) echo 123 ;;
      *-V*) echo 'tmux 3.6a' ;;
      *new-session*)
        while [ "$#" -gt 0 ]; do
          if [ "$1" = '-s' ]; then printf '%s\\n' "$2" >> '\(created)'; break; fi
          shift
        done
        sleep 7 ;;
      *has-session*) [ -f '\(slow)' ] && sleep 6; exit 0 ;;
      *kill-session*) exit 0 ;;
      *list-panes*)
        printf '123\\tvt-11111111222243338444555555555555\\t123\\t\(getpid())\\t0\\t0\\t%%0\\t0\\t120x40\\n'
        [ -f '\(created)' ] && printf '123\\t%s\\t124\\t99999999\\t0\\t0\\t%%1\\t0\\t120x40\\n' "$(tail -1 '\(created)')" ;;
      *) exit 1 ;;
    esac
    """.write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755)
    try require(try run(stub, ["-V"], env: f.env).code == 0, "tmux fixture warm-up failed")
    let input = try encoded(["v": 1, "op": "create", "request_id": "slow-create", "params": ["agent": "claude", "cwd": f.home]])
    let p = Process(), stdin = Pipe(), stdout = Pipe()
    p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["rpc"]; p.environment = f.env
    p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
    try p.run(); stdin.fileHandleForWriting.write(Data(input.utf8)); try stdin.fileHandleForWriting.close()
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: created) { usleep(50_000) }
    try require(FileManager.default.fileExists(atPath: created), "create 没有进入 new-session")
    let began = Date()
    let hello = try f.rpc("hello"), list = try f.rpc("list")
    let elapsed = Date().timeIntervalSince(began)
    try require(hello["ok"] as? Bool == true && list["ok"] as? Bool == true, "create 进行中 hello/list 失败：\(hello) \(list)")
    try require(elapsed < 4.5, "hello/list 等了 \(elapsed) s（状态锁被 create 占着）")
    let listed = (try f.result(list))["sessions"] as? [[String: Any]] ?? []
    try require(listed.count == 1, "正在创建的会话不应出现在列表里：\(listed)")
    // A retry of the same request waits for the original instead of starting a second agent.
    let retry = try f.result(f.rpc("create", ["agent": "claude", "cwd": f.home], id: "slow-create"))
    let response = try json(String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    p.waitUntilExit()
    let first = try f.result(response)
    try require(retry["replayed"] as? Bool == true && retry["id"] as? String == first["id"] as? String && retry["state"] as? String == "running", "重试没有等到原会话：\(retry)")
    try require(try String(contentsOfFile: created, encoding: .utf8).split(separator: "\n").count == 1, "重复启动 agent")
    // close: has-session hangs 6 s; meanwhile list still answers at once.
    try "".write(toFile: slow, atomically: true, encoding: .utf8)
    let closer = Process(), closeIn = Pipe()
    closer.executableURL = URL(fileURLWithPath: f.host); closer.arguments = ["rpc"]; closer.environment = f.env
    closer.standardInput = closeIn; closer.standardOutput = FileHandle.nullDevice; closer.standardError = FileHandle.nullDevice
    try closer.run()
    closeIn.fileHandleForWriting.write(Data(try encoded(["v": 1, "op": "close", "params": ["id": first["id"]!, "confirm_number": first["number"]!]]).utf8))
    try closeIn.fileHandleForWriting.close()
    usleep(800_000)
    let t0 = Date()
    try require(try f.rpc("list")["ok"] as? Bool == true, "close 进行中 list 失败")
    try require(Date().timeIntervalSince(t0) < 4.5, "close 进行中 list 等锁")
    closer.waitUntilExit()
}

test("M3：状态损坏或格式更新时 hello 仍返回 host_id 与诊断，不等写锁") {
    let f = try Fixture(); _ = try transcriptFixture(f)
    let path = f.root + "/state/sessions.json"
    try "broken".write(toFile: path, atomically: true, encoding: .utf8)
    try encoded(["host_id": "11111111-2222-4333-8444-555555555555", "created_at": "2026-09-30T00:00:00Z"]).write(toFile: f.root + "/state/host.json", atomically: true, encoding: .utf8)
    let fd = open(f.root + "/state/state.lock", O_CREAT | O_RDWR, 0o600)
    try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "测试无法持有状态锁")
    defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
    let began = Date()
    let hello = try f.result(f.rpc("hello"))
    try require(Date().timeIntervalSince(began) < 4, "hello 等了状态锁")
    let state = hello["state"] as? [String: Any] ?? [:]
    try require(hello["host_id"] as? String == "11111111-2222-4333-8444-555555555555" && state["ok"] as? Bool == false && state["error_code"] as? String == "state_corrupt", "损坏状态的 hello：\(hello)")
    try require(try String(contentsOfFile: path, encoding: .utf8) == "broken", "hello 改了状态文件")
}

test("M4：多代备份（最近 5 份）、较新格式只读并报告、repair 从任一好备份恢复", requiresTmux: true) {
    let f = try Fixture()
    for _ in 0..<8 { _ = try f.create() }
    let dir = f.root + "/state/backups", path = f.root + "/state/sessions.json"
    var backups = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix("sessions-") }.sorted()
    try require(backups.count == 5, "备份份数：\(backups)")
    try require(backups.allSatisfy { $0.range(of: #"\Asessions-\d{8}T\d{6}\.\d{3}Z-[0-9a-f]{8}\.json\z"#, options: .regularExpression) != nil }, "备份命名：\(backups)")
    // Primary and .bak both damaged: list still reads the newest good generation; repair restores it.
    try "broken".write(toFile: path, atomically: true, encoding: .utf8)
    try "broken".write(toFile: path + ".bak", atomically: true, encoding: .utf8)
    let listed = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(listed.count >= 7, "没有从备份代读到会话：\(listed.count)")
    // Only the oldest generation is good.
    for name in backups.dropFirst() { try "broken".write(toFile: dir + "/" + name, atomically: true, encoding: .utf8) }
    try require(try run(f.host, ["repair"], env: f.env).code == 0, "repair 没能从最老的一代恢复")
    let restored = try json(String(contentsOfFile: path, encoding: .utf8))
    try require((restored["sessions"] as? [Any])?.count ?? 0 >= 3, "恢复的内容不对")
    try require(try FileManager.default.contentsOfDirectory(atPath: f.root + "/state").contains { $0.hasPrefix("sessions.json.corrupt-") }, "损坏文件没有留存")
    // A newer helper's state: readable, never written back.
    var newer = restored; newer["schema"] = 2; newer["future_field"] = ["x": 1]
    try encoded(newer).write(toFile: path, atomically: true, encoding: .utf8)
    let before = try Data(contentsOf: URL(fileURLWithPath: path))
    try require(try f.rpc("list")["ok"] as? Bool == true, "较新格式不能只读")
    let sessions = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    let first = sessions.first ?? [:]
    try require(try Data(contentsOf: URL(fileURLWithPath: path)) == before, "较新格式文件被 list 改动")
    try require(f.error(try f.rpc("rename", ["id": first["id"] ?? "", "title": "x"])) == "state_newer", "较新格式被改写")
    try require(try Data(contentsOf: URL(fileURLWithPath: path)) == before, "较新格式文件被 rename 改动")
    try require(f.error(try f.rpc("create", ["agent": "claude", "cwd": f.home, "allow_background_server": true])) == "state_newer", "较新格式下仍能新建")
    try require(try Data(contentsOf: URL(fileURLWithPath: path)) == before, "较新格式文件被改动：\(String(decoding: before, as: UTF8.self)) → \(try String(contentsOfFile: path, encoding: .utf8))")
    let hello = try f.result(f.rpc("hello"))
    let state = hello["state"] as? [String: Any] ?? [:]
    try require(state["read_only"] as? Bool == true && state["schema"] as? Int == 2 && state["error_code"] as? String == "state_newer", "hello 没报告只读：\(state)")
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
    let doctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    try require(doctor.contains { $0["id"] as? String == "state_backups" && $0["status"] as? String == "warn" }, "doctor 没报告只读")
    try require(try run(f.host, ["repair"], env: f.env).code != 0 && (try Data(contentsOf: URL(fileURLWithPath: path))) == before, "repair 覆盖了较新格式")
    backups = try FileManager.default.contentsOfDirectory(atPath: dir)
    try require(backups.count == 5, "只读期间备份被改动")
}

test("M5 / S-1：HOME 含空格与 $ 时 forced command 加单引号；带 from= 等选项的行仍被认出与删除；配对的手机密钥只接受 Tailscale 地址", requiresTmux: true) {
    let f = try Fixture()
    let odd = f.root + "/my home $x"
    try FileManager.default.createDirectory(atPath: odd + "/.ssh", withIntermediateDirectories: true)
    var env = f.env; env["HOME"] = odd; env["VIBETERM_AUTHORIZED_KEYS"] = odd + "/.ssh/authorized_keys"
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz"
    try require(try run(f.host, ["authorize", key, "--label", "mac2"], env: env).code == 0, "authorize 失败")
    let text = try String(contentsOfFile: odd + "/.ssh/authorized_keys", encoding: .utf8)
    try require(text.contains("command=\"'\(odd)/.local/share/vibeterm/bin/vibe-host' ssh-gate\""), "forced command 没有加引号：\(text)")
    // sshd runs the command with the user's shell: the quoted path stays one word.
    let line = AuthorizedKeyLine.parse(text.trimmingCharacters(in: .newlines))
    let forced = line?.value("command") ?? ""
    let echoed = try command("/bin/sh", ["-c", "set -- " + forced + "; printf '%s|' \"$@\""], timeout: 5)
    try require(echoed.out == "\(odd)/.local/share/vibeterm/bin/vibe-host|ssh-gate|", "shell 拆开了路径：\(echoed.out)")
    try require(line?.vibetermLabel == "mac2" && line?.hasFrom == false, "解析：\(String(describing: line))")
    try require(try run(f.host, ["authorize", key, "--label", "mac2"], env: env).code == 0, "重复授权未认出自己的行")
    try require(shellQuoted("/Users/a/b") == "/Users/a/b" && shellQuoted("/x/it's") == "'/x/it'\\''s'", "引号规则")
    // A line with from= first (or added by the user) is still ours: re-authorize and deauthorize work.
    let auth = f.home + "/.ssh/authorized_keys"
    try ("other-key unchanged\nfrom=\"100.64.0.0/10\",restrict,pty,command=\"\(f.home)/.local/share/vibeterm/bin/vibe-host ssh-gate\" \(key) vibeterm:phone\n").write(toFile: auth, atomically: true, encoding: .utf8)
    try require(try run(f.host, ["authorize", key, "--label", "phone"], env: f.env).code == 0, "带 from= 的行未被认出")
    try require(try String(contentsOfFile: auth, encoding: .utf8).components(separatedBy: "vibeterm:phone").count == 2, "重复写了一行")
    try require(try run(f.host, ["deauthorize", "--label", "phone"], env: f.env).code == 0, "deauthorize 失败")
    try require(try String(contentsOfFile: auth, encoding: .utf8) == "other-key unchanged\n", "带 from= 的行没删掉")
    // Quoted values with commas and spaces.
    let parsed = AuthorizedKeyLine.parse(#"command="echo a,b \"c\"",no-pty,from="1.2.3.4" ssh-ed25519 AAAA x y"#)
    try require(parsed?.value("command") == "echo a,b \"c\"" && parsed?.has("no-pty") == true && parsed?.value("no-pty") == "" && parsed?.comment == "x y" && parsed?.hasFrom == true, "选项解析：\(String(describing: parsed))")
    // Pairing (S-1): the pairing key and the phone's key get from=; doctor names each key.
    let hk = f.root + "/hostkey.pub"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy\n".write(toFile: hk, atomically: true, encoding: .utf8)
    var pairEnv = f.env
    pairEnv["VIBETERM_PAIR_IP"] = "100.64.0.5"; pairEnv["VIBETERM_PAIR_SKIP_SSH_CHECK"] = "1"; pairEnv["VIBETERM_PAIR_HOSTKEY"] = hk; pairEnv["VIBETERM_PAIR_NOWAIT"] = "1"
    _ = try run(f.host, ["pair"], env: pairEnv)
    var keys = try String(contentsOfFile: auth, encoding: .utf8)
    try require(keys.contains("pair-redeem\"," + tailnetFromOption + " ssh-ed25519 "), "配对密钥没有 from=：\(keys)")
    let phone = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0 vibeterm-iphone"
    let redeemed = try run(f.host, ["pair-redeem"], env: f.env, input: phone + "\n")
    try require(redeemed.code == 0, "redeem 失败：\(redeemed.out)")
    keys = try String(contentsOfFile: auth, encoding: .utf8)
    try require(keys.contains("restrict,pty,command=\"\(f.home)/.local/share/vibeterm/bin/vibe-host ssh-gate\"," + tailnetFromOption + " ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0 vibeterm:iphone"), "手机密钥没有 from=：\(keys)")
    try require(try run(f.host, ["authorize", key, "--label", "mac2"], env: f.env).code == 0 && !(try String(contentsOfFile: auth, encoding: .utf8)).contains("from=\"100.64.0.0/10,fd7a:115c:a1e0::/48\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG2Q"), "本机 authorize 不应加 from=")
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
    let doctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    let check = doctor.first { $0["id"] as? String == "authorized_keys" } ?? [:]
    let message = check["message"] as? String ?? ""
    try require(message.contains("行数：2") && message.contains("iphone（限 Tailscale 地址）") && message.contains("mac2（未限来源地址）") && !message.contains("AAAA"), "doctor 密钥说明：\(message)")
}

test("M7：tmux 缺失或过旧的提示不再叫用户 brew upgrade / install") {
    let f = try Fixture()
    f.env["VIBETERM_TMUX_BIN"] = f.root + "/no-tmux"
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
    let doctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    let tmux = doctor.first { $0["id"] as? String == "tmux" }?["message"] as? String ?? ""
    try require(tmux.contains("Kitestring for Mac") && !tmux.contains("brew install") && !tmux.contains("brew upgrade"), "tmux 缺失提示：\(tmux)")
    let stub = f.root + "/old-tmux"
    try "#!/bin/sh\ncase \"$*\" in *show-options*) echo off; echo '123 3.2';; *display-message*) echo 3.2;; *-V*) echo 'tmux 3.2';; *) exit 1;; esac\n".write(toFile: stub, atomically: true, encoding: .utf8)
    _ = chmod(stub, 0o755); f.env["VIBETERM_TMUX_BIN"] = stub
    try "stub".write(toFile: f.socket, atomically: true, encoding: .utf8)
    try require(try run(stub, ["-V"], env: f.env).code == 0, "tmux fixture warm-up failed") // first-run assessment
    let created = try f.rpc("create", ["agent": "claude", "cwd": f.home, "allow_background_server": true])
    let message = (created["error"] as? [String: Any])?["message"] as? String ?? ""
    try require(f.error(created) == "tmux_too_old" && message.contains("Kitestring for Mac") && !message.contains("brew upgrade") && !message.contains("brew install"), "过旧提示：\(created)")
}

test("M9：hello.features 列出全部能力，只增不改") {
    let f = try Fixture()
    let features = try f.result(f.rpc("hello"))["features"] as? [String] ?? []
    try require(Array(features.prefix(3)) == ["files", "models", "feedback"], "原有能力顺序被改：\(features)")
    for name in ["shell_assist", "dictate", "auth", "inbox", "size_sync", "native_scroll", "transcript", "set_model", "login", "permission_mode"] {
        try require(features.contains(name), "features 缺 \(name)：\(features)")
    }
    try require(Set(features).count == features.count, "重复能力")
}

test("M10：Claude 设置 disableAllHooks 或组织托管策略关掉 hooks 时报告未就绪与原因，不再传 --settings") {
    let f = try Fixture()
    let install = try run("/bin/sh", [repoRoot() + "/scripts/install.sh", "--prefix-home", f.home], env: f.env)
    try require(install.code == 0, "安装失败：\(install.err)")
    f.env["VIBETERM_CLAUDE_MANAGED_SETTINGS"] = f.root + "/managed-settings.json"
    f.env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
    func hooks() throws -> ([String: Any], [String: Any]?) {
        let hello = try f.result(f.rpc("hello"))
        return (hello["hooks"] as? [String: Any] ?? [:], hello["hooks_detail"] as? [String: Any])
    }
    try require(try hooks().0["claude"] as? Bool == true && (try hooks().1) == nil, "正常安装应就绪")
    try FileManager.default.createDirectory(atPath: f.home + "/.claude", withIntermediateDirectories: true)
    try encoded(["disableAllHooks": true]).write(toFile: f.home + "/.claude/settings.json", atomically: true, encoding: .utf8)
    var h = try hooks()
    try require(h.0["claude"] as? Bool == false && h.0["codex"] as? Bool == true && h.1?["claude"] as? String == "disabled_by_settings", "用户设置关 hooks：\(h)")
    try encoded(["disableAllHooks": false]).write(toFile: f.home + "/.claude/settings.json", atomically: true, encoding: .utf8)
    try encoded(["allowManagedHooksOnly": true]).write(toFile: f.root + "/managed-settings.json", atomically: true, encoding: .utf8)
    h = try hooks()
    try require(h.0["claude"] as? Bool == false && h.1?["claude"] as? String == "disabled_by_policy", "托管策略：\(h)")
    f.env["VIBETERM_AUTH_PROBE_SHELL"] = "/bin/false"
    let doctor = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    try require(doctor.contains { $0["id"] as? String == "claude_hooks" && $0["message_code"] as? String == "claude_hooks_disabled_by_policy" }, "doctor 没报告 hooks 被关")
}

test("S-2：pair 默认不写剪贴板；--copy 写入并在配对结束时按 changeCount 清空，用户之后复制的内容不动", requiresTmux: true) {
    let f = try Fixture()
    let hk = f.root + "/hostkey.pub", log = f.root + "/pasteboard.log", tool = f.root + "/pasteboard"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy\n".write(toFile: hk, atomically: true, encoding: .utf8)
    // A fake pasteboard: count is in a file; write/clear bump it.
    let count = f.root + "/count"
    try "7".write(toFile: count, atomically: true, encoding: .utf8)
    try """
    #!/bin/sh
    n=$(cat '\(count)')
    case "$1" in
      write) cat > /dev/null; n=$((n+1)); echo $n > '\(count)' ;;
      clear) n=$((n+1)); echo $n > '\(count)' ;;
    esac
    printf '%s\\n' "$1" >> '\(log)'
    echo $n
    """.write(toFile: tool, atomically: true, encoding: .utf8)
    _ = chmod(tool, 0o755)
    var env = f.env
    env["VIBETERM_PAIR_IP"] = "100.64.0.5"; env["VIBETERM_PAIR_SKIP_SSH_CHECK"] = "1"; env["VIBETERM_PAIR_HOSTKEY"] = hk
    env["VIBETERM_PAIR_PASTEBOARD_TOOL"] = tool; env["VIBETERM_PAIR_NO_PREVIEW"] = "1"
    _ = try run(tool, ["count"], env: env) // macOS assesses a new executable on its first run
    let phone = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm-iphone"
    func pairing(_ args: [String], beforeRedeem: () throws -> Void = {}) throws -> String {
        try? FileManager.default.removeItem(atPath: log)
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: f.host); p.arguments = args; p.environment = env
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        for _ in 0..<200 where !((try? String(contentsOfFile: f.root + "/state/pairing.json", encoding: .utf8)) ?? "").contains("false") { usleep(50_000) }
        if args.contains("--copy") {
            for _ in 0..<200 where !((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").contains("count") { usleep(50_000) }
        } else { usleep(500_000) }
        try beforeRedeem()
        let redeemed = try run(f.host, ["pair-redeem"], env: f.env, input: phone + "\n")
        try require(redeemed.code == 0, "redeem 失败：\(redeemed.out)")
        p.waitUntilExit()
        _ = out.fileHandleForReading.readDataToEndOfFile()
        return (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
    }
    try require(try pairing(["pair"]) == "", "默认 pair 动了剪贴板")
    try require(try pairing(["pair", "--copy"]) == "write\ncount\ncount\nclear\n", "--copy 没有写入后清空：\((try? String(contentsOfFile: log, encoding: .utf8)) ?? "")")
    try require(try String(contentsOfFile: count, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "9", "清空次数")
    // The user copied something else meanwhile: left alone.
    let untouched = try pairing(["pair", "--copy"]) { try "50".write(toFile: count, atomically: true, encoding: .utf8) }
    try require(untouched == "write\ncount\ncount\n", "覆盖了用户之后复制的内容：\(untouched)")
    try require(try run(f.host, ["pair", "--paste"], env: env).code != 0, "未知参数被接受")
}

test("S-4：全角标点改写新增 shell 符号时只整理不执行，再按一次回车才执行") {
    for (line, code) in [("ls；rm -rf x", ShellCheck.confirm), ("cat a｜grep b", ShellCheck.confirm), ("echo ＄HOME", ShellCheck.confirm),
                         ("ls ——all", ShellCheck.tidied), ("ls －n 3。", ShellCheck.tidied), ("echo \"a；b\"", 0)] {
        let r = ShellCheck.check(line)
        try require(r.0 == code, "shell-check \(line) → \(r)")
    }
    let r = ShellCheck.check("ls；rm x")
    try require(r.1.hasSuffix("\0ls;rm x") && r.1.contains("；整理后多了 shell 符号 ;"), "确认文案：\(r.1)")
    // Typographic quotes add no operator: tidied as before.
    try require(ShellCheck.check("echo “a b”").0 == ShellCheck.tidied, "弯引号不应需要确认")
    try require(ShellCheck.addedOperators(from: "$ ls", to: "ls").isEmpty, "去掉提示符不算新增")
}

test("S-5：Codex/Claude 凭证、gh、gcloud、shell 历史即使在授权目录里也一律拒绝（file-get / file-put / 列表）") {
    let x = try FilesFixture(), f = x.f
    let fm = FileManager.default
    let secrets = [".codex/auth.json", ".claude/.credentials.json", ".claude.json", ".config/gh/hosts.yml", ".config/gcloud/credentials.db",
                   ".config/gcloud/application_default_credentials.json", ".zsh_history", ".bash_history", ".local/share/fish/fish_history",
                   ".zsh_sessions/A.history", ".aws/credentials", ".gnupg/pubring.kbx", ".netrc", ".python_history"]
    for path in secrets {
        try fm.createDirectory(atPath: ((f.home + "/" + path) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try "token=abc\n".write(toFile: f.home + "/" + path, atomically: true, encoding: .utf8)
    }
    try "ok\n".write(toFile: f.home + "/.codex/config.toml", atomically: true, encoding: .utf8)
    try "ok\n".write(toFile: f.home + "/notes.txt", atomically: true, encoding: .utf8)
    _ = try f.result(x.rpc("fs_root_add", ["path": f.home]))
    let scope: [String: Any] = ["root": f.home]
    for path in secrets {
        let got = try x.get(["v": 1, "scope": scope, "path": path])
        try require((got.header["error"] as? [String: Any])?["code"] as? String == "sensitive" && got.body.isEmpty, "\(path) 可读：\(got.header)")
        let put = try x.put(["v": 1, "op": "save", "scope": scope, "path": path, "size": 1, "sha256": sha256Hex(Data("x".utf8)),
                             "expect": ["mtime_ns": 0, "size": 0]], Data("x".utf8))
        try require(f.error(put) == "sensitive", "\(path) 可写：\(put)")
    }
    let ok = try x.get(["v": 1, "scope": scope, "path": ".codex/config.toml"])
    try require(ok.body == Data("ok\n".utf8), "普通配置文件被误拒：\(ok.header)")
    try require(try x.get(["v": 1, "scope": scope, "path": "notes.txt"]).body == Data("ok\n".utf8), "普通文件被误拒")
    try require(f.error(try x.rpc("fs_root_add", ["path": f.home + "/.config/gh"])) == "sensitive", "gh 目录可授权")
    _ = try f.result(x.rpc("fs_root_add", ["path": f.home + "/.codex"]))
    let inCodex = try x.get(["v": 1, "scope": ["root": f.home + "/.codex"], "path": "auth.json"])
    try require((inCodex.header["error"] as? [String: Any])?["code"] as? String == "sensitive", "以 ~/.codex 为根时 auth.json 可读：\(inCodex.header)")
}


// MARK: 0.11.0 — vibe-host install / uninstall (Kitestring for Mac), tmux lookup, pairing library

/// An App bundle laid out as Kitestring for Mac carries the helper: Helpers/{vibe-host,tmux},
/// Resources/helper/{vibeterm-start.command,zsh/}.
func fakeBundle(_ f: Fixture, tmux: String? = nil, helper: String? = nil) throws -> String {
    let app = f.root + "/Kitestring.app", fm = FileManager.default
    try? fm.removeItem(atPath: app)
    try fm.createDirectory(atPath: app + "/Contents/Helpers", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: app + "/Contents/Resources/helper/zsh", withIntermediateDirectories: true)
    try fm.copyItem(atPath: helper ?? f.host, toPath: app + "/Contents/Helpers/vibe-host")
    try fm.copyItem(atPath: URL(fileURLWithPath: tmux ?? f.tmux).resolvingSymlinksInPath().path, toPath: app + "/Contents/Helpers/tmux")
    try fm.copyItem(atPath: repoRoot() + "/scripts/vibeterm-start.command", toPath: app + "/Contents/Resources/helper/vibeterm-start.command")
    for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
        try fm.copyItem(atPath: repoRoot() + "/scripts/zsh/" + name, toPath: app + "/Contents/Resources/helper/zsh/" + name)
    }
    return app
}
func inode(_ path: String) -> UInt64 { var st = stat(); return stat(path, &st) == 0 ? UInt64(st.st_ino) : 0 }
func mode(_ path: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1 }

test("0.11.0 install --from-bundle：布局、权限、hooks 与 python3 生成的逐字节相同、标记、tmux 随包") {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)   // the fixture's own v2 config is not an install
    let app = try fakeBundle(f)
    let r = try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env)
    try require(r.code == 0 && r.out.contains("已安装："), "安装失败：\(r.out)\(r.err)")
    let share = f.home + "/.local/share/vibeterm"
    for (path, want) in [(share + "/bin/vibe-host", 0o755), (share + "/bin/tmux", 0o755), (share + "/tmux.conf", 0o644),
                         (share + "/claude-hooks.json", 0o644), (share + "/vibeterm-start.command", 0o755), (share + "/zsh/.zshrc", 0o644),
                         (f.root + "/state", 0o700)] {   // VIBETERM_STATE_DIR is honoured (0.11.1)
        try require(mode(path) == want, "\(path) 权限 \(String(mode(path), radix: 8))")
    }
    try require(try String(contentsOfFile: share + "/.installed-by-vibeterm", encoding: .utf8) == "VibeTerm install v1\n", "安装标记")
    try require(try String(contentsOfFile: share + "/tmux.conf", encoding: .utf8) == managedTmuxConfig, "tmux.conf")
    try require(try FileManager.default.destinationOfSymbolicLink(atPath: f.home + "/.local/bin/vibeterm") == share + "/bin/vibe-host", "vibeterm 链接")
    // The Python reference with all current events, on the same helper path.
    let python = """
    import json, shlex, sys
    helper = sys.argv[1]
    hooks = {}
    for event in ('SessionStart', 'UserPromptSubmit', 'PermissionRequest', 'PostToolUse', 'Notification', 'Stop', 'StopFailure', 'Interrupt'):
        group = {'hooks': [{'type': 'command', 'command': shlex.quote(helper) + ' notify --agent claude --event ' + event}]}
        if event == 'Notification':
            group['matcher'] = '^(permission_prompt|elicitation_dialog|elicitation_url_dialog|idle_prompt)$'
        elif event == 'SessionStart':
            group['matcher'] = '^(startup|resume|clear|fork)$'
        hooks[event] = [group]
    sys.stdout.write(json.dumps({'hooks': hooks}, ensure_ascii=False, indent=2) + '\\n')
    """
    for helper in [share + "/bin/vibe-host", "/tmp/h ' quote $literal/x/vibe-host", "/tmp/空 格/vibe-host"] {
        let want = try run("/usr/bin/python3", ["-c", python, helper], env: f.env).out
        try require(claudeHooksJSON(helper: helper) == want, "hooks JSON 与参考生成器不同：\(helper)")
    }
    try require(try String(contentsOfFile: share + "/claude-hooks.json", encoding: .utf8) == claudeHooksJSON(helper: share + "/bin/vibe-host"), "已安装 hooks")
    let status = try json(run(f.host, ["status", "--prefix-home", f.home], env: f.env).out)
    try require(status["state"] as? String == "managed" && status["version"] as? String == helperVersion && status["bundled_tmux"] as? Bool == true && status["adoptable"] as? Bool == true, "status：\(status)")
}

test("0.11.0 接管旧安装：带标记的 0.10.x 安装原样沿用（status=managed）；非本项目文件拒绝覆盖") {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm"
    // An older install: marker, an answering helper, config v3, no bundled tmux.
    try FileManager.default.createDirectory(atPath: share + "/bin", withIntermediateDirectories: true)
    try "#!/bin/sh\n[ \"$1\" = version ] && echo 0.10.12\n".write(toFile: share + "/bin/vibe-host", atomically: true, encoding: .utf8)
    _ = chmod(share + "/bin/vibe-host", 0o755)
    try "VibeTerm install v1\n".write(toFile: share + "/.installed-by-vibeterm", atomically: true, encoding: .utf8)
    try managedTmuxConfig.write(toFile: share + "/tmux.conf", atomically: true, encoding: .utf8)
    var status = try json(run(f.host, ["status", "--prefix-home", f.home], env: f.env).out)
    try require(status["state"] as? String == "managed" && status["version"] as? String == "0.10.12" && status["bundled_tmux"] as? Bool == false, "旧安装未被识别：\(status)")
    try require(Installer.isOlder("0.10.12", than: "0.11.0") && !Installer.isOlder("0.11.0", than: "0.11.0") && !Installer.isOlder("0.12.0", than: "0.11.9"), "版本比较")
    // Not ours: a config without our header.
    try "set -g mouse on\n".write(toFile: share + "/tmux.conf", atomically: true, encoding: .utf8)
    status = try json(run(f.host, ["status", "--prefix-home", f.home], env: f.env).out)
    try require(status["state"] as? String == "foreign", "外来配置未拒绝：\(status)")
    let app = try fakeBundle(f)
    let refused = try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env)
    try require(refused.code != 0 && refused.err.contains("拒绝覆盖") && (try String(contentsOfFile: share + "/tmux.conf", encoding: .utf8)) == "set -g mouse on\n", "外来文件被覆盖")
}

test("0.11.0 自动更新：二进制原子替换（新 inode、旧 inode 仍可执行、备份），相同内容不动，运行中的会话不中断", requiresTmux: true) {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm", helper = share + "/bin/vibe-host"
    // First install from an "older" bundle whose helper is a copy of this one.
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "首次安装")
    let start = try run(f.host, ["start"], env: f.env)
    try require(start.code == 0, "start：\(start.err)")
    let made = try f.create("shell")
    let before = inode(helper)
    let open = Darwin.open(helper, O_RDONLY)
    defer { _ = close(open) }
    // Same bytes: nothing replaced, no backup.
    let backups = (try? FileManager.default.contentsOfDirectory(atPath: share + "/backup")) ?? []
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "重复安装")
    try require(inode(helper) == before && ((try? FileManager.default.contentsOfDirectory(atPath: share + "/backup")) ?? []) == backups, "相同内容被替换")
    // A different helper (one extra byte keeps it a valid Mach-O for `version`? no: use a wrapper script).
    let newer = f.root + "/newer-host"
    try "#!/bin/sh\nexec '\(f.host)' \"$@\"\n".write(toFile: newer, atomically: true, encoding: .utf8); _ = chmod(newer, 0o755)
    let app2 = try fakeBundle(f, helper: newer)
    let updated = try run(f.host, ["install", "--from-bundle", app2, "--prefix-home", f.home], env: f.env)
    try require(updated.code == 0 && updated.out.contains("已更新："), "更新失败：\(updated.err)")
    try require(inode(helper) != before && FileManager.default.contentsEqual(atPath: helper, andPath: newer), "未原子替换")
    var st = stat()
    try require(fstat(open, &st) == 0 && st.st_nlink == 0 && UInt64(st.st_ino) == before, "旧文件应仍被打开着（已解除链接）")
    try require(((try? FileManager.default.contentsOfDirectory(atPath: share + "/backup")) ?? []).contains { $0.hasPrefix("vibe-host-") }, "旧助手未备份")
    let listed = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
    try require(listed.first { $0["id"] as? String == made["id"] as? String }?["state"] as? String == "running", "更新打断了会话：\(listed)")
    _ = try f.rpc("close", ["id": made["id"]!, "confirm_number": made["number"]!])
}

test("usage_monitor uninstall：额度重置或归属不明时保留助手和授权，可安全重试") {
    for scenario in ["busy", "foreign", "owned", "none", "busy-live", "size-failed", "changed-live", "changed-stale"] {
        let f = try Fixture(), fm = FileManager.default
        try fm.removeItem(atPath: f.config)
        let helper = f.home + "/.local/share/vibeterm/bin/vibe-host"
        let app = try fakeBundle(f)
        try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
        let live = scenario.hasSuffix("-live")
        let quit = ["uninstall", "--prefix-home", f.home] + (live ? ["--force-keep-sessions"] : [])
        f.env["VIBETERM_LANG"] = "zh-Hans"
        let marker = f.root + "/state/size/disabled"
        let session = live ? try f.create("shell")["id"] as? String : nil
        if live { try require(session != nil, "未创建隔离会话") }
        let usage = f.root + "/state/usage", directory = f.home + "/Library/LaunchAgents"
        let file = directory + "/" + GuardAgent.label + ".plist"
        let auth = f.home + "/.ssh/authorized_keys"
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz"
        try require(try run(f.host, ["authorize", key, "--label", "uninstall-check"], env: f.env).code == 0, "隔离授权")
        func authorized() throws -> Bool {
            guard fm.fileExists(atPath: auth) else { return false }
            return try String(contentsOfFile: auth, encoding: .utf8).contains("vibeterm:uninstall-check")
        }
        try require(try authorized(), "未建立测试授权")
        func intact(_ result: Bool) throws {
            try require(result && fm.fileExists(atPath: helper) && !fm.fileExists(atPath: marker) && (try authorized()),
                        "取消时删除了助手、授权或禁用了窗口同步")
            if let session {
                let list = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]]
                try require(list?.first { $0["id"] as? String == session }?["state"] as? String == "running", "隔离会话被中断")
            }
        }
        if scenario == "busy" || live {
            try fm.createDirectory(atPath: usage, withIntermediateDirectories: true)
            let fd = open(usage + "/redeem.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "测试锁")
            let result = try run(f.host, quit, env: f.env)
            close(fd)
            try intact(result.code != 0 && result.err.contains("额度重置正在进行"))
        } else if scenario == "size-failed" {
            let dir = f.root + "/state/size"
            try fm.createDirectory(atPath: dir + "/lock", withIntermediateDirectories: true)
            let result = try run(f.host, quit, env: f.env)
            try intact(result.code != 0 && result.err.contains("尺寸清理未完成"))
            try fm.removeItem(atPath: dir + "/lock")
        } else if scenario != "none" {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let args = [scenario == "foreign" ? "/bin/echo" : helper, "usage-monitor"]
            let data = try PropertyListSerialization.data(fromPropertyList: ["Label": GuardAgent.label, "ProgramArguments": args] as [String: Any], format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: file))
            if scenario.hasPrefix("changed-") {
                // Change ownership between preflight and actual removal. Hold
                // the sizing lock until this fixture sees reset's marker.
                try fm.createDirectory(atPath: f.root + "/state/size", withIntermediateDirectories: true)
                let fd = open(f.root + "/state/size/lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
                try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "尺寸测试锁")
                let child = Process(), errors = Pipe()
                child.executableURL = URL(fileURLWithPath: f.host)
                child.arguments = quit; child.environment = f.env
                child.standardError = errors; child.standardOutput = FileHandle.nullDevice
                var held = true
                defer {
                    if held { close(fd) }
                    if child.isRunning { child.terminate(); child.waitUntilExit() }
                }
                try child.run()
                let until = ProcessInfo.processInfo.systemUptime + 15
                while !fm.fileExists(atPath: marker), child.isRunning, ProcessInfo.processInfo.systemUptime < until { usleep(10_000) }
                try require(fm.fileExists(atPath: marker), "未进入尺寸清理")
                for name in ["configure.lock", "redeem.lock"] {
                    let check = open(usage + "/" + name, O_RDWR)
                    try require(check >= 0 && flock(check, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK, "清理时未锁定 \(name)")
                    close(check)
                }
                if !live {
                    let socket = "import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()"
                    _ = unlink(f.socket)
                    try require(try run("/usr/bin/python3", ["-I", "-c", socket, f.socket], env: f.env).code == 0, "残留套接字")
                }
                try Data("external".utf8).write(to: URL(fileURLWithPath: file), options: .atomic)
                close(fd); held = false
                child.waitUntilExit()
                let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                try require(message.contains("停用额度监控"), "归属已变，卸载未保留真实原因：\(message)")
                try intact(child.terminationStatus != 0)
                if live {
                    let hooks = try f.tm(["show-hooks", "-g"]).out.split(separator: "\n")
                    let installed = URL(fileURLWithPath: helper).resolvingSymlinksInPath().path
                    for event in ["client-attached", "client-detached", "client-session-changed"] {
                        try require(hooks.contains { $0.hasPrefix(event + "[80] ") && $0.contains(installed) && $0.contains("size-sync") },
                                    "尺寸同步未恢复为已安装的助手 \(event)")
                    }
                }
                try fm.removeItem(atPath: file)
            } else if scenario == "foreign" {
                let result = try run(f.host, quit, env: f.env)
                try intact(result.code != 0 && result.err.contains("停用额度监控"))
                try require(try Data(contentsOf: URL(fileURLWithPath: file)) == data, "删除了外部任务")
                try fm.removeItem(atPath: file)
            }
        }
        let result = try run(f.host, quit, env: f.env)
        try require(result.code == 0 && !(try authorized()) && !fm.fileExists(atPath: helper) && !fm.fileExists(atPath: file), "安全重试 \(scenario)：\(result.err)")
    }
}

test("uninstall：配置文件被同名目录占用时保留内容和归属，重试能收尾") {
    let f = try Fixture()
    let fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm"
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    let blocked = share + "/claude-hooks.json"
    try fm.removeItem(atPath: blocked)
    try fm.createDirectory(atPath: blocked, withIntermediateDirectories: false)
    try "keep".write(toFile: blocked + "/notes", atomically: true, encoding: .utf8)
    let other = f.root + "/other-shell"
    try fm.moveItem(atPath: share + "/zsh", toPath: other)
    try fm.createSymbolicLink(atPath: share + "/zsh", withDestinationPath: other)
    let command = ["uninstall", "--prefix-home", f.home]
    let result = try run(f.host, command, env: f.env)
    try require(result.code == 6 && result.err.contains(blocked) && result.err.contains(share + "/zsh"), "应报告部分完成")
    try require(try String(contentsOfFile: blocked + "/notes", encoding: .utf8) == "keep", "未保留同名目录内容")
    try require(fm.fileExists(atPath: other + "/.zshrc"), "不应进入重定向的 zsh 目录")
    try require(fm.fileExists(atPath: share + "/.installed-by-vibeterm") && fm.isExecutableFile(atPath: share + "/bin/vibe-host")
                && fm.isExecutableFile(atPath: share + "/bin/tmux"), "脚本重试需要原助手和归属")
    try fm.moveItem(atPath: blocked, toPath: f.root + "/saved-notes")
    try fm.removeItem(atPath: share + "/zsh")
    try fm.moveItem(atPath: other, toPath: share + "/zsh")
    let retry = try run("/bin/sh", [repoRoot() + "/scripts/uninstall.sh", "--prefix-home", f.home], env: f.env)
    try require(retry.code == 0 && !fm.fileExists(atPath: share + "/.installed-by-vibeterm"), "脚本收尾应成功：\(retry.err)")
    try require(!fm.fileExists(atPath: share + "/zsh"), "收尾应删除本程序的 shell 文件")
}

test("uninstall：副本及登录项清理失败保留归属，重试脚本拒绝丢失的助手并可恢复") {
    let f = try Fixture()
    let fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm", source = share + "/source"
    let marker = source + "/.kitestring-update-clone", owned = share + "/.installed-by-vibeterm"
    let login = share + "/.login-item-app"
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    try fm.createDirectory(atPath: source + "/blocked", withIntermediateDirectories: true)
    try "managed".write(toFile: marker, atomically: true, encoding: .utf8)
    try "work".write(toFile: source + "/blocked/file", atomically: true, encoding: .utf8)
    try fm.createDirectory(atPath: login, withIntermediateDirectories: true)
    let args = [repoRoot() + "/scripts/uninstall.sh", "--prefix-home", f.home]
    let helper = share + "/bin/vibe-host"
    _ = chmod(source + "/blocked", 0o555)
    defer { _ = chmod(source + "/blocked", 0o755) }
    let first = try run("/bin/sh", args, env: f.env)
    _ = chmod(source + "/blocked", 0o755)
    try require(first.code != 0 && first.err.contains(login) && first.err.contains(source), "应明确显示两个残留路径：\(first.err)")
    try require(fm.fileExists(atPath: marker) && fm.fileExists(atPath: owned) && fm.isExecutableFile(atPath: helper), "两层标记与助手应保留")
    try fm.moveItem(atPath: helper, toPath: f.root + "/saved-helper")
    let legacy = try run("/bin/sh", args, env: f.env)
    try require(legacy.code != 0 && fm.fileExists(atPath: marker) && fm.fileExists(atPath: owned), "旧版脚本路径不能报告成功")
    try fm.moveItem(atPath: f.root + "/saved-helper", toPath: helper)
    try fm.removeItem(atPath: login)
    let retry = try run("/bin/sh", args, env: f.env)
    try require(retry.code == 0 && !fm.fileExists(atPath: source) && !fm.fileExists(atPath: helper)
                && !fm.fileExists(atPath: owned), "重试清理不完整：\(retry.err)")
}

test("uninstall：副本已删标记但父目录只读，重试仅删除空副本") {
    let f = try Fixture(), fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let app = try fakeBundle(f), share = f.home + "/.local/share/vibeterm"
    let source = share + "/source", marker = source + "/.kitestring-update-clone"
    let install = ["install", "--from-bundle", app, "--prefix-home", f.home]
    let uninstall = ["uninstall", "--prefix-home", f.home]
    try require(try run(f.host, install, env: f.env).code == 0, "安装")
    try fm.createDirectory(atPath: source, withIntermediateDirectories: true)
    try writeText(marker, "managed")
    _ = chmod(share, 0o555)
    defer { _ = chmod(share, 0o755) }
    let first = try run(f.host, uninstall, env: f.env)
    _ = chmod(share, 0o755)
    try require(first.code == 6 && first.err.contains(source) && fm.fileExists(atPath: source)
                && !fm.fileExists(atPath: marker), "应明确报告空副本：\(first.err)")
    let retry = try run(f.host, uninstall, env: f.env)
    try require(retry.code == 0 && !fm.fileExists(atPath: source), "遗留空目录：\(retry.err)")
    try require(try run(f.host, install, env: f.env).code == 0, "重装")
    try fm.createDirectory(atPath: source, withIntermediateDirectories: true)
    try writeText(source + "/personal", "test")
    try require(try run(f.host, uninstall, env: f.env).code == 0 && fm.fileExists(atPath: source + "/personal"), "用户文件被删")
}

test("uninstall：配对进行时拒绝，释放配对后清除中断记录") {
    let f = try Fixture(), fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let app = try fakeBundle(f), state = f.root + "/state"
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    let lock = open(state + "/pair.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try require(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, "配对占用")
    defer { close(lock) }
    try writeText(state + "/pairing.json", "{}")
    let uninstall = ["uninstall", "--prefix-home", f.home]
    let busy = try run(f.host, uninstall, env: f.env)
    try require(busy.code != 0 && fm.fileExists(atPath: state + "/pairing.json") && !fm.fileExists(atPath: state + "/service-stopped")
                && fm.isExecutableFile(atPath: f.home + "/.local/share/vibeterm/bin/vibe-host"), "配对期间误删或停服")
    _ = flock(lock, LOCK_UN)
    try require(try run(f.host, uninstall, env: f.env).code == 0 && !fm.fileExists(atPath: state + "/pairing.json"), "重试后配对记录应失效")
}

test("uninstall：单独锁住助手也保留唯一的 tmux 客户端，解除后可重试", requiresTmux: true) {
    for live in [false, true] {
        let f = try Fixture(), fm = FileManager.default
        try fm.removeItem(atPath: f.config)
        let app = try fakeBundle(f), bin = f.home + "/.local/share/vibeterm/bin"
        try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
        let helper = bin + "/vibe-host", tmux = bin + "/tmux"
        var env = f.env
        env["PATH"] = "/usr/bin:/bin"
        env.removeValue(forKey: "VIBETERM_TMUX_BIN")
        if live {
            try require(try run(helper, ["start"], env: env).code == 0, "启动")
            _ = try f.create("shell")
        }
        let uninstall = ["uninstall", "--prefix-home", f.home] + (live ? ["--force-keep-sessions"] : [])
        let bundled = URL(fileURLWithPath: tmux).resolvingSymlinksInPath().path
        let command = f.home + "/.local/bin/vibeterm"
        for leaf in [helper, bundled, tmux, bin] {
            func lock(_ on: Bool) -> Int32 {
                if leaf == bin { return chmod(leaf, on ? 0o555 : 0o755) }
                return lchflags(leaf, on ? UInt32(UF_IMMUTABLE) : 0)
            }
            try require(lock(true) == 0, "锁定临时文件 \(leaf)")
            defer { _ = lock(false) }
            let first = try run(helper, uninstall, env: env)
            try require(lock(false) == 0, "解锁临时文件")
            try require(first.code == 6 && first.err.contains(leaf) && fm.isExecutableFile(atPath: tmux)
                        && fm.isExecutableFile(atPath: helper) && fm.isExecutableFile(atPath: command),
                        "不能留下无法检查的服务：\(first.err)")
        }
        if live {
            let result = try run(tmux, ["-S", f.socket, "list-panes", "-a", "-F", "#{pane_dead}"], env: env)
            try require(result.code == 0 && result.out.split(separator: "\n").contains("0"), "保留会话未能用随包 tmux 查询")
        }
        let retry = try run(helper, uninstall, env: env)
        try require(retry.code == 0 && !fm.fileExists(atPath: helper) && !fm.fileExists(atPath: tmux), "重试失败：\(retry.err)")
        if live {
            let result = try f.tm(["list-panes", "-a", "-F", "#{pane_dead}"])
            try require(result.code == 0 && result.out.split(separator: "\n").contains("0"), "卸载不应关闭会话")
        }
    }
}

test("uninstall：锁定配置并保留会话或用户停止，跨进程仍能修复，修复前拒绝配对", requiresTmux: true) {
    let f = try Fixture(), fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let app = try fakeBundle(f), share = f.home + "/.local/share/vibeterm"
    let install = ["install", "--from-bundle", app, "--prefix-home", f.home]
    let uninstall = ["uninstall", "--prefix-home", f.home]
    let hk = f.root + "/hostkey.pub"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@test\n".write(toFile: hk, atomically: true, encoding: .utf8)
    var env = f.env
    env["VIBETERM_PAIR_IP"] = "100.64.0.5"; env["VIBETERM_PAIR_SKIP_SSH_CHECK"] = "1"
    env["VIBETERM_PAIR_HOSTKEY"] = hk; env["VIBETERM_PAIR_NOWAIT"] = "1"
    for keep in [true, false] {
        try require(try run(f.host, install, env: f.env).code == 0, "安装")
        if !keep { try require(try run(f.host, ["stop-server"], env: f.env).code == 0, "手动停止") }
        let config = share + "/tmux.conf"
        try require(chflags(config, UInt32(UF_IMMUTABLE)) == 0, "锁定配置")
        defer { _ = chflags(config, 0) }
        let result = try run(f.host, uninstall + (keep ? ["--force-keep-sessions"] : []), env: f.env)
        try require(chflags(config, 0) == 0 && result.code == 6 && fm.fileExists(atPath: config), "配置应保留")
        for (language, hint) in [("zh-Hans", "卸载未完成"), ("en", "Uninstall is incomplete"), ("es", "desinstalación está incompleta")] {
            env["VIBETERM_LANG"] = language
            let status = try cliStatus(f, ["VIBETERM_LANG": language])
            try require(status["state"] as? String == "incomplete" && status["repairable"] as? Bool == true &&
                        status["problem_code"] as? String == "uninstall_incomplete" &&
                        (status["problem"] as? String)?.contains(hint) == true, "旧收据丢失后也应可修复 \(language)")
            let pairing = try run(share + "/bin/vibe-host", ["pair"], env: env)
            try require(pairing.code != 0 && pairing.err.contains(hint) && !fm.fileExists(atPath: f.root + "/state/pairing.json"), "不能发新配对码 \(language)")
        }
        try require(try run(f.host, install, env: f.env).code == 0, "修复")
        try require(try cliStatus(f)["state"] as? String == "managed", "修复后状态")
        try require(try run(share + "/bin/vibe-host", ["pair"], env: env).code == 0, "修复后应可配对")
        try require(try run(f.host, uninstall, env: f.env).code == 0, "完整卸载")
        try require(try cliStatus(f)["state"] as? String == "none", "卸载不应有残留")
    }
}

test("uninstall：脚本在助手已删后只重试密钥，保护其他行及并行配对") {
    let f = try Fixture(), fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    let keys = f.home + "/.ssh/authorized_keys", marker = f.root + "/state/uninstall-in-progress"
    let args = [repoRoot() + "/scripts/uninstall.sh", "--prefix-home", f.home]
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz"
    try require(try run(f.host, ["authorize", key, "--label", "retry"], env: f.env).code == 0, "授权")
    let other = "# unrelated\n"
    try writeText(keys, other + String(contentsOfFile: keys, encoding: .utf8))
    _ = chmod(keys, 0)
    defer { _ = chmod(keys, 0o600) }
    let first = try run("/bin/sh", args, env: f.env)
    try require(first.code != 0 && fm.fileExists(atPath: marker) && !fm.fileExists(atPath: f.home + "/.local/share/vibeterm/bin/vibe-host"), "首次结果")
    try require(try run("/bin/sh", args, env: f.env).code != 0 && fm.fileExists(atPath: marker), "不可读仍不能报成功")
    _ = chmod(keys, 0o600)
    for name in ["install", "pair", "keys"] {
        let fd = open(f.root + "/state/" + name + ".lock", O_RDWR | O_CLOEXEC)
        try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "持锁")
        defer { close(fd) }
        try require(try run("/bin/sh", args, env: f.env).code != 0 && fm.fileExists(atPath: marker), "并发占用")
    }
    let retry = try run("/bin/sh", args, env: f.env)
    try require(retry.code == 0 && !fm.fileExists(atPath: marker), "修复后失败：\(retry.err)")
    try require(try String(contentsOfFile: keys, encoding: .utf8) == other, "仅删除专用行")
}

test("uninstall：强制重试与修复安装清除卸载造成的停止，保留用户主动停止") {
    let f = try Fixture(), fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let app = try fakeBundle(f), share = f.home + "/.local/share/vibeterm"
    let stop = f.root + "/state/service-stopped", blocked = share + "/.login-item-app"
    let install = ["install", "--from-bundle", app, "--prefix-home", f.home]
    let uninstall = ["uninstall", "--prefix-home", f.home]
    for userStopped in [false, true] {
        for repair in [false, true] {
            try require(try run(f.host, install, env: f.env).code == 0, "安装")
            if userStopped { try require(try run(f.host, ["stop-server"], env: f.env).code == 0, "手动停止") }
            try fm.createDirectory(atPath: blocked, withIntermediateDirectories: false)
            let first = try run(f.host, uninstall, env: f.env)
            try require(first.code == 6, "阻塞时未报错：\(first.err)")
            let content = try String(contentsOfFile: stop, encoding: .utf8)
            try require(content == (userStopped ? "1\n" : "uninstall\n"), "停止来源不符")
            try fm.removeItem(atPath: blocked)
            let retry = try run(f.host, repair ? install : uninstall + ["--force-keep-sessions"], env: f.env)
            try require(retry.code == 0 && fm.fileExists(atPath: stop) == userStopped, "停止来源丢失 \(userStopped) \(repair)：\(retry.err)")
            if repair { try require(try run(f.host, uninstall, env: f.env).code == 0 && fm.fileExists(atPath: stop) == userStopped, "卸载丢失主动停止") }
        }
    }
}

test("uninstall：助手目录不可进入或重定向时两个入口先拒绝，旧脚本识别孤立新文件") {
    let f = try Fixture(), fm = FileManager.default
    try fm.removeItem(atPath: f.config)
    let app = try fakeBundle(f), share = f.home + "/.local/share/vibeterm"
    let bin = share + "/bin", owned = share + "/.installed-by-vibeterm"
    let wrapper = [repoRoot() + "/scripts/uninstall.sh", "--prefix-home", f.home]
    let uninstall = ["uninstall", "--prefix-home", f.home]
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    func refused() throws {
        var env = f.env
        env["VIBETERM_LANG"] = "en"
        let cli = try run(f.host, uninstall, env: env)
        try require(cli.code != 0 && cli.err.contains("helper directory") && !cli.err.contains("helper_directory"), "未提前拒绝：\(cli.err)")
        try require(try run("/bin/sh", wrapper, env: env).code != 0 && fm.fileExists(atPath: owned), "脚本应保留归属")
    }
    _ = chmod(bin, 0)
    defer { _ = chmod(bin, 0o755) }
    try refused()
    _ = chmod(bin, 0o755)
    let saved = f.root + "/kept"
    try fm.moveItem(atPath: bin, toPath: saved)
    try fm.createSymbolicLink(atPath: bin, withDestinationPath: saved)
    try refused()
    try require(fm.isExecutableFile(atPath: saved + "/vibe-host"), "重定向的文件被删除")
    try fm.removeItem(atPath: bin)
    try fm.moveItem(atPath: saved, toPath: bin)
    try fm.moveItem(atPath: share, toPath: saved)
    try fm.createSymbolicLink(atPath: share, withDestinationPath: saved)
    try refused()
    try require(fm.isExecutableFile(atPath: saved + "/bin/vibe-host"), "share 重定向的文件被删除")
    try fm.removeItem(atPath: share)
    try fm.moveItem(atPath: saved, toPath: share)
    try require(try run(f.host, uninstall, env: f.env).code == 0, "可正常卸载")
    for name in [".login-item-app", ".source.json", ".app-bundle.json", "update.sh", ".install-in-progress", "source/.kitestring-update-clone"] {
        let path = share + "/" + name
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try writeText(path, "leftover")
        let result = try run("/bin/sh", wrapper, env: f.env)
        try require(result.code != 0 && result.err.contains(path) && fm.fileExists(atPath: path), "遗漏 \(name)：\(result.err)")
        try fm.removeItem(atPath: path)
    }
}

test("0.11.0 uninstall：--keep-keys 保留手机密钥；默认撤销全部；保留状态目录；删除随包 tmux 与 App 登录项标记") {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm"
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz"
    try require(try run(f.host, ["authorize", key, "--label", "phone-a"], env: f.env).code == 0, "授权")
    try "/Applications/Kitestring.app\n".write(toFile: share + "/.login-item-app", atomically: true, encoding: .utf8)
    let kept = try run(f.host, ["uninstall", "--keep-keys", "--prefix-home", f.home], env: f.env)
    try require(kept.code == 0, "卸载失败：\(kept.err)")
    for gone in ["/bin/vibe-host", "/bin/tmux", "/tmux.conf", "/claude-hooks.json", "/.installed-by-vibeterm", "/.login-item-app", "/zsh"] {
        try require(!FileManager.default.fileExists(atPath: share + gone), "未删除 \(gone)")
    }
    try require(!FileManager.default.fileExists(atPath: f.home + "/.local/bin/vibeterm"), "链接未删除")
    try require(try String(contentsOfFile: f.home + "/.ssh/authorized_keys", encoding: .utf8).contains("vibeterm:phone-a"), "--keep-keys 撤销了密钥")
    try require(FileManager.default.fileExists(atPath: f.root + "/state"), "状态目录被删")
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "重装")
    try require(try run(f.host, ["uninstall", "--prefix-home", f.home], env: f.env).code == 0, "卸载 2")
    try require(!(try String(contentsOfFile: f.home + "/.ssh/authorized_keys", encoding: .utf8)).contains("vibeterm:"), "默认卸载未撤销密钥")
}

test("0.11.0 tmux 查找顺序：运行中服务记录的路径 → 安装目录的随包 tmux → PATH → Homebrew") {
    let f = try Fixture()
    var env = f.env; env.removeValue(forKey: "VIBETERM_TMUX_BIN")
    let bin = f.root + "/pathbin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: bin + "/tmux", withDestinationPath: f.tmux)
    env["PATH"] = bin + ":/usr/bin:/bin"
    func used() throws -> String {
        let hello = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"hello"}"#).out)
        return ((hello["result"] as? [String: Any])?["tmux"] as? [String: Any])?["path"] as? String ?? "nil"
    }
    try require(try used() == bin + "/tmux", "PATH 中的 tmux：\(try used())")
    let installed = f.home + "/.local/share/vibeterm/bin/tmux"
    try FileManager.default.createDirectory(atPath: (installed as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: URL(fileURLWithPath: f.tmux).resolvingSymlinksInPath().path, toPath: installed)
    try require(try used() == installed, "随包 tmux 未优先：\(try used())")
    // A record naming another binary, for a server that is alive (this test's own tmux server).
    let recorded = f.root + "/recorded-tmux"
    try FileManager.default.copyItem(atPath: URL(fileURLWithPath: f.tmux).resolvingSymlinksInPath().path, toPath: recorded)
    _ = try f.tm(["new-session", "-d", "-s", "vt-lookup", "/bin/cat"])
    let pid = Int(try f.tm(["display-message", "-p", "#{pid}"]).out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    try encoded(["server_pid": pid, "origin": "local-terminal", "started_at": "x", "tmux_path": recorded]).write(toFile: f.root + "/state/server-origin.json", atomically: true, encoding: .utf8)
    try require(try used() == recorded, "未使用运行中服务记录的 tmux：\(try used())")
    // Server gone: the record no longer counts.
    _ = try f.tm(["kill-server"])
    usleep(200_000)
    try require(try used() == installed, "服务已停仍用记录路径：\(try used())")
    // start records the binary it used.
    try FileManager.default.removeItem(atPath: f.root + "/state/server-origin.json")
    try require(try run(f.host, ["start"], env: env).code == 0, "start")
    let record = try json(String(contentsOfFile: f.root + "/state/server-origin.json", encoding: .utf8))
    try require(record["tmux_path"] as? String == installed, "server-origin.json 未记录 tmux：\(record)")
    _ = try run(installed, ["-S", f.socket, "kill-server"], env: env)
}

test("0.11.0 配对库接口：PairingSession 生成载荷、轮询兑换带设备名、作废；逐台撤销（devices / deauthorize --key）", requiresTmux: true) {
    let f = try Fixture()
    let hk = f.root + "/hostkey.pub"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@test\n".write(toFile: hk, atomically: true, encoding: .utf8)
    let fakeBin = f.root + "/fake-bin"
    try FileManager.default.createDirectory(atPath: fakeBin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: fakeBin + "/tailscale", withDestinationPath: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path)
    var lib = f.env
    lib["VIBETERM_PAIR_IP"] = "100.64.0.5"; lib["VIBETERM_PAIR_SKIP_SSH_CHECK"] = "1"; lib["VIBETERM_PAIR_HOSTKEY"] = hk
    // In-process, as the App calls it: this process takes the fixture's environment for the test.
    let saved = ProcessInfo.processInfo.environment
    for (k, v) in lib { setenv(k, v, 1) }
    defer {
        for k in lib.keys { if let v = saved[k] { setenv(k, v, 1) } else { unsetenv(k) } }
    }
    var first: PairingSession? = try PairingSession()
    try require(first!.offer.link.hasPrefix("vibeterm://pair?") && first!.offer.address == "100.64.0.5" && first!.offer.expiry > Date().addingTimeInterval(590), "载荷：\(first!.offer.address)")
    try require(first!.poll() == .waiting, "应在等待")
    do { _ = try PairingSession(); throw Failure("第二个配对未被拒绝") } catch { try require(hostErrorCode(error) == "pairing_busy", "并发配对：\(error)") }
    var redeem = f.env
    redeem["SSH_CONNECTION"] = "100.64.0.7 50000 100.64.0.1 22"
    redeem["PATH"] = fakeBin + ":/usr/bin:/bin"
    let phone = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm-iphone"
    let r = try run(f.host, ["pair-redeem"], env: redeem, input: phone + "\n")
    try require(r.code == 0, "redeem：\(r.out)")
    try require(first!.poll() == .redeemed(device: "Test iPhone"), "兑换后应带设备名")
    let devices = KiteHelper.devices()
    try require(devices.count == 1 && devices[0].name == "Test iPhone" && devices[0].tailnetOnly && devices[0].fingerprint.hasPrefix("SHA256:"), "设备列表：\(devices)")
    let keygen = try run("/usr/bin/ssh-keygen", ["-lf", "-"], env: f.env, input: phone + "\n").out
    try require(keygen.contains(devices[0].fingerprint), "指纹与 ssh-keygen 不同：\(keygen)")
    // A second phone, then revoke only the first.
    let other = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy"
    try require(try run(f.host, ["authorize", other, "--label", "ipad"], env: f.env).code == 0, "授权第二台")
    let listing = try run(f.host, ["devices"], env: f.env).out
    try require(listing.contains("Test iPhone") && listing.contains("ipad"), "devices 输出：\(listing)")
    try require(try run(f.host, ["deauthorize", "--key", devices[0].fingerprint], env: f.env).code == 0, "撤销一台")
    let keys = try String(contentsOfFile: f.home + "/.ssh/authorized_keys", encoding: .utf8)
    try require(!keys.contains("vibeterm:iphone") && keys.contains("vibeterm:ipad"), "逐台撤销错误：\(keys)")
    try require(try run(f.host, ["deauthorize", "--key", devices[0].fingerprint], env: f.env).code != 0, "重复撤销应报不存在")
    // Cancel voids the code (the first session's run lock goes with it).
    first = nil
    _ = first
    let second = try PairingSession()
    second.cancel()
    try require(second.poll() == .cancelled && !(try String(contentsOfFile: f.home + "/.ssh/authorized_keys", encoding: .utf8)).contains("vibeterm:pairing"), "作废未删配对密钥")
    _ = try f.tm(["kill-server"])
}

test("list 去重：同一 session id 只出现一次，保留状态最新的一条（X1）") {
    let a = "11111111-2222-4333-8444-555555555555", b = "11111111-2222-4333-8444-666666666666"
    let rows: [[String: Any]] = [
        ["id": a, "number": 1, "state": "gone"],
        ["id": b, "number": 2, "state": "running"],
        ["id": a, "number": 1, "state": "running", "activity": "working", "activity_at": "2026-10-22T10:00:00Z"],
        ["id": a, "number": 1, "state": "running", "activity": "idle", "activity_at": "2026-10-22T09:00:00Z"],
        ["id": b, "number": 2, "state": "exited"],
    ]
    let unique = SessionListing.unique(rows)
    try require(unique.compactMap { $0["id"] as? String } == [a, b], "去重后顺序/条数：\(unique.map { $0["id"] ?? "" })")
    try require(unique[0]["activity_at"] as? String == "2026-10-22T10:00:00Z" && unique[0]["state"] as? String == "running", "a 未保留最新状态：\(unique[0])")
    try require(unique[1]["state"] as? String == "running", "b 未保留在线状态：\(unique[1])")
    let f = try Fixture()
    _ = try transcriptFixture(f)
    let listed = try f.result(f.rpc("list", [:]))["sessions"] as? [[String: Any]] ?? []
    try require(listed.count == 1, "list 条数：\(listed.count)")
}

// MARK: 0.11.1 — repairable installs (DB1), versioned bundled tmux (D1 应修 1), pairing scheme
// (DB6), command-line language (DB4), install lock, CRLF keys, revoke read errors

func writeScript(_ path: String, _ body: String) throws {
    try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    _ = chmod(path, 0o755)
}
func cliStatus(_ f: Fixture, _ extra: [String: String] = [:]) throws -> [String: Any] {
    try json(run(f.host, ["status", "--prefix-home", f.home], env: f.env.merging(extra) { $1 }).out)
}
/// In-process calls with the fixture's environment (HOME, state, socket), restored afterwards.
func withFixtureEnvironment<T>(_ f: Fixture, _ extra: [String: String] = [:], _ body: () throws -> T) rethrows -> T {
    let saved = ProcessInfo.processInfo.environment
    let env = f.env.merging(extra) { $1 }
    let keys = ["HOME", "VIBETERM_STATE_DIR", "VIBETERM_TMUX_SOCKET", "VIBETERM_TMUX_BIN", "VIBETERM_AUTHORIZED_KEYS"] + Array(extra.keys)
    for k in keys { if let v = env[k] { setenv(k, v, 1) } else { unsetenv(k) } }
    defer { for k in keys { if let v = saved[k] { setenv(k, v, 1) } else { unsetenv(k) } } }
    return try body()
}

test("0.11.1 半装恢复：先写进行中标记、中断后 status=incomplete 并由重装修复；无标记但与包内逐字节相同的文件算自己的") {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm"
    let app = try fakeBundle(f)
    // An install that stopped after its first files (the in-progress marker is written first).
    try FileManager.default.createDirectory(atPath: share + "/bin", withIntermediateDirectories: true)
    try (installInProgressText + "\n").write(toFile: share + "/.install-in-progress", atomically: true, encoding: .utf8)
    try FileManager.default.copyItem(atPath: f.host, toPath: share + "/bin/vibe-host")
    var status = try cliStatus(f)
    try require(status["state"] as? String == "incomplete" && status["repairable"] as? Bool == true && status["problem_code"] as? String == "install_incomplete", "半装状态：\(status)")
    let repaired = try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env)
    try require(repaired.code == 0, "修复安装：\(repaired.err)")
    status = try cliStatus(f)
    try require(status["state"] as? String == "managed" && status["adoptable"] as? Bool == true, "修复后：\(status)")
    try require(!FileManager.default.fileExists(atPath: share + "/.install-in-progress"), "进行中标记未删除")
    // 0.11.0 wrote binaries before its marker: no marker at all, files identical to the bundle.
    try FileManager.default.removeItem(atPath: share + "/.installed-by-vibeterm")
    let installer = Installer(home: f.home, testMode: true)
    let source = try InstallSource.bundle(app)
    try withFixtureEnvironment(f) {
        try require(installer.status().state == .foreign, "不给来源时无标记文件应判外来")
        let st = installer.status(source: source)
        try require(st.state == .incomplete && st.repairable, "与包内相同的文件应可修复：\(st.state) \(st.problemPath ?? "")")
        _ = try installer.install(from: source)
        try require(installer.status(source: source).state == .managed, "修复后应为 managed")
    }
    // A different helper without a marker is still not ours.
    try FileManager.default.removeItem(atPath: share + "/.installed-by-vibeterm")
    try writeScript(share + "/bin/vibe-host", "echo 0.10.12")
    try withFixtureEnvironment(f) {
        let st = installer.status(source: source)
        try require(st.state == .foreign && st.problemCode == "foreign_file" && st.problemPath == share + "/bin/vibe-host", "外来助手：\(st.state) \(st.problemPath ?? "nil")")
    }
}

test("0.11.1 助手不应答 = unknown（不归 foreign、不自动更新）；助手坏了 = broken（可修复）；卸载 unlink 失败保留标记") {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm"
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    // Busy Mac: the helper does not answer `version` in time.
    try writeScript(share + "/bin/vibe-host", "sleep 3; echo 0.11.1")
    var status = try cliStatus(f, ["VIBETERM_VERSION_TIMEOUT": "0.5"])
    try require(status["state"] as? String == "managed" && status["version_unknown"] as? Bool == true && status["adoptable"] as? Bool == false && status["repairable"] as? Bool == true, "超时：\(status)")
    try require(Installer.versionProbe(of: share + "/bin/vibe-host", timeout: 0.5) == .timeout, "versionProbe 超时")
    // Broken: it runs and fails.
    try writeScript(share + "/bin/vibe-host", "exit 1")
    status = try cliStatus(f)
    try require(status["state"] as? String == "broken" && status["problem_code"] as? String == "helper_broken" && status["repairable"] as? Bool == true, "损坏：\(status)")
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "修复损坏的助手")
    try require(try cliStatus(f)["state"] as? String == "managed", "修复后")
    // Cached by file identity: the same file is asked once.
    let before = SpawnCounter.count
    _ = Installer.versionProbe(of: f.host); _ = Installer.versionProbe(of: f.host)
    try require(SpawnCounter.count - before <= 1, "版本号未缓存：\(SpawnCounter.count - before) 次")
    // Uninstall whose unlinks fail: the marker stays, a retry finishes.
    _ = chmod(share + "/bin", 0o555)
    let first = try run(f.host, ["uninstall", "--force-keep-sessions", "--prefix-home", f.home], env: f.env)
    _ = chmod(share + "/bin", 0o755)
    try require(first.code == 6 && first.err.contains(share + "/bin/tmux"), "unlink 失败应列出 tmux 并返回 6：\(first.code) \(first.err)")
    try require(FileManager.default.isExecutableFile(atPath: share + "/bin/tmux"), "别名删除失败时，重试仍需要它指向的二进制")
    try require(FileManager.default.fileExists(atPath: share + "/.installed-by-vibeterm") && FileManager.default.fileExists(atPath: share + "/bin/vibe-host"), "标记被删")
    let retry = try run(f.host, ["uninstall", "--force-keep-sessions", "--prefix-home", f.home], env: f.env)
    try require(retry.code == 0 && !FileManager.default.fileExists(atPath: share + "/.installed-by-vibeterm") && !FileManager.default.fileExists(atPath: share + "/bin/vibe-host"), "重试卸载：\(retry.err)")
}

test("0.11.1 随包 tmux 按版本命名：bin/tmux-<版本> + bin/tmux 链接；记录写版本文件；运行中服务的旧版本保留到服务结束", requiresTmux: true) {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let share = f.home + "/.local/share/vibeterm"
    let real = URL(fileURLWithPath: f.tmux).resolvingSymlinksInPath().path
    let version = try run(real, ["-V"], env: f.env).out.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "tmux ", with: "")
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    try require(try FileManager.default.destinationOfSymbolicLink(atPath: share + "/bin/tmux") == "tmux-" + version, "bin/tmux 应链接到 tmux-\(version)")
    try require(FileManager.default.contentsEqual(atPath: share + "/bin/tmux-" + version, andPath: real), "版本文件内容")
    var env = f.env; env.removeValue(forKey: "VIBETERM_TMUX_BIN"); env["PATH"] = "/usr/bin:/bin"
    try require(try run(f.host, ["start"], env: env).code == 0, "start")
    let record = try json(String(contentsOfFile: f.root + "/state/server-origin.json", encoding: .utf8))
    try require(record["tmux_path"] as? String == share + "/bin/tmux-" + version, "记录应为版本文件：\(record)")
    // A newer bundled tmux (a wrapper that reports another version).
    let newer = f.root + "/tmux-new"
    try writeScript(newer, "[ \"$1\" = -V ] && { echo 'tmux 9.9z'; exit 0; }\nexec '\(real)' \"$@\"")
    let app2 = try fakeBundle(f, tmux: newer)
    try require(try run(f.host, ["install", "--from-bundle", app2, "--prefix-home", f.home], env: f.env).code == 0, "升级 tmux")
    try require(try FileManager.default.destinationOfSymbolicLink(atPath: share + "/bin/tmux") == "tmux-9.9z", "链接未切换")
    try require(FileManager.default.fileExists(atPath: share + "/bin/tmux-" + version), "运行中服务的 tmux 被删")
    let hello = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"hello"}"#).out)
    try require(((hello["result"] as? [String: Any])?["tmux"] as? [String: Any])?["path"] as? String == share + "/bin/tmux-" + version, "客户端应跟随服务端的版本：\(hello)")
    _ = try run(share + "/bin/tmux-" + version, ["-S", f.socket, "kill-server"], env: env)
    usleep(200_000)
    try require(try run(f.host, ["install", "--from-bundle", app2, "--prefix-home", f.home], env: f.env).code == 0, "再装")
    try require(!FileManager.default.fileExists(atPath: share + "/bin/tmux-" + version), "服务结束后旧版本应清掉")
    try require(try run(f.host, ["uninstall", "--prefix-home", f.home], env: f.env).code == 0, "卸载")
    try require(((try? FileManager.default.contentsOfDirectory(atPath: share + "/bin")) ?? []).filter { $0.hasPrefix("tmux") }.isEmpty, "卸载后仍有 tmux 文件")
}

test("0.11.1 旧记录（0.10.x，无 tmux_path）+ 不同版本的运行中服务端：客户端用服务端自己的二进制", requiresTmux: true) {
    let f = try Fixture()
    var env = f.env; env.removeValue(forKey: "VIBETERM_TMUX_BIN"); env["PATH"] = "/usr/bin:/bin"
    let real = URL(fileURLWithPath: f.tmux).resolvingSymlinksInPath().path
    // The bundled copy is installed, but the server runs from another binary (Homebrew's, say).
    let installed = f.home + "/.local/share/vibeterm/bin/tmux"
    try FileManager.default.createDirectory(atPath: (installed as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: real, toPath: installed)
    let brew = f.root + "/cellar/tmux"
    try FileManager.default.createDirectory(atPath: f.root + "/cellar", withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: real, toPath: brew)
    _ = try run(brew, ["-S", f.socket, "-f", "/dev/null", "new-session", "-d", "-s", "vt-old", "/bin/cat"], env: env)
    let pid = Int(try run(brew, ["-S", f.socket, "display-message", "-p", "#{pid}"], env: env).out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    try encoded(["server_pid": pid, "origin": "local-terminal", "started_at": "x"]).write(toFile: f.root + "/state/server-origin.json", atomically: true, encoding: .utf8)
    let hello = try json(run(f.host, ["rpc"], env: env, input: #"{"v":1,"op":"hello"}"#).out)
    let used = ((hello["result"] as? [String: Any])?["tmux"] as? [String: Any])?["path"] as? String ?? "nil"
    try require(Installer.realPath(used) == Installer.realPath(brew), "应使用运行中服务端的 tmux：\(used)")
    _ = try run(brew, ["-S", f.socket, "kill-server"], env: env)
}

test("0.11.1 配对链接 scheme：config.json 的 pair_scheme（App 写入），没有时 vibeterm；写入保留其他键", requiresTmux: true) {
    let f = try Fixture()
    let hk = f.root + "/hostkey.pub"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@test\n".write(toFile: hk, atomically: true, encoding: .utf8)
    let pairEnv = ["VIBETERM_PAIR_IP": "100.64.0.5", "VIBETERM_PAIR_SKIP_SSH_CHECK": "1", "VIBETERM_PAIR_HOSTKEY": hk, "VIBETERM_PAIR_NOWAIT": "1"]
    let config = f.root + "/state/config.json"
    func cliLink() throws -> String {
        let r = try run(f.host, ["pair"], env: f.env.merging(pairEnv) { $1 })
        return (try? json(r.out.split(separator: "\n").last.map(String.init) ?? ""))?["link"] as? String ?? "nil: \(r.out)\(r.err)"
    }
    try require(try cliLink().hasPrefix("vibeterm://pair?"), "默认 scheme")
    try withFixtureEnvironment(f) {
        try PairScheme.set("vibeterm")
        try require(!FileManager.default.fileExists(atPath: config), "默认值不应写文件")
        try PairScheme.set("kitestring")
        try require(PairScheme.current == "kitestring", "读回")
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: config))) as! [String: Any]
        object["other"] = 1
        try JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: config))
        try PairScheme.set("kitestring2")
        object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: config))) as! [String: Any]
        try require(object["other"] as? Int == 1 && object["pair_scheme"] as? String == "kitestring2", "其他键被丢：\(object)")
        do { try PairScheme.set("Bad Scheme"); throw Failure("非法 scheme 未拒绝") } catch { try require(hostErrorCode(error) == "bad_request", "非法 scheme：\(error)") }
    }
    try require(try cliLink().hasPrefix("kitestring2://pair?"), "CLI 未用配置的 scheme：\(try cliLink())")
    try #"{"pair_scheme":"../x"}"#.write(toFile: config, atomically: true, encoding: .utf8)
    try require(try cliLink().hasPrefix("vibeterm://pair?"), "非法值应回落 vibeterm")
    _ = try f.tm(["kill-server"])
}

test("配对链接 scheme：pair_scheme_override 优先，App 每次启动写 pair_scheme 也盖不掉", requiresTmux: true) {
    let f = try Fixture()
    let config = f.root + "/state/config.json"
    func write(_ text: String) throws { try text.write(toFile: config, atomically: true, encoding: .utf8) }
    try withFixtureEnvironment(f) {
        try PairScheme.set("kitestring")
        try write(#"{"pair_scheme":"kitestring","pair_scheme_override":"vibeterm"}"#)
        try require(PairScheme.current == "vibeterm", "override 未优先")
        for scheme in ["kitestring", "kitestring2"] {   // what HelperLaunch does at each launch
            try PairScheme.set(scheme)
            try require(PairScheme.current == "vibeterm", "启动写入盖掉了 override：\(PairScheme.current)")
        }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: config))) as! [String: Any]
        try require(object["pair_scheme"] as? String == "kitestring2" && object["pair_scheme_override"] as? String == "vibeterm", "键被丢：\(object)")
        for bad in [#""../x""#, "1", "null"] {
            try write(#"{"pair_scheme":"kitestring","pair_scheme_override":\#(bad)}"#)
            try require(PairScheme.current == "kitestring", "无效 override（\(bad)）应回落 pair_scheme")
        }
    }
    _ = try f.tm(["kill-server"])
}

test("0.11.1 命令行按 VIBETERM_LANG / LC_ALL / LANG 选中英西，没有就英文；App 用错误码与 detail") {
    let f = try Fixture()
    let share = f.home + "/.local/share/vibeterm"
    try "set -g mouse on\n".write(toFile: share + "/tmux.conf", atomically: true, encoding: .utf8)
    let app = try fakeBundle(f)
    func refused(_ lang: [String: String?]) throws -> String {
        var env = f.env
        for key in ["VIBETERM_LANG", "LC_ALL", "LC_MESSAGES", "LANG"] { env.removeValue(forKey: key) }
        for (k, v) in lang { if let v { env[k] = v } }
        let r = try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: env)
        try require(r.code != 0, "外来配置未拒绝")
        return r.err
    }
    try require(try refused(["LANG": "en_US.UTF-8"]).contains("Not touched because it was not installed by Kitestring or VibeTerm: " + share + "/tmux.conf"), "英文：\(try refused(["LANG": "en_US.UTF-8"]))")
    try require(try refused(["LANG": "es_ES.UTF-8"]).contains("No se modificó"), "西文")
    try require(try refused(["LANG": "en_US.UTF-8", "LC_ALL": "zh_CN.UTF-8"]).contains("拒绝覆盖"), "LC_ALL 优先")
    try require(try refused(["LANG": "zh_CN.UTF-8", "VIBETERM_LANG": "es"]).contains("No se modificó"), "VIBETERM_LANG 优先")
    try require(try refused([:]).contains("Not touched"), "未设置时应为英文")
    do { _ = try Installer(home: f.home, testMode: true).install(from: InstallSource.bundle(app)); throw Failure("未拒绝") } catch {
        try require(hostErrorCode(error) == "foreign_file" && hostErrorDetail(error) == share + "/tmux.conf", "错误码与 detail：\(error)")
        try require(hostErrorText(error, language: .en).hasPrefix("Not touched") && hostErrorText(error, language: .zh).contains("拒绝覆盖"), "hostErrorText")
    }
}

test("0.11.1 doctor 正文按 VIBETERM_LANG / LC_ALL / LANG 选中英西（DX），id、状态与值不翻译；doctor RPC 缺省中文、按 lang 选中英西（DL）") {
    let f = try Fixture()
    let dir = f.root + "/etc-ssh"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@example\n".write(toFile: dir + "/ssh_host_ed25519_key.pub", atomically: true, encoding: .utf8)
    f.env["VIBETERM_SSH_HOST_KEY_DIR"] = dir
    func doctor(_ lang: [String: String]) throws -> String {
        var env = f.env
        for key in ["VIBETERM_LANG", "LC_ALL", "LC_MESSAGES", "LANG"] { env.removeValue(forKey: key) }
        for (k, v) in lang { env[k] = v }
        let r = try run(f.host, ["doctor"], env: env)
        try require(r.code == 0, "doctor 退出码 \(r.code)：\(r.err)")
        return r.out
    }
    func hasCJK(_ text: String) -> Bool { text.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) } }
    let en = try doctor(["LANG": "en_US.UTF-8"]), es = try doctor(["LANG": "es_ES.UTF-8"]), zh = try doctor(["LANG": "zh_CN.UTF-8"])
    let none = try doctor([:]), override = try doctor(["LANG": "zh_CN.UTF-8", "VIBETERM_LANG": "es"])
    let fingerprint = "ED25519 SHA256:"
    try require(en.contains("[info] ssh_session: This is not an SSH session") && en.contains("[info] host_key: SSH host key fingerprints") && en.contains(fingerprint), "英文：\(en)")
    try require(en.contains("[ok] helper: vibe-host \(helperVersion), protocol 1") && en.contains("[warn] agent_override_claude: A test agent override is set"), "英文 id/状态/值：\(en)")
    try require(!hasCJK(en), "英文 doctor 仍有中文：\(en.split(separator: "\n").filter { hasCJK(String($0)) }.joined(separator: "\n"))")
    try require(es.contains("[info] ssh_session: Esta no es una sesión SSH") && es.contains("[info] host_key: Huellas de la clave SSH del host") && es.contains(fingerprint), "西文：\(es)")
    try require(!hasCJK(es), "西文 doctor 仍有中文：\(es.split(separator: "\n").filter { hasCJK(String($0)) }.joined(separator: "\n"))")
    try require(zh.contains("[info] ssh_session: 当前不是 SSH 会话") && zh.contains("[ok] helper: vibe-host \(helperVersion)，协议 1") && zh.contains(fingerprint), "中文：\(zh)")
    try require(none.contains("This is not an SSH session"), "未设置时应为英文")
    try require(override.contains("Esta no es una sesión SSH"), "VIBETERM_LANG 优先")
    // Same checks, same order, in every language: only the wording changes.
    func ids(_ text: String) -> [String] { text.split(separator: "\n").map { String($0.prefix { $0 != ":" }) } }
    try require(ids(en) == ids(zh) && ids(es) == ids(zh), "三语的检查项与状态不一致：\(ids(en)) vs \(ids(zh))")
    // The phone's doctor RPC is unchanged (Chinese), whatever the helper's environment says.
    f.env["LANG"] = "en_US.UTF-8"; f.env.removeValue(forKey: "VIBETERM_LANG")
    let checks = try f.result(f.rpc("doctor"))["checks"] as? [[String: Any]] ?? []
    try require(checks.contains { $0["id"] as? String == "ssh_session" && $0["message"] as? String == "当前不是 SSH 会话" }, "doctor RPC 应保持中文：\(checks)")
    // DL: the phone's own language through `lang` (zh-Hans | en | es); missing or unknown keeps Chinese.
    func rpcDoctor(_ lang: String?) throws -> [[String: Any]] {
        try f.result(f.rpc("doctor", lang.map { ["lang": $0] } ?? [:]))["checks"] as? [[String: Any]] ?? []
    }
    func message(_ checks: [[String: Any]], _ id: String) -> String { checks.first { $0["id"] as? String == id }?["message"] as? String ?? "" }
    func shape(_ checks: [[String: Any]]) -> [String] { checks.map { "\($0["id"] ?? "")/\($0["layer"] ?? "")/\($0["status"] ?? "")" } }
    func rpcText(_ checks: [[String: Any]]) -> String { checks.map { "\($0["id"] ?? ""): \($0["message"] ?? "")" }.joined(separator: "\n") }
    let rpcEn = try rpcDoctor("en"), rpcEs = try rpcDoctor("es"), rpcZh = try rpcDoctor("zh-Hans")
    try require(message(rpcEn, "ssh_session") == "This is not an SSH session" && message(rpcEn, "helper") == "vibe-host \(helperVersion), protocol 1", "doctor RPC lang=en：\(rpcText(rpcEn))")
    try require(message(rpcEn, "agent_override_claude").hasPrefix("A test agent override is set") && !hasCJK(rpcText(rpcEn)), "doctor RPC lang=en 仍有中文：\(rpcText(rpcEn).split(separator: "\n").filter { hasCJK(String($0)) })")
    try require(message(rpcEs, "ssh_session") == "Esta no es una sesión SSH" && message(rpcEs, "agent_override_claude").hasPrefix("Hay una sustitución de agente de prueba") && !hasCJK(rpcText(rpcEs)), "doctor RPC lang=es：\(rpcText(rpcEs))")
    try require(message(rpcZh, "ssh_session") == "当前不是 SSH 会话" && message(rpcZh, "helper") == "vibe-host \(helperVersion)，协议 1", "doctor RPC lang=zh-Hans：\(rpcText(rpcZh))")
    try require(message(try rpcDoctor("fr"), "ssh_session") == "当前不是 SSH 会话" && message(try rpcDoctor("en-GB"), "ssh_session") == "This is not an SSH session", "未知 lang 应为中文、带地区的 en-GB 应为英文")
    try require(shape(rpcEn) == shape(checks) && shape(rpcEs) == shape(checks) && shape(rpcZh) == shape(checks), "三语 RPC 的 id/layer/status 不一致：\(shape(rpcEn)) vs \(shape(checks))")
    try require(!rpcEn.contains { $0["id"] as? String == "host_key" }, "doctor RPC 不带 host_key")
    try require(try f.result(f.rpc("doctor", ["lang": 3]))["checks"] != nil, "lang 非字符串时应照旧（中文）而非报错")
    let features = try f.result(f.rpc("hello"))["features"] as? [String] ?? []
    try require(features.contains("doctor_lang") && features.contains("doctor"), "hello.features 应含 doctor_lang：\(features)")
    // In-process, as the App calls it (KiteHelper.diagnostics(language: .app)): the fixture's environment.
    let saved = ProcessInfo.processInfo.environment
    for (k, v) in f.env { setenv(k, v, 1) }
    defer { for k in f.env.keys { if let v = saved[k] { setenv(k, v, 1) } else { unsetenv(k) } } }
    let inProcess = KiteHelper.diagnostics(language: .es)
    // (ssh_session follows this process's own SSH_CONNECTION, so another line is checked here.)
    try require(inProcess.contains("[warn] agent_override_claude: Hay una sustitución de agente de prueba") && inProcess.contains("[info] host_key: Huellas de la clave SSH del host") && !hasCJK(inProcess), "KiteHelper.diagnostics(language: .es)：\(inProcess)")
}

// 0.12.0: doctor --json (one object, exit 1 on a failed check), devices --json, the slow-request log
// and the agent availability cache: what an installing agent reads.
do {
    let f = try Fixture()
    var env = f.env
    env["VIBETERM_SLOW_LOG_MS"] = "0"   // record every request
    env["VIBETERM_LANG"] = "zh-Hans"
    // 0.14.0: English for the agent unless VIBETERM_LANG names the customer's language; the shell's
    // own LANG does not change it.
    var agentEnv = env; agentEnv.removeValue(forKey: "VIBETERM_LANG"); agentEnv["LANG"] = "zh_CN.UTF-8"
    let r = try run(f.host, ["doctor", "--json"], env: agentEnv)
    let object = try json(r.out)
    let checks = object["checks"] as? [[String: Any]] ?? []
    let failed = checks.filter { $0["status"] as? String == "fail" }.count
    try require(object["v"] as? Int == 1 && object["helper_version"] as? String == helperVersion && !checks.isEmpty, "doctor --json 结构：\(r.out.prefix(300))")
    try require(object["failed"] as? Int == failed && object["ok"] as? Bool == (failed == 0), "doctor --json 计数：failed=\(failed) \(object["failed"] ?? "nil") ok=\(object["ok"] ?? "nil")")
    try require(r.code == (failed == 0 ? 0 : 1), "doctor --json 退出码 \(r.code)，失败项 \(failed)")
    let messages = checks.compactMap { $0["message"] as? String }.joined(separator: "\n")
    try require(!messages.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) }, "doctor --json 的文案应为英文（给代理读）：\(messages.prefix(200))")
    func jsonChecks(_ lang: String) throws -> [[String: Any]] {
        var e = agentEnv; e["VIBETERM_LANG"] = lang
        return try json(run(f.host, ["doctor", "--json"], env: e).out)["checks"] as? [[String: Any]] ?? []
    }
    let esChecks = try jsonChecks("es"), zhChecks = try jsonChecks("zh-Hans")
    let esMessages = esChecks.compactMap { $0["message"] as? String }.joined(separator: "\n")
    try require(!cliHasCJK(esMessages) && esMessages.contains("protocolo"), "VIBETERM_LANG=es 的 doctor --json 应为西文：\(esMessages.prefix(200))")
    try require(zhChecks.contains { $0["id"] as? String == "helper" && ($0["message"] as? String ?? "").contains("，协议 ") }, "VIBETERM_LANG=zh-Hans 的 doctor --json 应为中文")
    func shape(_ c: [[String: Any]]) -> [String] { c.map { "\($0["id"] ?? "")/\($0["status"] ?? "")" } }
    try require(shape(esChecks) == shape(checks) && shape(zhChecks) == shape(checks), "三语 doctor --json 的 id/status 应一致")
    let bad = try run(f.host, ["doctor", "--json", "--port", "0"], env: env)
    try require(bad.code != 0, "非法端口应报错")
    // devices --json: an array, empty here.
    let devices = try json(run(f.host, ["devices", "--json"], env: env).out)
    try require((devices["devices"] as? [Any])?.isEmpty == true && devices["v"] as? Int == 1, "devices --json：\(devices)")
    // The slow log: an RPC is recorded (threshold 0), op and ms only; a CLI command is not.
    let log = f.root + "/state/slow-rpc.log"
    _ = try run(f.host, ["rpc"], env: env, input: try encoded(["v": 1, "op": "hello"]))
    let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
    try require(text.contains("\"op\":\"hello\"") && text.contains("\"ms\":"), "慢请求日志应记录 hello：\(text.prefix(200))")
    try require(!text.contains("params") && !text.contains(f.home), "慢请求日志只记操作名与毫秒：\(text.prefix(200))")
    let plain = try run(f.host, ["doctor"], env: env).out
    try require(plain.contains("[info] slow_rpc: 慢请求记录"), "doctor 应汇报慢请求日志：\(plain)")
    // The agent availability cache: a fresh entry for this login shell answers hello without a shell.
    let shell = getpwuid(getuid())?.pointee.pw_shell.flatMap { String(cString: $0) } ?? "/bin/zsh"
    let cache: [String: Any] = ["v": 1, "shell": shell, "at": Date().timeIntervalSince1970, "agents": ["claude": "login", "codex": "interactive"]]
    try JSONSerialization.data(withJSONObject: cache).write(to: URL(fileURLWithPath: f.root + "/state/agents.json"))
    let hello = try f.result(try f.rpc("hello"))
    let agents = hello["agents"] as? [String: [String: Any]] ?? [:]
    try require(agents["claude"]?["via"] as? String == "login" && agents["codex"]?["via"] as? String == "interactive", "hello 应采用缓存的探测结果：\(agents)")
    // 0.18.1: a missing agy (no `missing_until`) does not send hello back to the shells.
    try require(agents["agy"]?["found"] as? Bool == false, "缓存里没有 agy 应答未安装：\(agents)")
    passed += 1
    print("PASS doctor --json / devices --json / slow log / agent cache")
} catch {
    failed += 1
    print("FAIL doctor --json / slow log / agent cache: \(error)")
}

test("0.11.1 安装锁：锁被占用时报 install_busy；两个并发安装依次完成") {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let app = try fakeBundle(f)
    try FileManager.default.createDirectory(atPath: f.root + "/state", withIntermediateDirectories: true)
    let fd = open(f.root + "/state/install.lock", O_CREAT | O_RDWR, 0o600)
    try require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "测试拿不到锁")
    let busy = try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env.merging(["VIBETERM_INSTALL_LOCK_WAIT": "0.3"]) { $1 })
    _ = flock(fd, LOCK_UN); _ = close(fd)
    try require(busy.code != 0 && busy.err.contains("另一个安装或卸载正在进行") && !FileManager.default.fileExists(atPath: f.home + "/.local/share/vibeterm/bin/vibe-host"), "占锁时应拒绝且不写文件：\(busy.err)")
    let processes = (0..<2).map { _ -> Process in
        let p = Process(); p.executableURL = URL(fileURLWithPath: f.host)
        p.arguments = ["install", "--from-bundle", app, "--prefix-home", f.home]; p.environment = f.env
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        return p
    }
    for p in processes { try p.run() }
    for p in processes { p.waitUntilExit() }
    try require(processes.allSatisfy { $0.terminationStatus == 0 }, "并发安装：\(processes.map(\.terminationStatus))")
    try require(try cliStatus(f)["state"] as? String == "managed", "并发安装后状态")
}

test("0.11.1 authorized_keys 带 CRLF 时标签不含 \\r；撤销时读不了文件报 permission_denied 而不是「没有这台设备」") {
    let line = AuthorizedKeyLine.parse("restrict,pty,command=\"/x/vibe-host ssh-gate\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm:iphone\r")
    try require(line?.vibetermLabel == "iphone", "CRLF 标签：\(String(describing: line?.vibetermLabel))")
    let f = try Fixture()
    let keys = f.home + "/.ssh/authorized_keys"
    try require(try run(f.host, ["authorize", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz", "--label", "phone"], env: f.env).code == 0, "授权")
    _ = chmod(keys, 0o000)
    let r = try run(f.host, ["deauthorize", "--key", "SHA256:abc"], env: f.env)
    _ = chmod(keys, 0o600)
    try require(r.code != 0 && r.err.contains("无法读取") && !r.err.contains("没有这台设备"), "读失败的说法：\(r.err)")
}

test("0.11.1 uninstall --force-keep-sessions：会话继续运行、文件删除（App 卸载窗口「保留它们继续运行」）", requiresTmux: true) {
    let f = try Fixture()
    try FileManager.default.removeItem(atPath: f.config)
    let app = try fakeBundle(f)
    try require(try run(f.host, ["install", "--from-bundle", app, "--prefix-home", f.home], env: f.env).code == 0, "安装")
    try require(try run(f.host, ["start"], env: f.env).code == 0, "start")
    let made = try f.create("shell")
    let r = try run(f.host, ["uninstall", "--force-keep-sessions", "--prefix-home", f.home], env: f.env)
    try require(r.code == 0, "卸载：\(r.err)")
    try require(!FileManager.default.fileExists(atPath: f.home + "/.local/share/vibeterm/bin/vibe-host"), "助手未删")
    let panes = try run(f.tmux, ["-S", f.socket, "list-panes", "-a", "-F", "#{pane_dead}"], env: f.env)
    try require(panes.code == 0 && panes.out.split(separator: "\n").contains("0"), "会话被停：\(panes.out)\(panes.err) \(made["id"] ?? "")")
    _ = try run(f.tmux, ["-S", f.socket, "kill-server"], env: f.env)
}

// 0.13.0 (rpc_lang): the request envelope's top-level `lang` (zh-Hans | en | es) words errors,
// transcript notes, model and command descriptions and the history note; missing keeps Chinese.
func rpcLang(_ f: Fixture, _ op: String, _ params: [String: Any] = [:], lang: String?) throws -> [String: Any] {
    var request: [String: Any] = ["v": 1, "op": op, "params": params]
    if let lang { request["lang"] = lang }
    return try f.raw(try encoded(request))
}
func errorMessage(_ response: [String: Any]) -> String { (response["error"] as? [String: Any])?["message"] as? String ?? "" }

test("0.13.0 RPC 信封 lang：错误按 en/es 返回、无中文；缺省与 zh-Hans 与今天的中文逐字相同；doctor 的 params.lang 优先于信封；hello 带 rpc_lang") {
    let f = try Fixture()
    // Missing / zh-Hans / unknown: today's Chinese, byte for byte.
    for lang in [nil, "zh-Hans", "fr"] as [String?] {
        try require(errorMessage(try rpcLang(f, "nope", lang: lang)) == "未知操作：nope", "中文未知操作（lang=\(lang ?? "nil")）")
        try require(errorMessage(try rpcLang(f, "rename", ["title": "x"], lang: lang)) == "缺少参数 id", "中文缺少参数")
        try require(errorMessage(try rpcLang(f, "create", ["agent": "claude", "cwd": f.home, "args": []], lang: lang)) == "远程创建不支持附加参数", "中文 args")
    }
    let en = try rpcLang(f, "nope", lang: "en"), es = try rpcLang(f, "nope", lang: "es")
    try require(f.error(en) == "unknown_op" && f.error(es) == "unknown_op", "错误码不随语言变化")
    try require(errorMessage(en).contains("nope") && !HostTextProbe.hasCJK(errorMessage(en)), "英文未知操作：\(errorMessage(en))")
    try require(errorMessage(es).contains("nope") && !HostTextProbe.hasCJK(errorMessage(es)) && errorMessage(es) != errorMessage(en), "西文未知操作：\(errorMessage(es))")
    let missing = try rpcLang(f, "rename", ["title": "x"], lang: "en-US")
    try require(errorMessage(missing).contains("id") && !HostTextProbe.hasCJK(errorMessage(missing)), "带地区的 en-US：\(errorMessage(missing))")
    for (params, label) in [(["agent": "other", "cwd": f.home], "invalid_agent"), (["agent": "claude", "cwd": "relative"], "invalid_path"),
                            (["agent": "claude", "cwd": f.home, "args": []], "bad_request"), (["agent": "claude", "cwd": f.home, "login": "yes"], "bad_request")] as [([String: Any], String)] {
        for lang in ["en", "es"] {
            let r = try rpcLang(f, "create", params, lang: lang)
            try require(f.error(r) == label && !errorMessage(r).isEmpty && !HostTextProbe.hasCJK(errorMessage(r)), "\(label) \(lang)：\(errorMessage(r))")
        }
    }
    try require(errorMessage(try rpcLang(f, "rename", ["id": "../x", "title": "x"], lang: "es")) == "El identificador de sesión no es válido." ||
                !HostTextProbe.hasCJK(errorMessage(try rpcLang(f, "rename", ["id": "../x", "title": "x"], lang: "es"))), "invalid_id es")
    try require(errorMessage(try rpcLang(f, "transcript", ["id": "11111111-2222-4333-8444-555555555555"], lang: "en")) == "No such session.", "session_not_found en")
    try require(errorMessage(try rpcLang(f, "transcript", ["id": "11111111-2222-4333-8444-555555555555"], lang: "es")) == "No existe esa sesión.", "session_not_found es")
    // Too large or malformed to parse: the bytes' own "lang" still picks the language.
    let big = #"{"v":1,"lang":"en","op":"list","params":{"x":""# + String(repeating: "x", count: 65600) + #""}}"#
    let tooLarge = try f.raw(big)
    try require(f.error(tooLarge) == "too_large" && !HostTextProbe.hasCJK(errorMessage(tooLarge)), "too_large en：\(errorMessage(tooLarge))")
    try require(errorMessage(try f.raw(String(repeating: "x", count: 65537))) == "请求超过 64 KiB", "too_large 缺省中文")
    try require(!HostTextProbe.hasCJK(errorMessage(try f.raw(#"{"v":1,"lang":"es","op":"#))), "坏 JSON es")
    try require(errorMessage(try f.raw(#"{"v":1,"op":"list","params":{"x":"\"lang\":\"en\""#)) == "JSON 请求格式错误", "字符串里的 lang 不算")
    // doctor: its own params.lang wins over the envelope (an explicit ask); the envelope covers the rest.
    func doctorMessage(_ params: [String: Any], _ lang: String?) throws -> String {
        let checks = try f.result(try rpcLang(f, "doctor", params, lang: lang))["checks"] as? [[String: Any]] ?? []
        return checks.first { $0["id"] as? String == "ssh_session" }?["message"] as? String ?? ""
    }
    try require(try doctorMessage(["lang": "en"], "es") == "This is not an SSH session", "params.lang en 应优先于信封 es")
    try require(try doctorMessage(["lang": "zh-Hans"], "en") == "当前不是 SSH 会话", "params.lang zh-Hans 应优先于信封 en")
    try require(try doctorMessage(["lang": "en"], nil) == "This is not an SSH session", "仅 params.lang en")
    try require(try doctorMessage([:], "en") == "This is not an SSH session" && (try doctorMessage([:], nil)) == "当前不是 SSH 会话", "仅信封 / 都没有")
    let port = try rpcLang(f, "doctor", ["port": 0], lang: "en")
    try require(f.error(port) == "bad_request" && !HostTextProbe.hasCJK(errorMessage(port)), "doctor 端口错误 en：\(errorMessage(port))")
    let hello = try f.result(try rpcLang(f, "hello", lang: "en"))
    try require((hello["features"] as? [String] ?? []).contains("rpc_lang") && hello["helper_version"] as? String == helperVersion, "hello：\(hello["features"] ?? "")")
}

test("0.16.6 锁屏提醒：会话名截断与过滤、提醒种类、同一次等待只提醒一次、令牌与中转地址校验") {
    try require(PushProbe.label("  my-project  ") == "my-project", "去空白")
    try require(PushProbe.label(String(repeating: "长", count: 64))?.unicodeScalars.count == 40, "最多 40 个字符")
    try require(PushProbe.label(String(repeating: "长", count: 64))?.hasSuffix("…") == true, "截断加省略号")
    try require(PushProbe.label("a\u{202E}b\u{2028}c\u{7}") == "abc", "格式与控制字符去掉")
    try require(PushProbe.label(" \u{200B} ") == nil, "空的不发")
    try require(PushProbe.kind(reason: "permission", tool: "Bash") == "approval" && PushProbe.kind(reason: "permission", tool: nil) == "approval", "审批")
    try require(PushProbe.kind(reason: "permission", tool: "ExitPlanMode") == "plan", "计划")
    try require(PushProbe.kind(reason: "question", tool: "ExitPlanMode") == "question", "提问")
    try require(PushProbe.kind(reason: "permission", tool: "AskUserQuestion") == "question", "Claude 的 AskUserQuestion 走权限框")
    try require(PushProbe.isNewEpisode(prior: nil, age: 0) && PushProbe.isNewEpisode(prior: "working", age: 1)
                && PushProbe.isNewEpisode(prior: "done", age: 1), "从非等待进入等待：提醒")
    try require(!PushProbe.isNewEpisode(prior: "waiting", age: 6), "同一个对话框的第二个 hook：不再提醒")
    try require(PushProbe.isNewEpisode(prior: "waiting", age: 120), "很久以前的等待（被拒绝的对话框不触发 hook）：新的一次")
    // Helper 0.16.7: only Claude's Notification repeats a dialog; any other waiting hook opens its own.
    try require(PushProbe.isNewEpisode(prior: "waiting", age: 6, source: "claude:PermissionRequest"), "拒绝后马上又开了一个审批框：新的一次")
    try require(PushProbe.isNewEpisode(prior: "waiting", age: 6, source: "codex:PermissionRequest")
                && PushProbe.isNewEpisode(prior: "waiting", age: 6, source: "codex:PreToolUse:request_user_input"), "Codex 没有重复的 hook")
    try require(PushProbe.isNewEpisode(prior: "waiting", age: 6, ended: true), "发送方已看到对话框不在：下一个 Notification 是新的一次")
    try require(!PushProbe.isNewEpisode(prior: "waiting", age: 6, source: "claude:Notification:elicitation_dialog"), "没结束的等待里的 Notification：同一次")
    try require(PushProbe.validToken(String(repeating: "ab", count: 32)) && !PushProbe.validToken(String(repeating: "AB", count: 32))
                && !PushProbe.validToken(String(repeating: "a", count: 65)) && !PushProbe.validToken("ab"), "令牌")
    try require(["zh-Hans", "es-419", "en", "pt_BR", "zh-Hans-CN", "sr-Latn-RS"].allSatisfy(PushProbe.validLocale), "BCP-47，含数字地区（es-419）")
    try require(!PushProbe.validLocale("zh Hans;") && !PushProbe.validLocale("") && !PushProbe.validLocale("419")
                && !PushProbe.validLocale("es-") && !PushProbe.validLocale(String(repeating: "a", count: 40)), "不像语言标签的")
    try require(PushProbe.defaultRelay.isEmpty && PushProbe.relay(PushProbe.defaultRelay) == nil && PushProbe.relay("https://example.org/push") != nil, "社区版默认不连接中转，支持自行配置 HTTPS")
    try require(PushProbe.relay("http://example.com/x") == nil && PushProbe.relay("http://127.0.0.1:9/x") != nil
                && PushProbe.relay("https://u:p@example.com/") == nil, "只有本机测试中转可以用 http")
}

test("0.13.0 每一条 HostError 文案都有英文与西文（ErrorCatalog 或代码级译文），译文无中文；中文原样") {
    let dir = repoRoot() + "/mac/Sources/VibeHostCore"
    let files = (try FileManager.default.contentsOfDirectory(atPath: dir)).filter { $0.hasSuffix(".swift") }.sorted()
    // `HostError("code", "literal…"`: the literal as it reads at run time, `\(…)` as "X".
    let opener = try NSRegularExpression(pattern: #"HostError\("([a-z_]+)",\s*""#)
    var checked = 0, missing: [String] = []
    for file in files {
        let text = try String(contentsOfFile: dir + "/" + file, encoding: .utf8)
        let ns = text as NSString
        for match in opener.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let code = ns.substring(with: match.range(at: 1))
            var chars = Array(ns.substring(from: match.range.location + match.range.length).unicodeScalars)[...]
            var message = "", closed = false
            while let c = chars.first {
                chars = chars.dropFirst()
                if c == "\"" { closed = true; break }
                guard c == "\\", let next = chars.first else { message.unicodeScalars.append(c); continue }
                chars = chars.dropFirst()
                switch next {
                case "n": message += "\n"
                case "t": message += "\t"
                case "(":
                    var depth = 1, quoted = false
                    while depth > 0, let d = chars.first {
                        chars = chars.dropFirst()
                        if d == "\"" { quoted.toggle() } else if !quoted, d == "(" { depth += 1 } else if !quoted, d == ")" { depth -= 1 }
                    }
                    message += "X"
                default: message.unicodeScalars.append(next)
                }
            }
            guard closed, HostTextProbe.hasCJK(message) else { continue }
            checked += 1
            let zh = HostTextProbe.error(code: code, message: message, language: .zh)
            let en = HostTextProbe.error(code: code, message: message, language: .en)
            let es = HostTextProbe.error(code: code, message: message, language: .es)
            if zh != message || HostTextProbe.hasCJK(en) || HostTextProbe.hasCJK(es) || !HostTextProbe.covered(code: code, message: message) {
                missing.append("\(file) \(code) \(message) → \(en) | \(es)")
            }
        }
    }
    try require(checked > 300, "只找到 \(checked) 条文案")
    try require(missing.isEmpty, "缺译文或仍有中文（\(missing.count)）：\n" + missing.prefix(40).joined(separator: "\n"))
    // Details are kept; an unknown code says its code, never the Chinese text.
    try require(HostTextProbe.error(code: "install_failed", message: "无法写入 /x", detail: "/x", language: .en) == "The helper could not be installed: /x", "detail")
    try require(HostTextProbe.error(code: "internal", message: "无法打开授权文件锁", language: .en) == "Couldn’t open the authorization file lock.", "internal en")
    try require(HostTextProbe.error(code: "internal", message: "无法打开授权文件锁", language: .es) == "No se pudo abrir el bloqueo del archivo de autorización.", "internal es")
    let unknown = HostTextProbe.error(code: "brand_new", message: "全新的错误", language: .en)
    try require(unknown.contains("brand_new") && !HostTextProbe.hasCJK(unknown), "未知错误码：\(unknown)")
    try require(HostTextProbe.error(code: "model_rejected", message: "Unknown model: zzz", language: .es).contains("Unknown model: zzz"), "Claude 的原话保留")
    try require(HostTextProbe.error(code: "uninstall_failed", message: "x", detail: "launch_agent", language: .es).contains("no se pudo detener el LaunchAgent anterior"), "launch_agent 西文")
}

test("0.13.0 transcript 的助手自述（压缩提示、行范围、读写摘要、图片、中断、截断、省略步数）按 lang；工具名与内容不译；缺省中文不变") {
    let jsonl = [
        #"{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"summary"}}"#,
        #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/tmp/a.txt","offset":3,"limit":5}},{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"/tmp/b.txt","limit":1}},{"type":"tool_use","id":"t3","name":"AskUserQuestion","input":{}},{"type":"tool_use","id":"t4","name":"ExitPlanMode","input":{}},{"type":"tool_use","id":"t5","name":"Task","input":{"subagent_type":"general","prompt":"看看"}}]}}"#,
        #"{"type":"user","toolUseResult":{"file":{"numLines":5,"totalLines":40}},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"x"}]}}"#,
        #"{"type":"user","toolUseResult":{"type":"create","filePath":"/tmp/dir/new.txt","content":"a\nb"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"x"}]}}"#,
        #"{"type":"user","toolUseResult":{"stdout":"out","stderr":"","interrupted":true},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t3","content":"x"}]}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t4","content":[{"type":"text","text":"看图"},{"type":"image"}]}]}}"#,
        #"{"type":"user","message":{"role":"user","content":"<task-notification><x/></task-notification>"}}"#,
    ].joined(separator: "\n")
    func texts(_ language: HostLanguage) -> [String] {
        TranscriptProbe.parse(agent: "claude", jsonl: jsonl, detail: true, language: language).map { "\($0["role"] ?? "")|\($0["text"] ?? "")|\($0["detail"] ?? "")" }
    }
    let zh = texts(.zh), en = texts(.en), es = texts(.es)
    try require(zh == TranscriptProbe.parse(agent: "claude", jsonl: jsonl, detail: true).map { "\($0["role"] ?? "")|\($0["text"] ?? "")|\($0["detail"] ?? "")" }, "缺省即中文")
    try require(zh.contains("note|对话已压缩（上文仍可查看）|") && zh.contains("tool|Read：/tmp/a.txt|第 3–7 行") && zh.contains("tool|Read：/tmp/b.txt|前 1 行")
                && zh.contains("result|读取了 5 行 / 共 40 行|") && zh.contains("result|已写入 new.txt（2 行）|") && zh.contains("result|out\n（已中断）|")
                && zh.contains("result|看图\n[图片]|") && zh.contains("question|Claude 提出了问题|") && zh.contains("plan|（计划内容在终端里）|")
                && zh.contains("tool|Task：看看|类型：general\n看看") && zh.contains("note|后台任务有更新|"), "中文：\(zh)")
    try require(en.contains("note|Conversation compacted (earlier messages are still above)|") && en.contains("tool|Read：/tmp/a.txt|Lines 3–7")
                && en.contains("tool|Read：/tmp/b.txt|First line") && en.contains("result|Read 5 lines of 40|") && en.contains("result|Wrote new.txt (2 lines)|")
                && en.contains("result|out\n(Interrupted)|") && en.contains("result|看图\n[Image]|") && en.contains("question|Claude asked a question|")
                && en.contains("plan|(The plan is in the terminal.)|") && en.contains("tool|Task：看看|Type: general\n看看"), "英文：\(en)")
    try require(es.contains("note|Conversación compactada (los mensajes anteriores siguen arriba)|") && es.contains("tool|Read：/tmp/a.txt|Líneas 3–7")
                && es.contains("result|Se leyeron 5 líneas de 40|") && es.contains("result|Se escribió new.txt (2 líneas)|") && es.contains("result|out\n(Interrumpido)|")
                && es.contains("result|看图\n[Imagen]|") && es.contains("question|Claude hizo una pregunta|"), "西文：\(es)")
    // The run of tool calls: "steps not shown" in the request's language.
    let calls = (0..<305).map { #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":"echo \#($0)"}}]}}"# }.joined(separator: "\n")
    let mergedZh = TranscriptProbe.merged(agent: "claude", jsonl: calls).first?["text"] as? String ?? ""
    let mergedEn = TranscriptProbe.merged(agent: "claude", jsonl: calls, language: .en).first?["text"] as? String ?? ""
    let mergedEs = TranscriptProbe.merged(agent: "claude", jsonl: calls, language: .es).first?["text"] as? String ?? ""
    try require(mergedZh.hasPrefix("…（省略 5 步）\nBash：echo 5") && mergedEn.hasPrefix("…(5 earlier steps not shown)\nBash：echo 5")
                && mergedEs.hasPrefix("…(5 pasos anteriores omitidos)\nBash：echo 5"), "省略步数：\(mergedZh.prefix(40)) / \(mergedEn.prefix(40)) / \(mergedEs.prefix(40))")
    // Truncation marks: a reply text over the 40k-character cap.
    let long = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":""# + String(repeating: "a", count: 40_010) + #""}]}}"#
    try require((TranscriptProbe.parse(agent: "claude", jsonl: long, language: .en).first?["text"] as? String ?? "").hasSuffix("\n…(truncated)")
                && (TranscriptProbe.parse(agent: "claude", jsonl: long).first?["text"] as? String ?? "").hasSuffix("\n…（已截断）"), "截断标记")
    // Codex's compaction note.
    let codex = #"{"type":"compacted","timestamp":"2026-10-30T00:00:00Z","payload":{}}"#
    try require(TranscriptProbe.parse(agent: "codex", jsonl: codex, language: .es).first?["text"] as? String == "Conversación compactada (los mensajes anteriores siguen arriba)", "Codex 压缩 es")
}

test("0.13.0 RPC lang：transcript 的 etag 与游标按语言区分（切换语言不会拿到另一种语言的缓存）；models、内置命令与 history 说明按 lang；自定义技能不译", requiresTmux: true) {
    let f = try Fixture()
    let project = f.home + "/proj"
    try FileManager.default.createDirectory(atPath: project + "/.claude/skills/reply", withIntermediateDirectories: true)
    try "---\nname: reply\ndescription: 回邮件\n---\n".write(toFile: project + "/.claude/skills/reply/SKILL.md", atomically: true, encoding: .utf8)
    let made = try f.create(cwd: project)
    let id = made["id"] as! String
    guard let pid = made["pane_pid"] as? Int else { throw Failure("缺少 pane_pid") }
    let sid = "11111111-2222-4333-8444-5555555555aa"
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/sessions", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: f.home + "/.claude/projects/-tmp-l", withIntermediateDirectories: true)
    try "{\"pid\":\(pid),\"sessionId\":\"\(sid)\"}".write(toFile: f.home + "/.claude/sessions/\(pid).json", atomically: true, encoding: .utf8)
    let file = f.home + "/.claude/projects/-tmp-l/\(sid).jsonl"
    try (#"{"type":"user","message":{"role":"user","content":"你好"}}"# + "\n" + #"{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"s"}}"# + "\n")
        .write(toFile: file, atomically: true, encoding: .utf8)
    let zh = try f.result(try rpcLang(f, "transcript", ["id": id], lang: nil))
    let zhAgain = try f.result(try rpcLang(f, "transcript", ["id": id], lang: "zh-Hans"))
    let en = try f.result(try rpcLang(f, "transcript", ["id": id], lang: "en"))
    let es = try f.result(try rpcLang(f, "transcript", ["id": id], lang: "es"))
    func notes(_ r: [String: Any]) -> [String] { (r["messages"] as? [[String: Any]] ?? []).filter { $0["role"] as? String == "note" }.compactMap { $0["text"] as? String } }
    try require(notes(zh) == ["对话已压缩（上文仍可查看）"] && notes(en) == ["Conversation compacted (earlier messages are still above)"]
                && notes(es) == ["Conversación compactada (los mensajes anteriores siguen arriba)"], "提示语言：\(notes(zh)) \(notes(en)) \(notes(es))")
    try require((en["messages"] as? [[String: Any]])?.first?["text"] as? String == "你好", "用户原文不译")
    let zhTag = zh["etag"] as? String ?? "", enTag = en["etag"] as? String ?? "", esTag = es["etag"] as? String ?? ""
    try require(zhTag == zhAgain["etag"] as? String && !zhTag.hasSuffix("-en") && Set([zhTag, enTag, esTag]).count == 3, "etag 应按语言区分：\(zhTag) \(enTag) \(esTag)")
    try require(zh["cursor"] as? String == zhAgain["cursor"] as? String, "缺省与 zh-Hans 的游标相同")
    // The App tells a detail cache by the etag's `-d` suffix, in every language.
    for lang in [nil, "en", "es"] as [String?] {
        let tag = try f.result(try rpcLang(f, "transcript", ["id": id, "detail": true], lang: lang))["etag"] as? String ?? ""
        try require(tag.hasSuffix("-d"), "detail etag 应以 -d 结尾（\(lang ?? "zh")）：\(tag)")
    }
    // The other language's etag is never "unchanged"; the same language's is.
    try require(try f.result(try rpcLang(f, "transcript", ["id": id, "etag": zhTag], lang: "en"))["unchanged"] == nil, "中文 etag 不能让英文请求得到 unchanged")
    try require(try f.result(try rpcLang(f, "transcript", ["id": id, "etag": enTag], lang: "en"))["unchanged"] as? Bool == true, "同语言 etag 仍为 unchanged")
    try require(try f.result(try rpcLang(f, "transcript", ["id": id, "etag": enTag], lang: nil))["unchanged"] == nil, "英文 etag 不能让中文请求得到 unchanged")
    // A cursor from another language gets a whole window (reset), never a delta.
    let switched = try f.result(try rpcLang(f, "transcript", ["id": id, "since": zh["cursor"] as? String ?? ""], lang: "es"))
    try require(switched["reset"] as? Bool == true && switched["delta"] == nil && notes(switched) == notes(es), "换语言的游标应整窗重发：\(switched)")
    let same = try f.result(try rpcLang(f, "transcript", ["id": id, "since": es["cursor"] as? String ?? ""], lang: "es"))
    try require(same["delta"] as? Bool == true, "同语言游标仍是增量")
    // models: Kitestring's labels and descriptions; ids and the agent's own names stay.
    func models(_ lang: String?) throws -> [String: Any] { try f.result(try rpcLang(f, "models", ["id": id], lang: lang)) }
    let mZh = try models(nil), mEn = try models("en"), mEs = try models("es")
    func first(_ r: [String: Any], _ key: String) -> [String: Any] { (r[key] as? [[String: Any]])?.first ?? [:] }
    try require(first(mZh, "models")["name"] as? String == "默认（推荐）" && first(mZh, "efforts")["description"] as? String == "快而直接，开销最小", "models 中文：\(first(mZh, "models"))")
    try require(first(mEn, "models")["name"] as? String == "Default (recommended)" && first(mEs, "models")["name"] as? String == "Predeterminado (recomendado)", "models 名称")
    for r in [mEn, mEs] {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: r), as: UTF8.self)
        try require(!HostTextProbe.hasCJK(text), "models 仍有中文：\(text.prefix(300))")
        try require((r["models"] as? [[String: Any]])?.map { $0["id"] as? String ?? "" } == (mZh["models"] as? [[String: Any]])?.map { $0["id"] as? String ?? "" }, "models id 不变")
    }
    // commands: built-ins worded, the user's skill as written.
    func commands(_ lang: String?) throws -> [[String: Any]] { try f.result(try rpcLang(f, "commands", ["id": id], lang: lang))["commands"] as? [[String: Any]] ?? [] }
    let cZh = try commands(nil), cEn = try commands("en"), cEs = try commands("es")
    func describe(_ list: [[String: Any]], _ name: String) -> String { list.first { $0["name"] as? String == name }?["description"] as? String ?? "" }
    try require(describe(cZh, "compact") == "压缩对话，腾出上下文" && describe(cEn, "compact") == "Compact the conversation to free up context"
                && describe(cEs, "compact") == "Compacta la conversación para liberar contexto", "内置命令：\(describe(cEn, "compact"))")
    try require(describe(cEn, "reply") == "回邮件" && describe(cEs, "reply") == "回邮件", "自定义技能不译")
    try require(cEn.filter { $0["source"] as? String == "builtin" }.allSatisfy { !HostTextProbe.hasCJK($0["description"] as? String ?? "") }, "英文内置命令仍有中文")
    try require(cEs.filter { $0["source"] as? String == "builtin" }.allSatisfy { !HostTextProbe.hasCJK($0["description"] as? String ?? "") }, "西文内置命令仍有中文")
    try require(cEn.map { $0["name"] as? String ?? "" } == cZh.map { $0["name"] as? String ?? "" }, "命令列表与顺序不随语言变化")
    // history note.
    try require(try f.result(try rpcLang(f, "history", ["id": id, "lines": 10], lang: nil))["note"] as? String == "历史快照，不是实时终端流", "history 中文")
    try require(try f.result(try rpcLang(f, "history", ["id": id, "lines": 10], lang: "en"))["note"] as? String == "History snapshot, not the live terminal", "history 英文")
    try require(try f.result(try rpcLang(f, "history", ["id": id, "lines": 10], lang: "es"))["note"] as? String == "Instantánea del historial, no el terminal en directo", "history 西文")
    // set_model on a shell session: refused in the request's language.
    let shell = try f.create("shell")
    let refused = try rpcLang(f, "set_model", ["id": shell["id"] as! String, "model": "opus"], lang: "en")
    try require(f.error(refused) == "bad_request" && !HostTextProbe.hasCJK(errorMessage(refused)), "set_model en：\(errorMessage(refused))")
}

test("0.13.0 size-sync 提示在安装器里是通知码（App 用自己的目录措辞），命令行按语言措辞") {
    try require(InstallNoticeProbe.fromLine("notice:size_clients_unregistered") == .sizeClientsUnregistered && InstallNoticeProbe.fromLine("other") == .output("other"), "通知码识别")
    try require(InstallNoticeProbe.text(.sizeClientsUnregistered, .zh) == "提示：部分现有客户端没有手机尺寸登记，无法识别是否为旧版手机连接；如果有旧版助手接入后一直未断开的手机，请让手机重新进入会话。已登记的手机与 Mac 窗口无需重连。", "中文原样")
    for language in [HostLanguage.en, .es] {
        try require(!HostTextProbe.hasCJK(InstallNoticeProbe.text(.sizeClientsUnregistered, language)) && !HostTextProbe.hasCJK(InstallNoticeProbe.text(.sizeSyncFailed, language)), "\(language) 尺寸提示仍有中文")
    }
}

// 0.12.x: the command line's own wording (help, list, close, devices, pairing, install scripts) in
// Chinese, English or Spanish by VIBETERM_LANG / LC_ALL / LC_MESSAGES / LANG; Chinese byte for byte as before.
func cliEnv(_ f: Fixture, _ lang: String?) -> [String: String] {
    var env = f.env
    for key in ["VIBETERM_LANG", "LC_ALL", "LC_MESSAGES", "LANG"] { env.removeValue(forKey: key) }
    if let lang { env["VIBETERM_LANG"] = lang }
    return env
}
func cliHasCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
}
let cliUsageZH = """
用法：vibeterm <命令>
  pair [--copy]                配对 iPhone（显示二维码；--copy 同时复制配对链接，配对结束后清除）
  start | stop-server          启动 / 停止会话服务（请在 Mac 本机终端运行 start）
  claude | codex | shell [--cwd 目录] [--title 标题] [--detach] [-- 传给工具的参数]
                               新建会话并连接（--detach 只创建；shell 是普通登录 shell）
  login claude | codex          在受管会话里运行该工具的登录命令（手机上也能完成）
  list                         列出会话
  attach <编号>                连接会话      show [编号]  在新终端窗口打开会话
  rename <编号> <标题>         重命名        close <编号>  结束会话
  doctor                       环境诊断      fingerprint   显示本机 SSH 指纹
  inbox                        在访达中打开手机发来的文件
  files [allow|revoke 目录]     手机可浏览的额外目录（默认只有各会话自己的工作目录）
  dictation [show|use 网址|local [端口]|off]  手机语音输入由哪台 Mac 识别（默认关闭，手机自己识别；local 用本机听写服务，use 用另一台的 Tailscale 入口）
  feedback [list|show 编号|path]  手机发到这台 Mac 的反馈（含所附诊断记录）
  push [status|test|off]       锁屏提醒：哪些手机登记了、发一条测试提醒、全部关闭
  brief [status|on|off]        会话摘要：AI 摘要是否开启、今天用了几次；开 / 关
  usage [status|on|off|refresh|history]  额度监控：状态、开 / 关、立即读取、历史（自动重置在手机上打开）
  authorize '<公钥>' [--label L] | deauthorize --label L|--all|--key SHA256:…
  machines                     各台 Mac 的标签，标出这一台；--json 给脚本用
  devices                      已配对的设备（名称、配对时间、指纹）；deauthorize --key 撤销其中一台
  status                       安装状态（JSON）；install / uninstall 见 scripts/install.sh、Kitestring for Mac
  repair | version | help

"""

test("0.12.x 命令行文字按 VIBETERM_LANG 选中英西：help、未知命令、空列表、devices、files、feedback、dictation；中文与原文逐字相同") {
    let f = try Fixture()
    let zh = try run(f.host, ["help"], env: cliEnv(f, "zh-Hans")), en = try run(f.host, ["help"], env: cliEnv(f, "en"))
    let es = try run(f.host, ["help"], env: cliEnv(f, "es")), none = try run(f.host, ["help"], env: cliEnv(f, nil))
    try require(zh.code == 0 && zh.out == cliUsageZH, "中文 help 与原文不同：\(zh.out)")
    try require(en.code == 0 && en.out.hasPrefix("Usage: vibeterm <command>\n") && !cliHasCJK(en.out), "英文 help：\(en.out)")
    try require(es.code == 0 && es.out.hasPrefix("Uso: vibeterm <comando>\n") && !cliHasCJK(es.out), "西文 help：\(es.out)")
    try require(none.out == en.out, "未设置语言时 help 应为英文")
    var lc = cliEnv(f, nil); lc["LANG"] = "en_US.UTF-8"; lc["LC_ALL"] = "es_ES.UTF-8"
    try require(try run(f.host, ["help"], env: lc).out == es.out, "LC_ALL 优先于 LANG")
    // The same commands on the same lines in every language: only the words change.
    func commands(_ text: String) -> [String] {
        text.split(separator: "\n").filter { $0.hasPrefix("  ") && !$0.hasPrefix("   ") }.map { String($0.dropFirst(2).prefix { $0 != " " }) }
    }
    try require(commands(en.out) == commands(zh.out) && commands(es.out) == commands(zh.out), "三语 help 的命令行不一致：\(commands(en.out))")
    for name in ["pair", "start", "claude", "login", "list", "attach", "show", "rename", "close", "doctor", "fingerprint", "inbox", "files", "dictation", "feedback", "authorize", "deauthorize", "devices", "status", "repair", "version", "help"] {
        try require(en.out.contains(name) && es.out.contains(name), "help 缺少命令 \(name)")
    }
    // No command: the help on stderr, exit 2.
    let bare = try run(f.host, [], env: cliEnv(f, "es"))
    try require(bare.code == 2 && bare.err == es.out, "无命令时应在 stderr 打出 help")
    // Unknown command: the error line, a blank line, the help; Chinese exactly as when it was one message.
    let unknownZH = try run(f.host, ["bogus"], env: cliEnv(f, "zh-Hans"))
    try require(unknownZH.code == 2 && unknownZH.err == "未知命令：bogus\n\n" + cliUsageZH, "中文未知命令：\(unknownZH.err)")
    for (lang, help) in [("en", en.out), ("es", es.out)] {
        let r = try run(f.host, ["bogus"], env: cliEnv(f, lang))
        let lines = r.err.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        try require(r.code == 2 && lines.count == 2 && lines[0].contains("bogus") && String(lines[1]) == "\n" + help, "\(lang) 未知命令：\(r.err)")
    }
    // Empty lists and settings, server not running.
    func out(_ args: [String], _ lang: String) throws -> String { try run(f.host, args, env: cliEnv(f, lang)).out }
    try require(try out(["list"], "zh-Hans") == "（没有受管会话；会话服务未运行，请先运行 vibeterm start）\n", "中文空列表")
    try require(try out(["list"], "en") == "(No managed sessions; the session service is not running. Run vibeterm start first)\n", "英文空列表")
    try require(try out(["list"], "es") == "(No hay sesiones gestionadas; el servicio de sesiones no está en marcha. Ejecuta primero vibeterm start)\n", "西文空列表")
    try require(try out(["devices"], "zh-Hans") == "（没有已配对的设备。用 vibeterm pair 配对 iPhone）\n", "中文 devices")
    try require(try out(["devices"], "en") == "(No paired devices. Pair an iPhone with vibeterm pair)\n", "英文 devices")
    try require(try out(["devices"], "es") == "(No hay dispositivos vinculados. Vincula un iPhone con vibeterm pair)\n", "西文 devices")
    try require(try out(["files"], "zh-Hans") == "手机只能访问各会话自己的工作目录；没有额外授权的目录。\n", "中文 files")
    try require(try out(["feedback"], "zh-Hans") == "还没有反馈（手机：设置 › 反馈与诊断 › 反馈问题或建议）\n", "中文 feedback")
    try require(try out(["dictation"], "zh-Hans") == "听写服务：未开启（手机用自己的语音识别）；本机有听写服务时运行 vibeterm dictation local\n", "中文 dictation")
    for lang in ["en", "es"] {
        for args in [["files"], ["feedback"], ["dictation"], ["dictation", "off"], ["repair"]] {
            let text = try out(args, lang)
            try require(!text.isEmpty && !cliHasCJK(text), "\(lang) \(args.joined(separator: " "))：\(text)")
        }
    }
    try require(try out(["feedback"], "en").contains("Settings › Feedback & diagnostics › Report a Problem or Suggest"), "英文 feedback 指引")
    try require(try out(["feedback"], "es").contains("Ajustes › Comentarios y diagnóstico › Informar de un problema o sugerir"), "西文 feedback 指引")
    // A paired device, then the phone keys removed; the device row keeps its layout.
    try require(try run(f.host, ["authorize", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz", "--label", "phone"], env: cliEnv(f, "en")).out == "Public key authorized\n", "英文 authorize")
    let row = { (lang: String) throws -> String in try out(["devices"], lang) }
    try require(try row("zh-Hans").hasPrefix("phone  配对时间未知  不限来源  SHA256:"), "中文设备行：\(try row("zh-Hans"))")
    try require(try row("en").hasPrefix("phone  pairing time unknown  any source  SHA256:"), "英文设备行：\(try row("en"))")
    try require(try row("es").hasPrefix("phone  fecha de vinculación desconocida  cualquier origen  SHA256:"), "西文设备行：\(try row("es"))")
    try require(try out(["deauthorize", "--all"], "es") == "Se eliminaron las claves de los teléfonos\n", "西文 deauthorize")
    // Usage errors outside HostError: the installer's own lines.
    let installUsage = try run(f.host, ["install"], env: cliEnv(f, "en"))
    try require(installUsage.code == 2 && installUsage.err == "Usage: vibe-host install --from-bundle <App.app> | --from-dir <DIR> [--prefix-home DIR]\n", "英文 install 用法：\(installUsage.err)")
    try require(try run(f.host, ["install"], env: cliEnv(f, "zh-Hans")).err == "用法：vibe-host install --from-bundle <App.app> | --from-dir <目录> [--prefix-home 目录]\n", "中文 install 用法")
    try require(try run(f.host, ["server-start", "x"], env: cliEnv(f, "es")).err == "server-start no admite argumentos\n", "西文 server-start")
    // Machine-readable output does not change with the language.
    try require(try out(["version"], "es") == helperVersion + "\n", "version")
    try require(try out(["devices", "--json"], "es") == (try out(["devices", "--json"], "zh-Hans")), "devices --json 不随语言变")
}

test("0.12.x 命令行 close 确认、取消与结束，新建会话的提示按语言；手机端（attach-id）不带语言时消失提示保持中文，带 lang 时按它（0.14.0）", requiresTmux: true) {
    let f = try Fixture()
    for (lang, prompt, canceled, ended) in [("zh-Hans", "？输入编号确认:", "已取消\n", "已结束 "), ("en", "? Type its number to confirm:", "Canceled\n", "Session "),
                                             ("es", "? Escribe su número para confirmar:", "Cancelado\n", "Sesión ")] {
        let made = try run(f.host, ["shell", "--detach", "--cwd", f.home, "--title", "t-" + lang], env: cliEnv(f, lang))
        try require(made.code == 0, "\(lang) 新建：\(made.err)")
        let sessions = try f.result(f.rpc("list"))["sessions"] as? [[String: Any]] ?? []
        let record = sessions.first { $0["title"] as? String == "t-" + lang } ?? [:]
        let n = "\(record["display_number"] ?? "?")", number = "\(record["number"] ?? "?")"
        if lang == "zh-Hans" {
            try require(made.out.hasPrefix("已创建 \(n) shell（未连接）：手机 VibeTerm 列表里可见；本地连接用 vibeterm attach \(n)"), "中文新建：\(made.out)")
        } else {
            try require(!cliHasCJK(made.out) && made.out.contains("vibeterm attach \(n)"), "\(lang) 新建：\(made.out)")
        }
        let no = try run(f.host, ["close", n], env: cliEnv(f, lang), input: "nope\n")
        try require(no.code == 2 && no.out.contains(prompt) && no.err == canceled, "\(lang) 取消：\(no.out) / \(no.err)")
        if lang == "zh-Hans" { try require(no.out.hasPrefix("结束 \(n) shell · t-zh-Hans？输入编号确认:"), "中文确认提示：\(no.out)") }
        if lang == "es" { try require(no.out.hasPrefix("¿Terminar \(n) shell · t-es?"), "西文确认提示：\(no.out)") }
        let yes = try run(f.host, ["close", n], env: cliEnv(f, lang), input: number + "\n")
        try require(yes.code == 0 && yes.out.split(separator: "\n").last.map(String.init)?.hasPrefix(ended) == true, "\(lang) 结束：\(yes.out)")
    }
    // A session that has gone: the Mac's attach words it in the terminal's language, the phone's stays Chinese.
    let made = try f.create("shell")
    let id = made["id"] as? String ?? "", n = "\(made["display_number"] ?? "?")"
    _ = try f.tm(["kill-session", "-t", "=vt-" + id.lowercased().replacingOccurrences(of: "-", with: "")])
    let phone = try run(f.host, ["attach-id", id], env: cliEnv(f, "en"))
    try require(phone.code == 3 && phone.err == "会话 \(n) 已消失，不能连接\n", "手机端 attach-id 应保持中文：\(phone.code) \(phone.err)")
    // 0.14.0 (attach_lang): the phone's language after the id, through the SSH gate as the phone sends it.
    func phoneAttach(_ command: String) throws -> Result {
        var env = cliEnv(f, "zh-Hans"); env["SSH_ORIGINAL_COMMAND"] = ".local/share/vibeterm/bin/vibe-host " + command
        return try run(f.host, ["ssh-gate"], env: env)
    }
    let phoneEN = try phoneAttach("attach-id \(id) en"), phoneES = try phoneAttach("attach-id \(id) es"), phoneZH = try phoneAttach("attach-id \(id) zh-Hans")
    try require(phoneEN.code == 3 && phoneEN.err == "Session \(n) has ended; it can’t be attached\n", "手机 en：\(phoneEN.code) \(phoneEN.err)")
    try require(phoneES.code == 3 && phoneES.err == "La sesión \(n) ha terminado; no se puede conectar\n", "手机 es：\(phoneES.err)")
    try require(phoneZH.code == 3 && phoneZH.err == "会话 \(n) 已消失，不能连接\n", "手机 zh-Hans：\(phoneZH.err)")
    try require(try phoneAttach("attach-id \(id)").err == "会话 \(n) 已消失，不能连接\n", "经 gate 不带语言仍是中文")
    let unknown = "11111111-2222-4333-8444-555555555555"
    let missingEN = try phoneAttach("attach-id \(unknown) en"), missingZH = try phoneAttach("attach-id \(unknown)")
    try require(missingEN.code == 4 && missingEN.err == "No such session.\n", "不存在的会话 en：\(missingEN.code) \(missingEN.err)")
    try require(missingZH.code == 4 && missingZH.err == "会话不存在或编号无效\n", "不存在的会话缺省中文：\(missingZH.err)")
    try require(try run(f.host, ["attach-id", id, "es"], env: cliEnv(f, "en")).err == "La sesión \(n) ha terminado; no se puede conectar\n", "attach-id <id> es")
    for bad in ["attach-id \(id) fr", "attach-id \(id) EN", "attach-id \(id) en-US", "attach-id \(id) zh", "attach-id \(id) en ", "attach-id \(id)  en",
                "attach-id \(id) en es", "attach-id \(id) en;id"] {
        let r = try phoneAttach(bad)
        try require(r.code == 126 && r.err == "SSH 命令不被允许\n", "gate 应拒绝「\(bad)」：\(r.code) \(r.err)")
    }
    try require(try run(f.host, ["attach-id", id, "fr"], env: cliEnv(f, "en")).code == 2, "attach-id 未知语言应拒绝")
    let features = try f.result(try f.rpc("hello"))["features"] as? [String] ?? []
    try require(features.contains("attach_lang"), "hello.features 应含 attach_lang：\(features)")
    let mac = try run(f.host, ["attach", id], env: cliEnv(f, "en"))
    try require(mac.code == 3 && mac.err == "Session \(n) has ended; it can’t be attached\n", "Mac 端 attach 英文：\(mac.code) \(mac.err)")
    let macES = try run(f.host, ["attach", id], env: cliEnv(f, "es"))
    try require(macES.code == 3 && macES.err == "La sesión \(n) ha terminado; no se puede conectar\n", "Mac 端 attach 西文：\(macES.err)")
    try require(try run(f.host, ["attach", id], env: cliEnv(f, "zh-Hans")).err == "会话 \(n) 已消失，不能连接\n", "Mac 端 attach 中文")
    _ = try f.tm(["kill-server"])
}

test("0.12.x vibeterm pair 的说明、二维码说明、成功与取消按 VIBETERM_LANG 选中英西；中文逐字不变", requiresTmux: true) {
    let f = try Fixture()
    let hk = f.root + "/hostkey.pub"
    try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy\n".write(toFile: hk, atomically: true, encoding: .utf8)
    let fakeBin = f.root + "/fake-bin"
    try FileManager.default.createDirectory(atPath: fakeBin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: fakeBin + "/tailscale", withDestinationPath: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path)
    let phone = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm-iphone"
    // One `vibeterm pair` until the phone redeems it (or Ctrl-C): its stdout and stderr, and the exit code.
    func pairing(_ lang: String, cancel: Bool = false) throws -> (out: String, err: String, code: Int32) {
        var env = cliEnv(f, lang)
        env["VIBETERM_PAIR_IP"] = "100.64.0.5"; env["VIBETERM_PAIR_SKIP_SSH_CHECK"] = "1"; env["VIBETERM_PAIR_HOSTKEY"] = hk
        env["VIBETERM_PAIR_NO_PREVIEW"] = "1"
        let outFile = f.root + "/pair-\(lang).out", errFile = f.root + "/pair-\(lang).err"
        FileManager.default.createFile(atPath: outFile, contents: nil); FileManager.default.createFile(atPath: errFile, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: f.host); p.arguments = ["pair"]; p.environment = env
        p.standardOutput = FileHandle(forWritingAtPath: outFile); p.standardError = FileHandle(forWritingAtPath: errFile)
        try p.run()
        // Waiting once the last line is out (the signal handlers come right after it).
        for _ in 0..<200 where !((try? String(contentsOfFile: outFile, encoding: .utf8)) ?? "").contains("Ctrl-C") { usleep(50_000) }
        usleep(300_000)
        if cancel { kill(p.processIdentifier, SIGINT) } else {
            var redeem = f.env
            redeem["SSH_CONNECTION"] = "100.64.0.7 50000 100.64.0.1 22"
            redeem["PATH"] = fakeBin + ":/usr/bin:/bin"
            let r = try run(f.host, ["pair-redeem"], env: redeem, input: phone + "\n")
            try require(r.code == 0, "redeem：\(r.out)")
        }
        p.waitUntilExit()
        return ((try? String(contentsOfFile: outFile, encoding: .utf8)) ?? "", (try? String(contentsOfFile: errFile, encoding: .utf8)) ?? "", p.terminationStatus)
    }
    // The QR code itself is the same in every language: drop its lines (they start with an escape).
    func words(_ text: String) -> [String] { text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.hasPrefix("\u{1b}[") } }
    let zh = try pairing("zh-Hans")
    try require(zh.code == 0 && words(zh.out) == ["VibeTerm 配对：检查 Mac 环境…", "  ✓ Tailscale：100.64.0.5", "  ✓ 远程登录（SSH）已开启", "  ✓ 会话服务运行中", "",
        "已在“预览”里打开大号二维码；下面是同一个码：", "", "用 iPhone 相机或 VibeTerm 的“扫码配对”扫描上面的二维码（10 分钟内有效，只能用一次）。",
        "也可以运行 vibeterm pair --copy，把配对链接复制到剪贴板，在手机上粘贴。等待手机…（Ctrl-C 取消）",
        "✅ 配对成功：Test iPhone。回到手机即可使用；以后换手机或重装 App 时再运行一次 vibeterm pair。", ""], "中文配对输出：\(words(zh.out))")
    let en = try pairing("en")
    try require(en.code == 0 && words(en.out) == ["Pairing an iPhone: checking this Mac…", "  ✓ Tailscale: 100.64.0.5", "  ✓ Remote Login (SSH) is on", "  ✓ The session service is running", "",
        "A large QR code is open in Preview; here is the same code:", "", "Scan the code above with the iPhone Camera or with Scan to Pair in the app (valid for 10 minutes, single use).",
        "You can also run vibeterm pair --copy to copy the pairing link to the clipboard and paste it on the phone. Waiting for the phone… (Ctrl-C to cancel)",
        "✅ Paired: Test iPhone. Go back to the phone to use it; run vibeterm pair again when you switch phones or reinstall the app.", ""], "英文配对输出：\(words(en.out))")
    let es = try pairing("es")
    try require(es.code == 0 && !cliHasCJK(es.out) && es.out.hasPrefix("Vinculación de un iPhone: comprobando este Mac…\n")
        && es.out.contains("Escanea el código de arriba") && es.out.contains("✅ Vinculado: Test iPhone. Vuelve al teléfono"), "西文配对输出：\(words(es.out))")
    try require(es.out.contains("\u{1b}[30;47m"), "西文输出缺少二维码")
    let canceledZH = try pairing("zh-Hans", cancel: true), canceledES = try pairing("es", cancel: true), canceledEN = try pairing("en", cancel: true)
    try require(canceledZH.code == 128 + SIGINT && canceledZH.err == "\n已取消，配对码已作废。\n", "中文取消：\(canceledZH.err)")
    try require(canceledEN.code == 128 + SIGINT && canceledEN.err == "\nCanceled; the pairing code no longer works.\n", "英文取消：\(canceledEN.err)")
    try require(canceledES.code == 128 + SIGINT && canceledES.err == "\nCancelado; el código de vinculación ya no sirve.\n", "西文取消：\(canceledES.err)")
    try require(!FileManager.default.fileExists(atPath: f.root + "/state/pairing.json"), "取消后配对状态应已作废")
    _ = try f.tm(["kill-server"])
}

test("0.12.x scripts/install.sh 与 uninstall.sh 的说明按 VIBETERM_LANG / LANG 选中英西；中文不变", requiresTmux: true) {
    let f = try Fixture()
    let install = repoRoot() + "/scripts/install.sh", uninstall = repoRoot() + "/scripts/uninstall.sh"
    func script(_ path: String, _ args: [String], _ lang: [String: String]) throws -> Result {
        var env = cliEnv(f, nil)
        for (k, v) in lang { env[k] = v }
        return try run("/bin/sh", [path] + args, env: env)
    }
    let zh = try script(install, ["--prefix-home", f.home, "--no-login-item"], ["VIBETERM_LANG": "zh-Hans"])
    try require(zh.code == 0 && zh.out.contains("已跳过登录项设置（--no-login-item）；已有登录项保留。登录 Mac 后可在本机终端运行 vibeterm start。\n")
        && zh.out.contains("下一步：运行 "), "中文安装说明：\(zh.out)\(zh.err)")
    let en = try script(install, ["--prefix-home", f.home, "--no-login-item"], ["LANG": "en_US.UTF-8"])
    try require(en.code == 0 && en.out.contains("Skipped the login item (--no-login-item); an existing login item is kept.")
        && en.out.contains("Next: run ") && (en.out.contains("Updated: ") || en.out.contains("Installed: ")), "英文安装说明：\(en.out)\(en.err)")
    let es = try script(install, ["--prefix-home", f.home], ["LANG": "en_US.UTF-8", "VIBETERM_LANG": "es"])
    try require(es.code == 0 && es.out.contains("Instalación de prueba: se omite el ítem de inicio.") && es.out.contains("Siguiente paso: ejecuta ")
        && (es.out.contains("Actualizado: ") || es.out.contains("Instalado: ")), "西文安装说明：\(es.out)\(es.err)")
    // The swift build's own output aside, the script's lines carry no Chinese in English or Spanish.
    for r in [en, es] {
        let mine = (r.out + r.err).split(separator: "\n").filter { !$0.hasPrefix("[") && !$0.hasPrefix("Building") && !$0.hasPrefix("Build ") && !$0.hasPrefix("Compiling") && !$0.hasPrefix("Write") }
        try require(!mine.contains { cliHasCJK(String($0)) }, "安装脚本仍有中文：\(mine.filter { cliHasCJK(String($0)) })")
    }
    try require(try script(install, ["--bogus"], ["LANG": "es_ES.UTF-8"]).err == "Uso: scripts/install.sh [--prefix-home DIR] [--no-login-item] [--with-tmux FILE]\n", "西文 install.sh 用法")
    try require(try script(install, ["--bogus"], ["LANG": "C", "LC_ALL": "zh_CN.UTF-8"]).err == "用法：scripts/install.sh [--prefix-home DIR] [--no-login-item] [--with-tmux FILE]\n", "中文 install.sh 用法（LC_ALL）")
    try require(try script(install, ["--bogus"], ["LANG": "C"]).err == "Usage: scripts/install.sh [--prefix-home DIR] [--no-login-item] [--with-tmux FILE]\n", "C 应为英文")
    try require(try script(uninstall, ["--prefix-home", "relative"], ["LANG": "es_ES.UTF-8"]).err == "HOME debe ser una ruta absoluta\n", "西文 uninstall.sh")
    let removed = try script(uninstall, ["--prefix-home", f.home], ["LANG": "en_US.UTF-8"])
    try require(removed.code == 0 && removed.out.contains("Removed the Mac helper, its settings and the phone keys;") && !cliHasCJK(removed.out),
                "英文卸载说明：\(removed.out)\(removed.err)")
    _ = try script(install, ["--prefix-home", f.home, "--no-login-item"], ["VIBETERM_LANG": "zh-Hans"])
    let removedZH = try script(uninstall, ["--prefix-home", f.home], ["VIBETERM_LANG": "zh-Hans"])
    try require(removedZH.code == 0 && removedZH.out.hasSuffix("已卸载助手、配置和专用公钥；状态目录与备份保留以便恢复。\n"), "中文卸载说明：\(removedZH.out)")
    _ = try f.tm(["kill-server"])
}

test("0.14.0 英西客户：status 的 problem、LC_ALL=C、not_found 按内容、仍有会话的名字、配对兑换、hello 状态、devices 日期、单数", requiresTmux: true) {
    let f = try Fixture()
    // `vibe-host status`: `problem` in the terminal's language, `problem_code` unchanged.
    let share = f.home + "/.local/share/vibeterm"
    try FileManager.default.createDirectory(atPath: share + "/bin", withIntermediateDirectories: true)
    try (installInProgressText + "\n").write(toFile: share + "/.install-in-progress", atomically: true, encoding: .utf8)
    for (lang, problem) in [("zh-Hans", "上次安装没有完成"), ("en", "The last install didn’t finish."), ("es", "La última instalación no terminó.")] {
        let status = try cliStatus(f, ["VIBETERM_LANG": lang])
        try require(status["problem"] as? String == problem && status["problem_code"] as? String == "install_incomplete", "status \(lang)：\(status)")
    }
    try FileManager.default.removeItem(atPath: share + "/.install-in-progress")
    let managedConfig = try String(contentsOfFile: f.config, encoding: .utf8)
    try "x\n".write(toFile: f.config, atomically: true, encoding: .utf8)
    let foreign = try cliStatus(f, ["VIBETERM_LANG": "es"])
    try require(foreign["problem"] as? String == "No se modificó porque no lo instaló Kitestring ni VibeTerm: " + share + "/tmux.conf"
                && foreign["problem_code"] as? String == "foreign_file", "status foreign es：\(foreign)")
    try managedConfig.write(toFile: f.config, atomically: true, encoding: .utf8)

    // LC_ALL=C is English even with a Chinese LANG (POSIX: LC_ALL wins); VIBETERM_LANG still wins.
    func help(_ lang: [String: String]) throws -> String {
        var env = cliEnv(f, nil); for (k, v) in lang { env[k] = v }
        return try run(f.host, ["help"], env: env).out
    }
    let english = try help(["LANG": "en_US.UTF-8"])
    try require(try help(["LC_ALL": "C", "LANG": "zh_CN.UTF-8"]) == english && (try help(["LC_ALL": "POSIX", "LANG": "es_ES.UTF-8"])) == english, "LC_ALL=C 应为英文")
    try require(try help(["LC_MESSAGES": "C", "LANG": "zh_CN.UTF-8"]) == english, "LC_MESSAGES=C 应为英文")
    try require(try help(["LC_ALL": "C", "VIBETERM_LANG": "zh-Hans"]) == cliUsageZH, "VIBETERM_LANG 仍优先")
    try require(try help(["LC_ALL": "", "LANG": "zh_CN.UTF-8"]) == cliUsageZH, "空的 LC_ALL 不算设置")
    var cEnv = cliEnv(f, nil); cEnv["LC_ALL"] = "C"; cEnv["LANG"] = "zh_CN.UTF-8"
    try require(try run("/bin/sh", [repoRoot() + "/scripts/install.sh", "--bogus"], env: cEnv).err == "Usage: scripts/install.sh [--prefix-home DIR] [--no-login-item] [--with-tmux FILE]\n", "install.sh：LC_ALL=C 应为英文")
    try require(try run("/bin/sh", [repoRoot() + "/scripts/uninstall.sh", "--prefix-home", "relative"], env: cEnv).err == "HOME must be an absolute path\n", "uninstall.sh：LC_ALL=C 应为英文")

    // not_found says what was not found; the code stays (the App words files, Kitestring for Mac devices).
    for (message, en, es) in [("文件或文件夹不存在", "The file or folder doesn’t exist.", "El archivo o la carpeta no existe."),
                              ("没有这条反馈：abc", "No such feedback: abc.", "No existe ese comentario: abc."),
                              ("没有这台设备", "No such device.", "No existe ese dispositivo.")] {
        try require(HostTextProbe.error(code: "not_found", message: message, language: .en) == en
                    && HostTextProbe.error(code: "not_found", message: message, language: .es) == es
                    && HostTextProbe.error(code: "not_found", message: message, language: .zh) == message, "not_found：\(message)")
    }
    let feedback = try run(f.host, ["feedback", "show", "nope"], env: cliEnv(f, "en"))
    try require(feedback.code == 2 && feedback.err == "No such feedback: nope.\n", "feedback show 英文：\(feedback.err)")

    // sessions_running: the names in English and Spanish too, one period.
    try require(HostTextProbe.error(code: "sessions_running", message: "x", language: .en) == "Sessions are still running. Close them first.", "无名字的英文")
    try require(HostTextProbe.error(code: "uninstall_failed", message: "x", language: .es)
                == "Desinstalación cancelada. Se conservaron el asistente, su configuración y las sesiones; inténtalo más tarde.", "无原因的西文")
    let made = try f.create("claude", title: "busy")
    let n = "\(made["display_number"] ?? "?")"
    let stopEN = try run(f.host, ["stop-server"], env: cliEnv(f, "en"))
    try require(stopEN.code == 2 && stopEN.err == "Sessions are still running: \(n) claude busy. Close them first.\n", "stop-server 英文：\(stopEN.err)")
    let stopZH = try run(f.host, ["stop-server"], env: cliEnv(f, "zh-Hans"))
    try require(stopZH.err == "仍有运行中的受管会话：\(n) claude busy。请先关闭这些会话。\n", "stop-server 中文不变：\(stopZH.err)")

    // pair-redeem: no language from the phone, so the message stays Chinese whatever the SSH
    // environment says (old Apps read it); the code is what the App words itself.
    let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm-iphone\n"
    func redeem(_ lang: String?) throws -> [String: Any] {
        (try json(run(f.host, ["pair-redeem"], env: cliEnv(f, lang), input: key).out))["error"] as? [String: Any] ?? [:]
    }
    let redeemEN = try redeem("en"), redeemZH = try redeem("zh-Hans")
    try require(redeemEN["code"] as? String == "pairing_invalid" && redeemEN["message"] as? String == "配对码已用过或已作废，请在 Mac 上重新运行 vibeterm pair", "pair-redeem 不随环境变：\(redeemEN)")
    try require(redeemZH["message"] as? String == "配对码已用过或已作废，请在 Mac 上重新运行 vibeterm pair", "pair-redeem 中文：\(redeemZH)")

    // devices: Chinese as before; English and Spanish in their own date order.
    let phoneKey = key.split(separator: " ")[1]
    try require(try run(f.host, ["authorize", key.trimmingCharacters(in: .newlines), "--label", "iphone"], env: f.env).code == 0, "authorize")
    try #"{"\#(phoneKey)":{"name":"Test iPhone","paired_at":"2026-03-05T14:07:00Z"}}"#.write(toFile: f.root + "/state/devices.json", atomically: true, encoding: .utf8)
    func devices(_ lang: String) throws -> String { var env = cliEnv(f, lang); env["TZ"] = "UTC"; return try run(f.host, ["devices"], env: env).out }
    let devZH = try devices("zh-Hans"), devEN = try devices("en"), devES = try devices("es")
    try require(devZH.hasPrefix("Test iPhone  2026-03-05 14:07  不限来源"), "devices 中文：\(devZH)")
    try require(devEN.contains("Mar") && devEN.contains("2026") && !devEN.contains("2026-03-05") && devEN.contains("any source"), "devices 英文：\(devEN)")
    try require(devES.contains("mar") && devES.contains("2026") && !devES.contains("2026-03-05") && devES.contains("cualquier origen"), "devices 西文：\(devES)")

    // One slow request: singular in English and Spanish.
    var slow = cliEnv(f, "en"); slow["VIBETERM_SLOW_LOG_MS"] = "0"
    try? FileManager.default.removeItem(atPath: f.root + "/state/slow-rpc.log")
    _ = try run(f.host, ["rpc"], env: slow, input: try encoded(["v": 1, "op": "list"]))
    try require(try run(f.host, ["doctor"], env: slow).out.contains("[info] slow_rpc: 1 slow-request entry ("), "单条慢请求英文")
    slow["VIBETERM_LANG"] = "es"
    try require(try run(f.host, ["doctor"], env: slow).out.contains("[info] slow_rpc: 1 solicitud lenta registrada ("), "单条慢请求西文")
    _ = try f.tm(["kill-server"])
}

test("0.14.0 hello 的状态说明与文件列表的排序按请求的 lang；缺省照旧", requiresTmux: true) {
    let f = try Fixture()
    // Files in the phone's order: Spanish ñ is a letter after n; English sorts it with n.
    let dir = f.home + "/sorted"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for name in ["nz", "ña", "a10", "a2", "B"] { FileManager.default.createFile(atPath: dir + "/" + name, contents: Data()) }
    let session = try f.create("shell", cwd: dir)
    func names(_ lang: String?) throws -> [String] {
        let listed = try f.result(try rpcLang(f, "fs_list", ["scope": ["session": session["id"] as! String], "path": ""], lang: lang))
        return (listed["entries"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }
    try require(try names("en") == ["a2", "a10", "B", "ña", "nz"], "英文排序：\(try names("en"))")
    try require(try names("es") == ["a2", "a10", "B", "nz", "ña"], "西文排序：\(try names("es"))")
    try require(Set(try names(nil)) == Set(try names("es")), "缺省排序")
    _ = try f.tm(["kill-server"])
    let path = f.root + "/state/sessions.json"
    var newer = try json(String(contentsOfFile: path, encoding: .utf8)); newer["schema"] = 2
    try encoded(newer).write(toFile: path, atomically: true, encoding: .utf8)
    func stateMessage(_ lang: String?) throws -> String {
        ((try f.result(try rpcLang(f, "hello", lang: lang)))["state"] as? [String: Any])?["message"] as? String ?? ""
    }
    try require(try stateMessage(nil).hasPrefix("会话状态由更新版本的助手写入（格式 2"), "hello 状态缺省中文：\(try stateMessage(nil))")
    try require(try stateMessage("en") == "The helper's state was written by a newer version.", "hello 状态英文：\(try stateMessage("en"))")
    try require(try stateMessage("es") == "El estado del asistente lo escribió una versión más nueva.", "hello 状态西文")
}

gitChangesTests()   // GitChangesTests.swift (helper 0.16.6)
appUpdateTests()    // AppUpdateTests.swift (helper 0.16.7, build 80)
accountUsageTests()   // AccountUsageTests.swift (helper 0.16.8, build 81)
usageGuardTests()     // UsageGuardTests.swift (helper 0.27.0)
agyTests()            // AgyTests.swift (helper 0.18.0, Antigravity CLI)
agentsTests()         // AgentsTests.swift (helper 0.33.0, Kimi Code and MiniMax Code)
briefTests()          // BriefTests.swift (helper 0.19.0, session briefs)
desktopGateTests()    // DesktopGateTests.swift (desktop P0, docs/DESKTOP.md)
desktopWakeTests()    // DesktopGateTests.swift (build 95 feedback: open the App when the feature is on)

continuityTests()     // ContinuityTests.swift (helper 0.28.0)
diskTests()           // DiskTests.swift (helper 0.35.0)
projectsTests()       // ProjectsTests.swift (helper 0.29.0)

print("RESULT PASS=\(passed) FAIL=\(failed) SKIP=\(skipped)")
exit(failed == 0 ? 0 : 1)
