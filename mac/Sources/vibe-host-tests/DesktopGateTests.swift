import Darwin
import Foundation
import VibeHostCore

// Remote windows (docs/DESKTOP.md §3, §4.2): `vibe-host desktop` behind ssh-gate only relays bytes
// to the Mac App's Unix socket; with no service there it writes one protocol-v1 `error` frame.

/// A Unix stream listener at `path` (0600) standing in for DesktopService.
private func unixListener(_ path: String) throws -> Int32 {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard bound == 0, listen(fd, 4) == 0 else { close(fd); throw Failure("无法监听 \(path)：\(errno)") }
    chmod(path, 0o600)
    return fd
}

/// Reads one frame `[type][u32 BE length][payload]` from `data`.
private func firstFrame(_ data: Data) -> (type: UInt8, payload: Data)? {
    let b = [UInt8](data)
    guard b.count >= 5 else { return nil }
    let n = Int(UInt32(b[1]) << 24 | UInt32(b[2]) << 16 | UInt32(b[3]) << 8 | UInt32(b[4]))
    guard b.count == 5 + n else { return nil }
    return (b[0], Data(b[5...]))
}

@MainActor func desktopGateTests() {
    test("desktop：没有 DesktopService 时写一条 v1 error 帧并正常退出") {
        let f = try Fixture()
        var env = f.env; env["SSH_ORIGINAL_COMMAND"] = "vibe-host desktop"
        // Never the real `open` (no App is recorded in this home anyway).
        env["VIBETERM_TEST_OPEN_BIN"] = "/usr/bin/false"
        let got = try runRaw(f.host, ["ssh-gate"], env: env, input: Data("ignored".utf8))
        try require(got.code == 0, "退出码应为 0：\(got.code)")
        guard let frame = firstFrame(got.out), frame.type == 0x01,
              let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any] else {
            throw Failure("应为一条控制帧：\(got.out as NSData)")
        }
        try require(object["t"] as? String == "error" && object["code"] as? String == "desktop_unavailable", "error 帧内容：\(object)")
        // A socket file left behind by a service that quit: refused, said so.
        let path = DesktopGate.socketPath(state: f.root + "/state")
        let stale = try unixListener(path); close(stale)
        let again = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        let object2 = firstFrame(again.out).flatMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] }
        try require(again.code == 0 && object2?["code"] as? String == "desktop_not_running", "残留套接字：\(String(describing: object2))")
        // The App quit with the setting on: no socket, the marker stays → "not running", not "off".
        unlink(path)
        FileManager.default.createFile(atPath: DesktopGate.markerPath(state: f.root + "/state"), contents: Data())
        let marked = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        let object3 = firstFrame(marked.out).flatMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] }
        try require(marked.code == 0 && object3?["code"] as? String == "desktop_not_running", "开关开着、App 未运行：\(String(describing: object3))")
        // Turned off: marker gone → "unavailable" again.
        unlink(DesktopGate.markerPath(state: f.root + "/state"))
        let off = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        let object4 = firstFrame(off.out).flatMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] }
        try require(object4?["code"] as? String == "desktop_unavailable", "开关关闭：\(String(describing: object4))")
    }

    test("desktop：经 ssh-gate 在 stdin/stdout 与 Unix 套接字之间原样双向转发") {
        let f = try Fixture()
        let path = DesktopGate.socketPath(state: f.root + "/state")
        let listener = try unixListener(path)
        defer { close(listener); unlink(path) }
        // Binary-safe and larger than any pipe buffer in both directions.
        var upstream = Data((0..<256).map { UInt8($0) })
        upstream.append(Data(repeating: 0x5a, count: 1 << 20))
        let received = LockedData()
        let service = Thread {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 65536)
            // Answer before the request is over (a stream, not request/response) …
            let hello = Array("ready".utf8)
            _ = write(fd, hello, hello.count)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                received.append(Data(buffer.prefix(n)))
            }
            // … and after the phone's side ended: the bytes back, reversed.
            let back = [UInt8](received.value.reversed())
            var offset = 0
            while offset < back.count {
                let w = back.withUnsafeBytes { write(fd, $0.baseAddress! + offset, back.count - offset) }
                if w <= 0 { break }
                offset += w
            }
            close(fd)
        }
        service.start()
        var env = f.env; env["SSH_ORIGINAL_COMMAND"] = ".local/share/vibeterm/bin/vibe-host desktop"
        let got = try runRaw(f.host, ["ssh-gate"], env: env, input: upstream)
        try require(got.code == 0, "退出码：\(got.code)")
        try require(received.value == upstream, "服务端收到 \(received.value.count) 字节，应为 \(upstream.count)")
        try require(got.out == Data("ready".utf8) + Data(upstream.reversed()), "手机端收到 \(got.out.count) 字节")
    }

    // 0.21.3 `desktop_pty`: sshd's terminal (cooked by default) is made raw before any byte moves;
    // every byte value both ways, unchanged (no echo, no CR/LF translation, no signal from 0x03).
    test("desktop：在终端（pty）上运行时先切成原始模式，二进制双向原样转发") {
        let f = try Fixture()
        let path = DesktopGate.socketPath(state: f.root + "/state")
        let listener = try unixListener(path)
        defer { close(listener); unlink(path) }
        let all = Data((0..<256).map { UInt8($0) })
        let upstream = all + Data(repeating: 0x0d, count: 300) + all + Data([0x03, 0x04, 0x1a, 0x1c, 0x7f, 0x0a])
        let received = LockedData()
        let service = Thread {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            _ = all.withUnsafeBytes { write(fd, $0.baseAddress!, all.count) }
            var buffer = [UInt8](repeating: 0, count: 65536)
            while received.value.count < upstream.count {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                received.append(Data(buffer.prefix(n)))
            }
            close(fd)
        }
        service.start()
        var master: Int32 = -1, slave: Int32 = -1
        try require(openpty(&master, &slave, nil, nil, nil) == 0, "openpty")
        defer { close(master) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: f.host)
        process.arguments = ["ssh-gate"]
        var env = f.env; env["SSH_ORIGINAL_COMMAND"] = "vibe-host desktop"; env["VIBETERM_TEST_OPEN_BIN"] = "/usr/bin/false"
        process.environment = env
        let tty = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardInput = tty; process.standardOutput = tty; process.standardError = tty
        try process.run()
        close(slave)
        defer { if process.isRunning { process.terminate() } }
        // The gate makes the terminal raw first thing (the phone also asks for raw modes in pty-req).
        let deadline = Date().addingTimeInterval(10)
        var t = termios()
        while Date() < deadline {
            tcgetattr(master, &t)
            if t.c_lflag & tcflag_t(ECHO | ICANON | ISIG) == 0, t.c_oflag & tcflag_t(OPOST) == 0 { break }
            usleep(5000)
        }
        try require(t.c_lflag & tcflag_t(ECHO | ICANON | ISIG) == 0 && t.c_oflag & tcflag_t(OPOST) == 0
                    && t.c_iflag & tcflag_t(ICRNL | IXON | ISTRIP) == 0, "终端未切成原始模式：lflag \(t.c_lflag) oflag \(t.c_oflag)")
        _ = upstream.withUnsafeBytes { write(master, $0.baseAddress!, upstream.count) }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while out.count < all.count, Date() < deadline {
            var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = read(master, &buffer, buffer.count)
            if n <= 0 { break }
            out.append(contentsOf: buffer.prefix(n))
        }
        while received.value.count < upstream.count, Date() < deadline { usleep(10000) }
        try require(out == all, "手机端收到 \(out.count) 字节，应为原样 256 字节")
        try require(received.value == upstream, "服务端收到 \(received.value.count) 字节，应为原样 \(upstream.count)")
    }

    test("desktop：ssh-gate 只接受不带参数的 desktop；hello 宣告 desktop") {
        let f = try Fixture()
        for bad in ["vibe-host desktop x", "vibe-host desktop ", "vibe-host desktop\n", "vibe-host desktopx", "vibe-host Desktop"] {
            var env = f.env; env["SSH_ORIGINAL_COMMAND"] = bad
            try require(try run(f.host, ["ssh-gate"], env: env).code == 126, "非法 desktop 命令被接受：\(bad)")
        }
        let hello = try json(run(f.host, ["rpc"], env: f.env, input: #"{"v":1,"op":"hello"}"#).out)
        let features = (hello["result"] as? [String: Any])?["features"] as? [String] ?? []
        try require(features.contains("desktop") && features.contains("desktop_pty") && features.contains("port_preview"), "hello features：\(features)")
    }
}

/// A fake Kitestring for Mac bundle in the fixture's home, recorded as the App that manages the
/// helper (`.app-bundle.json`, as HelperLaunch writes it). Nothing in it runs.
private func fakeApp(_ f: Fixture) throws -> String {
    let bundle = f.home + "/Applications/Kitestring.app"
    try FileManager.default.createDirectory(atPath: bundle + "/Contents/MacOS", withIntermediateDirectories: true)
    let info: [String: Any] = ["CFBundleIdentifier": "sh.kitestring.test.fake-desktop", "CFBundleExecutable": "Kitestring"]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: URL(fileURLWithPath: bundle + "/Contents/Info.plist"))
    try "#!/bin/sh\nexit 0\n".write(toFile: bundle + "/Contents/MacOS/Kitestring", atomically: true, encoding: .utf8)
    chmod(bundle + "/Contents/MacOS/Kitestring", 0o755)
    Installer(home: f.home).recordApp(bundle: bundle)
    try require(Installer(home: f.home).appRecord?.path == bundle, "the fake App is recorded")
    return bundle
}

/// A stand-in for /usr/bin/open: logs its arguments, one line per call; `listen` = it also starts
/// a throwaway DesktopService (python3) on the socket, answering "ready" and echoing back.
private func fakeOpen(_ f: Fixture, exit code: Int32, listen: Bool) throws -> (bin: String, log: String) {
    let bin = f.root + "/fake-open-\(code)-\(listen)", log = f.root + "/open.log"
    let socket = DesktopGate.socketPath(state: f.root + "/state")
    let server = """
    import os, socket, sys, time
    time.sleep(0.3)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(sys.argv[1]); os.chmod(sys.argv[1], 0o600); s.listen(1)
    c, _ = s.accept(); c.sendall(b"ready")
    data = b""
    while True:
        b = c.recv(65536)
        if not b: break
        data += b
    c.sendall(data[::-1]); c.close(); s.close(); os.unlink(sys.argv[1])
    """
    // `--warm-up` exits at once: macOS checks a freshly written script on its first run (seconds
    // here), which must not count against the gate's bound.
    var script = "#!/bin/sh\n[ \"$1\" = --warm-up ] && exit 0\nprintf '%s\\n' \"$*\" >> '\(log)'\n"
    if listen {
        try server.write(toFile: f.root + "/fake-service.py", atomically: true, encoding: .utf8)
        script += "/usr/bin/python3 -I '\(f.root)/fake-service.py' '\(socket)' </dev/null >/dev/null 2>&1 &\n"
    }
    script += "exit \(code)\n"
    try script.write(toFile: bin, atomically: true, encoding: .utf8)
    chmod(bin, 0o755)
    _ = try run(bin, ["--warm-up"], env: f.env)
    return (bin, log)
}

private func opens(_ log: String) -> [String] {
    ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}

private func gateCode(_ out: Data) -> String? {
    firstFrame(out).flatMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] }?["code"] as? String
}
private func gateReason(_ out: Data) -> String? {
    firstFrame(out).flatMap { try? JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] }?["reason"] as? String
}

/// Build 95 feedback: the feature on at the Mac (marker), the App closed: the gate opens the App
/// once in the background and relays once its socket answers; never without the marker.
@MainActor func desktopWakeTests() {
    test("desktop 唤醒：开关开着、App 没运行 → 打开一次 App，套接字出现后照常转发") {
        let f = try Fixture()
        let bundle = try fakeApp(f)
        try FileManager.default.createDirectory(atPath: f.root + "/state/desktop", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: DesktopGate.markerPath(state: f.root + "/state"), contents: Data(), attributes: [.posixPermissions: 0o600])
        let open = try fakeOpen(f, exit: 0, listen: true)
        var env = f.env
        env["SSH_ORIGINAL_COMMAND"] = "vibe-host desktop"; env["VIBETERM_TEST_OPEN_BIN"] = open.bin
        env["VIBETERM_TEST_DESKTOP_WAIT_MS"] = "5000"
        let got = try runRaw(f.host, ["ssh-gate"], env: env, input: Data("hello".utf8))
        try require(got.code == 0, "退出码：\(got.code)")
        try require(got.out == Data("ready".utf8) + Data("olleh".utf8), "唤醒后转发：\(String(decoding: got.out, as: UTF8.self))")
        try require(opens(open.log) == ["-g \(bundle) --args \(DesktopWake.launchArgument)"], "只在后台打开一次记录的 App：\(opens(open.log))")
    }

    test("desktop 唤醒：没有标记（Mac 上没开）→ 从不打开 App，回 desktop_unavailable") {
        let f = try Fixture()
        _ = try fakeApp(f)
        let open = try fakeOpen(f, exit: 0, listen: true)
        var env = f.env
        env["SSH_ORIGINAL_COMMAND"] = "vibe-host desktop"; env["VIBETERM_TEST_OPEN_BIN"] = open.bin
        let started = Date()
        let got = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        try require(gateCode(got.out) == "desktop_unavailable", "无标记：\(String(describing: gateCode(got.out)))")
        try require(opens(open.log).isEmpty, "无标记时不得打开 App：\(opens(open.log))")
        print("TIMING nomarker", Date().timeIntervalSince(started)); try require(Date().timeIntervalSince(started) < 2, "无标记时立即回答")
        // A dead socket file alone (no marker) says "not running" as before, still without opening.
        let path = DesktopGate.socketPath(state: f.root + "/state")
        let stale = try unixListener(path); close(stale)
        let again = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        try require(gateCode(again.out) == "desktop_not_running" && opens(open.log).isEmpty, "只有残留套接字：\(String(describing: gateCode(again.out))) \(opens(open.log))")
    }

    test("desktop 唤醒：打开失败或 App 不应答 → 在时限内回 desktop_not_running") {
        let f = try Fixture()
        _ = try fakeApp(f)
        try FileManager.default.createDirectory(atPath: f.root + "/state/desktop", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: DesktopGate.markerPath(state: f.root + "/state"), contents: Data(), attributes: [.posixPermissions: 0o600])
        // open fails: answered at once.
        let failing = try fakeOpen(f, exit: 1, listen: false)
        var env = f.env
        env["SSH_ORIGINAL_COMMAND"] = "vibe-host desktop"; env["VIBETERM_TEST_OPEN_BIN"] = failing.bin
        var started = Date()
        let failed = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        try require(gateCode(failed.out) == "desktop_not_running" && gateReason(failed.out) == "open_failed", "打开失败：\(String(describing: gateCode(failed.out))) \(String(describing: gateReason(failed.out)))")
        let failedTook = Date().timeIntervalSince(started)
        try require(opens(failing.log).count == 1 && failedTook < 2, "打开一次、立即回答：\(failedTook) s，\(opens(failing.log))")
        // open succeeds but nothing ever answers: the full bound (5 s), not longer.
        try? FileManager.default.removeItem(atPath: failing.log)
        let silent = try fakeOpen(f, exit: 0, listen: false)
        env["VIBETERM_TEST_OPEN_BIN"] = silent.bin
        started = Date()
        let timedOut = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        let took = Date().timeIntervalSince(started)
        try require(gateCode(timedOut.out) == "desktop_not_running" && gateReason(timedOut.out) == "app_timeout", "不应答：\(String(describing: gateCode(timedOut.out))) \(String(describing: gateReason(timedOut.out)))")
        try require(opens(silent.log).count == 1 && took >= 4.8 && took < 7, "等满约 5 秒就停：\(took) s，\(opens(silent.log))")
        // Astra r1: the woken App cannot listen (takes its marker back, writes listen_failed): the
        // first request already says listener_failed, without waiting out the bound.
        let marker = DesktopGate.markerPath(state: f.root + "/state"), failedFile = DesktopGate.listenFailedPath(state: f.root + "/state")
        let breaking = f.root + "/fake-open-breaks"
        try "#!/bin/sh\n[ \"$1\" = --warm-up ] && exit 0\n(sleep 0.3; : > '\(failedFile)'; rm -f '\(marker)') </dev/null >/dev/null 2>&1 &\nexit 0\n"
            .write(toFile: breaking, atomically: true, encoding: .utf8)
        chmod(breaking, 0o755)
        _ = try run(breaking, ["--warm-up"], env: f.env)
        env["VIBETERM_TEST_OPEN_BIN"] = breaking
        started = Date()
        let first = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        let firstTook = Date().timeIntervalSince(started)
        try require(gateCode(first.out) == "desktop_not_running" && gateReason(first.out) == "listener_failed" && firstTook < 3,
                    "首次唤醒即报 listener_failed：\(String(describing: gateCode(first.out))) \(String(describing: gateReason(first.out))) \(firstTook) s")
    }

    test("desktop 唤醒（进程内）：打开器只在有标记时调用一次；时限；套接字出现即连上") {
        let f = try Fixture()
        let state = f.root + "/state"
        try FileManager.default.createDirectory(atPath: state + "/desktop", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let calls = LockedData()
        func wake(_ ok: Bool, wait: TimeInterval, listen: Bool) -> DesktopWake {
            DesktopWake(state: state, appBundle: { "/Applications/Fake.app" }, opener: { bundle in
                calls.append(Data(bundle.utf8 + [0x0a]))
                if listen {
                    Thread.detachNewThread {
                        usleep(300_000)
                        guard let fd = try? unixListener(DesktopGate.socketPath(state: state)) else { return }
                        let c = accept(fd, nil, nil)
                        _ = write(c, "ok", 2); close(c); close(fd)
                    }
                }
                return ok
            }, wait: wait, poll: 0.05)
        }
        // No marker: neither the bundle lookup's result nor the opener is used.
        var r = wake(true, wait: 1, listen: false).connect()
        try require(r.fd == nil && !r.opened && calls.value.isEmpty, "无标记：不调用打开器")
        FileManager.default.createFile(atPath: DesktopGate.markerPath(state: state), contents: Data(), attributes: [.posixPermissions: 0o600])
        // Opener fails: nil at once.
        var started = Date()
        r = wake(false, wait: 1, listen: false).connect()
        try require(r.fd == nil && !r.opened && calls.value.count == "/Applications/Fake.app\n".utf8.count && Date().timeIntervalSince(started) < 0.5, "打开失败：立即返回")
        // Opened, never answers: the bound.
        started = Date()
        r = wake(true, wait: 0.6, listen: false).connect()
        let took = Date().timeIntervalSince(started)
        try require(r.fd == nil && r.opened && took >= 0.55 && took < 1.5, "时限：\(took)")
        // Opened, the socket appears: connected.
        r = wake(true, wait: 5, listen: true).connect()
        guard let fd = r.fd else { throw Failure("套接字出现后应连上") }
        var buffer = [UInt8](repeating: 0, count: 8)
        let n = read(fd, &buffer, 8); close(fd)
        try require(r.opened && n == 2 && String(decoding: buffer.prefix(2), as: UTF8.self) == "ok", "连上的是新服务")
        unlink(DesktopGate.socketPath(state: state))
        // A wait over the bound is capped.
        try require(DesktopWake(state: state, appBundle: { nil }, opener: { _ in false }, wait: 60).wait == DesktopWake.maxWait, "时限上限 5 秒")
        try require(DesktopWake.wait(["VIBETERM_TEST_DESKTOP_WAIT_MS": "9000"]) == 5 && DesktopWake.wait(["VIBETERM_TEST_DESKTOP_WAIT_MS": "800"]) == 0.8, "测试用的等待只能更短")
    }

    test("0.22.0 desktop 唤醒：记录失效时按 bundle ID 找「应用程序」里的 App；找不到 / 监听失败时说原因") {
        let f = try Fixture()
        let state = f.root + "/state"
        let bundle = try fakeApp(f)
        let installer = Installer(home: f.home)
        try FileManager.default.createDirectory(atPath: state + "/desktop", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: DesktopGate.markerPath(state: state), contents: Data(), attributes: [.posixPermissions: 0o600])
        // The App moved: the record names a path that is gone.
        let ok: (String, String) -> Bool = { _, _ in true }
        let moved = f.home + "/Applications/Moved.app"
        try FileManager.default.moveItem(atPath: bundle, toPath: moved)
        try require(DesktopWake.recordedApp(installer) == nil, "the record is stale")
        try require(DesktopWake.locatedApp(installer, environment: ["VIBETERM_TEST_APP_URL": moved], verify: ok) == moved, "found by bundle ID in ~/Applications")
        // Astra r1: only a copy signed like the helper (valid signature, this bundle ID, same team).
        try require(DesktopWake.locatedApp(installer, environment: ["VIBETERM_TEST_APP_URL": moved], verify: { _, _ in false }) == nil, "not signed like the helper: not opened")
        try require(DesktopWake.ownTeam == nil && !DesktopWake.signedLikeMe(moved, "sh.kitestring.test.fake-desktop"), "an unsigned / ad hoc helper never uses the fallback")
        try require(!DesktopWake.signed("/System/Applications/Calculator.app", bundleID: "com.apple.calculator", team: "ABCDE12345"), "another team's App is refused")
        try require(!DesktopWake.signed(moved, bundleID: "sh.kitestring.test.fake-desktop", team: "ABCDE12345"), "an unsigned bundle is refused")
        try require(DesktopWake.locatedApp(installer, environment: ["VIBETERM_TEST_APP_URL": "-"], verify: ok) == nil, "Launch Services knows none")
        // Outside the Applications folders (a build folder, a disk image): never.
        let build = f.root + "/DerivedData/Kitestring.app"
        try FileManager.default.createDirectory(atPath: (build as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: moved, toPath: build)
        try require(DesktopWake.locatedApp(installer, environment: ["VIBETERM_TEST_APP_URL": build], verify: ok) == nil, "a build folder is not opened")
        // Another bundle ID at the found path, or a folder others can write: no.
        chmod(moved, 0o777)
        try require(DesktopWake.locatedApp(installer, environment: ["VIBETERM_TEST_APP_URL": moved], verify: ok) == nil, "writable by others")
        chmod(moved, 0o755)
        // No record at all: the login item marker names the App (and so its bundle ID).
        try FileManager.default.removeItem(atPath: installer.appRecordPath)
        try require(DesktopWake.locatedApp(installer, environment: ["VIBETERM_TEST_APP_URL": moved], verify: ok) == nil, "no record, no marker: nothing")
        try (moved + "\n").write(toFile: installer.appLoginItemMarker, atomically: true, encoding: .utf8)
        chmod(installer.appLoginItemMarker, 0o644)
        try require(DesktopWake.locatedApp(installer, environment: ["VIBETERM_TEST_APP_URL": moved], verify: ok) == moved, "bundle ID from the login item marker")
        // Through the gate (an unsigned test helper: no Launch Services fallback): nothing is
        // opened, reason no_app_record at once.
        let open = try fakeOpen(f, exit: 0, listen: true)
        var env = f.env
        env["SSH_ORIGINAL_COMMAND"] = "vibe-host desktop"; env["VIBETERM_TEST_OPEN_BIN"] = open.bin
        env["VIBETERM_TEST_DESKTOP_WAIT_MS"] = "5000"; env["VIBETERM_TEST_APP_URL"] = moved
        let none = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        try require(gateCode(none.out) == "desktop_not_running" && gateReason(none.out) == "no_app_record" && opens(open.log).isEmpty,
                    "no App: \(String(describing: gateCode(none.out))) \(String(describing: gateReason(none.out)))")
        // The App could not listen (it removed its marker and said so): reason listener_failed, nothing opened.
        unlink(DesktopGate.markerPath(state: state))
        FileManager.default.createFile(atPath: DesktopGate.listenFailedPath(state: state), contents: Data(), attributes: [.posixPermissions: 0o600])
        let failed = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        try require(gateCode(failed.out) == "desktop_not_running" && gateReason(failed.out) == "listener_failed" && opens(open.log).isEmpty,
                    "listener failed: \(String(describing: gateCode(failed.out))) \(String(describing: gateReason(failed.out)))")
        // Nothing at all: off, no reason.
        unlink(DesktopGate.listenFailedPath(state: state))
        let off = try runRaw(f.host, ["ssh-gate"], env: env, input: Data())
        try require(gateCode(off.out) == "desktop_unavailable" && gateReason(off.out) == nil, "off: \(String(describing: gateCode(off.out)))")
    }

    test("desktop 唤醒：只打开安全的记录（本用户、别人不可写、不是链接、不在磁盘映像）") {
        let f = try Fixture()
        let installer = Installer(home: f.home)
        try require(DesktopWake.recordedApp(installer) == nil, "没有记录：不打开")
        let bundle = try fakeApp(f)
        try require(DesktopWake.recordedApp(installer) == bundle, "安全的记录：\(String(describing: DesktopWake.recordedApp(installer)))")
        chmod(installer.appRecordPath, 0o666)
        try require(DesktopWake.recordedApp(installer) == nil, "记录别人可写：不打开")
        chmod(installer.appRecordPath, 0o644)
        chmod(bundle, 0o777)
        try require(DesktopWake.recordedApp(installer) == nil, "App 目录别人可写：不打开")
        chmod(bundle, 0o755)
        // The recorded path is a symlink to the bundle.
        let link = f.home + "/Applications/Link.app"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: bundle)
        try "{\"bundle_id\":\"sh.kitestring.test.fake-desktop\",\"executable\":\"Kitestring\",\"path\":\"\(link)\"}\n"
            .write(toFile: installer.appRecordPath, atomically: true, encoding: .utf8)
        chmod(installer.appRecordPath, 0o644)
        try require(DesktopWake.recordedApp(installer) == nil, "链接：不打开")
        // A different bundle ID at the recorded path.
        try "{\"bundle_id\":\"sh.kitestring.other\",\"executable\":\"Kitestring\",\"path\":\"\(bundle)\"}\n"
            .write(toFile: installer.appRecordPath, atomically: true, encoding: .utf8)
        chmod(installer.appRecordPath, 0o644)
        try require(DesktopWake.recordedApp(installer) == nil, "Bundle ID 不符：不打开")
    }
}

final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ more: Data) { lock.lock(); data.append(more); lock.unlock() }
    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
}
