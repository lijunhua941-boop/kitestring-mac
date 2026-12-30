import Darwin
import DesktopHostCore
import XCTest
import VibeHostCore

/// 远程查看与操作 in the App (docs/DESKTOP.md §3, §6): off by default (no socket), on = marker +
/// socket, quitting keeps the setting, off removes both; viewers counted and disconnected; the
/// System Settings panes and the menu bar wording. A temporary state directory and defaults suite;
/// no grant is needed (nothing is captured).
@MainActor
final class RemoteDesktopTests: XCTestCase {
    var root = ""
    var defaults: UserDefaults!
    let suite = "sh.kitestring.test.remote-desktop"

    override func setUp() async throws {
        // As the App does at launch (KitestringApp): a write to a closed stream is EPIPE, never a
        // SIGPIPE that ends the process. The test runner does not run the App's launch code, and a
        // system framework thread in it was seen raising SIGPIPE during these tests (build 97).
        signal(SIGPIPE, SIG_IGN)
        var template = Array("/tmp/kite-remote.XXXXXX".utf8CString)
        root = String(cString: mkdtemp(&template)!)
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(atPath: root)
    }

    private func model() -> RemoteDesktopModel {
        RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state"),
                           grants: { RemoteDesktopGrants(screenRecording: false, accessibility: false) }, log: nil, relaunch: { _ in })
    }
    private var socket: String { root + "/state/desktop/desktop.sock" }
    private var marker: String { root + "/state/desktop/enabled" }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private func connect() -> Int32? {
        var addr = sockaddr_un()
        let bytes = Array(socket.utf8)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        // The test process must not die of SIGPIPE when a service closes the stream first.
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if r != 0 { close(s); return nil }
        return s
    }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testOffByDefaultNoSocket() {
        XCTAssertFalse(RemoteDesktopSettings.enabled(defaults))
        let m = model()
        m.launch()
        XCTAssertFalse(m.enabled)
        XCTAssertFalse(exists(socket), "off: no socket")
        XCTAssertFalse(exists(marker))
        XCTAssertNil(connect())
    }

    func testOnQuitRelaunchOff() async throws {
        let m = model()
        m.setEnabled(true)
        XCTAssertNil(m.error)
        XCTAssertTrue(RemoteDesktopSettings.enabled(defaults))
        XCTAssertTrue(exists(socket) && exists(marker))
        var st = stat()
        stat(socket, &st); XCTAssertEqual(st.st_mode & 0o777, 0o600)
        stat(root + "/state/desktop", &st); XCTAssertEqual(st.st_mode & 0o777, 0o700)

        guard let fd = connect() else { return XCTFail("cannot connect") }
        await wait { m.viewers == 1 }
        XCTAssertEqual(m.viewers, 1)
        XCTAssertTrue(m.indicator.watched)
        m.disconnectAll()
        // The phone hears why before the stream ends.
        var buffer = [UInt8](repeating: 0, count: 4096)
        var got = [UInt8]()
        while true { let n = read(fd, &buffer, buffer.count); if n <= 0 { break }; got += buffer.prefix(n) }
        close(fd)
        XCTAssertTrue(String(decoding: got.dropFirst(5), as: UTF8.self).contains("stopped_on_mac"))
        await wait { m.viewers == 0 }
        XCTAssertEqual(m.viewers, 0)

        m.quit()
        XCTAssertFalse(exists(socket), "quit: socket gone")
        XCTAssertTrue(exists(marker), "quit: marker kept (the gate says not running)")
        let again = model()
        again.launch()
        XCTAssertTrue(again.enabled && exists(socket), "relaunch listens again")
        again.setEnabled(false)
        XCTAssertFalse(RemoteDesktopSettings.enabled(defaults))
        XCTAssertFalse(exists(socket) || exists(marker), "off: both removed")
        XCTAssertNil(connect())
    }

    /// Build 95 feedback: the setting was off, yet a marker and a dead socket left by the dev host
    /// made the phone say "not running". Launching with the setting off clears them; a socket that
    /// answers (a live service in another process) is left alone, marker included.
    func testLaunchOffRemovesLeftoverMarkerAndDeadSocket() throws {
        try FileManager.default.createDirectory(atPath: root + "/state/desktop", withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: marker, contents: Data(), attributes: [.posixPermissions: 0o600])
        // A socket file nobody answers on.
        let dead = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        let path = socket
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: Array(path.utf8)); raw[path.utf8.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(dead, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        close(dead)
        XCTAssertEqual(bound, 0)
        XCTAssertTrue(exists(socket) && exists(marker), "leftovers in place")
        XCTAssertNil(connect(), "the socket is dead")

        let m = model()
        XCTAssertTrue(m.launch(), "a launch by hand keeps running")
        XCTAssertFalse(m.enabled)
        XCTAssertFalse(exists(socket), "launch with the setting off: dead socket removed")
        XCTAssertFalse(exists(marker), "launch with the setting off: leftover marker removed")
        XCTAssertFalse(RemoteDesktopSettings.enabled(defaults), "the setting stays off")

        // A live service of another process on the same state directory: untouched.
        let other = DesktopHosting(stateDirectory: root + "/state")
        other.service.log = { _ in }
        try other.enable()
        defer { other.disable() }
        model().launch()
        XCTAssertTrue(exists(socket) && exists(marker), "a live socket and its marker are left alone")
        guard let fd = connect() else { return XCTFail("the live service still answers") }
        close(fd)
    }

    /// Opened by the helper for a phone (`--kite-desktop-wake`) on a stale marker while the setting
    /// is off: the leftovers go and the App does not keep running; with the setting on it does.
    func testWakeLaunchWhileOffRemovesMarkerAndQuits() throws {
        try FileManager.default.createDirectory(atPath: root + "/state/desktop", withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        FileManager.default.createFile(atPath: marker, contents: Data(), attributes: [.posixPermissions: 0o600])
        let m = model()
        XCTAssertFalse(m.launch(openedForDesktop: true), "off: quit right after cleaning up")
        XCTAssertFalse(exists(marker), "stale marker removed")
        XCTAssertFalse(exists(socket) || RemoteDesktopSettings.enabled(defaults), "nothing started")

        let on = model()
        on.setEnabled(true)
        on.quit()
        let woken = model()
        XCTAssertTrue(woken.launch(openedForDesktop: true), "on: keeps running for the phone")
        XCTAssertTrue(exists(socket) && exists(marker))
        woken.setEnabled(false)
    }

    /// Turning it off removes the marker before the service stops: the gate never opens the App
    /// for a phone on the way out.
    func testDisableRemovesMarkerFirst() throws {
        let m = model()
        m.setEnabled(true)
        guard let fd = connect() else { return XCTFail("cannot connect") }
        defer { close(fd) }
        let markerPath = marker
        let seen = NSLock(); var markerAtStop: Bool?
        m.hosting.service.onViewersChanged = { n in
            if n == 0 { seen.withLock { if markerAtStop == nil { markerAtStop = FileManager.default.fileExists(atPath: markerPath) } } }
        }
        Thread.sleep(forTimeInterval: 0.2)
        m.setEnabled(false)
        for _ in 0..<100 where seen.withLock({ markerAtStop }) == nil { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(seen.withLock { markerAtStop }, false, "the marker was gone when the stream ended")
    }

    func testPanesAndIndicator() {
        XCTAssertEqual(PrivacyPane.screenRecording.url.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        XCTAssertEqual(PrivacyPane.accessibility.url.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        let idle = RemoteDesktopIndicator(viewers: 0)
        XCTAssertNil(idle.menuTitle)
        XCTAssertEqual(idle.symbol(serverRunning: false, confirmed: false), "questionmark.circle")
        XCTAssertEqual(idle.symbol(serverRunning: true), "point.3.filled.connected.trianglepath.dotted")
        XCTAssertEqual(idle.symbol(serverRunning: false), "point.3.connected.trianglepath.dotted")
        let watched = RemoteDesktopIndicator(viewers: 2)
        XCTAssertEqual(watched.symbol(serverRunning: false, confirmed: false), "eye.circle.fill")
        XCTAssertEqual(watched.symbol(serverRunning: true), "eye.circle.fill")
        XCTAssertTrue(watched.menuTitle?.contains("2") == true)
        XCTAssertEqual(model().grants, RemoteDesktopGrants(screenRecording: false, accessibility: false))
    }

    /// Build 97 (item 3): Accessibility granted while the App runs, event posting still off in this
    /// process: the App starts itself again once (not while a phone's input is under way, at most
    /// once every 10 minutes, and never when Accessibility was on from the start).
    func testRelaunchOnceWhenAccessibilityGrantedWhileRunning() {
        var current = RemoteDesktopGrants(screenRecording: true, accessibility: false, postEvents: false)
        var relaunches = 0
        let m = RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state"),
                                   grants: { current }, log: nil, relaunch: { _ in relaunches += 1 })
        m.setEnabled(true)
        m.refreshGrants()
        XCTAssertEqual(relaunches, 0, "nothing granted yet")
        current.accessibility = true
        m.refreshGrants()
        XCTAssertEqual(relaunches, 1, "granted while running, posting still off: relaunch")
        XCTAssertFalse(m.hosting.isRunning, "the listener closed before the new instance starts")
        // The new instance binds the same socket; the old one's quit afterwards leaves it alone.
        let successor = DesktopHosting(stateDirectory: root + "/state")
        XCTAssertNoThrow(try successor.enable())
        m.quit()
        XCTAssertTrue(successor.socketAnswers, "a late quit of the old instance keeps the new socket")
        successor.disable()
        m.refreshGrants()
        XCTAssertEqual(relaunches, 1, "once")
        XCTAssertNotNil(defaults.object(forKey: PostEventRelaunch.key), "time kept")
        // The next run (the same defaults): within 10 minutes, no second relaunch.
        current.accessibility = false
        let again = RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state2"),
                                       grants: { current }, log: nil, relaunch: { _ in relaunches += 1 })
        again.setEnabled(true)
        current.accessibility = true
        again.refreshGrants()
        XCTAssertEqual(relaunches, 1, "the loop guard holds")
        again.setEnabled(false); m.setEnabled(false)
        // The new instance could not be opened: this one listens again.
        defaults.removeObject(forKey: PostEventRelaunch.key)
        current.accessibility = false
        let failing = RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state3"),
                                         grants: { current }, log: nil, relaunch: { failed in relaunches += 1; failed() })
        failing.setEnabled(true)
        current.accessibility = true
        failing.refreshGrants()
        XCTAssertEqual(relaunches, 2, "tried")
        XCTAssertTrue(failing.hosting.isRunning, "listening again after a failed relaunch")
        failing.setEnabled(false)
        let now = Date()
        let granted = RemoteDesktopGrants(screenRecording: true, accessibility: true, postEvents: false)
        XCTAssertFalse(PostEventRelaunch.due(sawAccessibilityOff: false, grants: granted, inputIdle: true, last: nil, now: now), "on from the start: no use")
        XCTAssertFalse(PostEventRelaunch.due(sawAccessibilityOff: true, grants: granted, inputIdle: false, last: nil, now: now), "input under way")
        XCTAssertTrue(PostEventRelaunch.due(sawAccessibilityOff: true, grants: granted, inputIdle: true, last: now.timeIntervalSince1970 - 601, now: now), "after 10 minutes")
        var ok = granted; ok.postEvents = true
        XCTAssertFalse(PostEventRelaunch.due(sawAccessibilityOff: true, grants: ok, inputIdle: true, last: nil, now: now), "posting works: no relaunch")
    }
    /// Build 109 (M5c): a watch that cannot capture while Screen Recording reads as granted:
    /// the window says so and the App relaunches once (same 10-minute guard); not granted: nothing.
    func testRelaunchWhenCaptureFailsAlthoughGranted() {
        var current = RemoteDesktopGrants(screenRecording: false, accessibility: true, postEvents: true)
        var relaunches = 0
        let m = RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state"),
                                   grants: { current }, log: nil, relaunch: { _ in relaunches += 1 })
        m.setEnabled(true)
        m.captureRefused("screen_recording_denied")
        XCTAssertEqual(relaunches, 0, "not granted: the grant row says what to do")
        XCTAssertFalse(m.captureNeedsRelaunch)
        current.screenRecording = true
        // Astra r1: an ordinary stop or failure is not a refusal: nothing happens.
        m.captureRefused("capture_failed")
        XCTAssertEqual(relaunches, 0, "a plain capture_failed never relaunches")
        XCTAssertFalse(m.captureNeedsRelaunch)
        m.captureRefused(DesktopCaptureDenial.code)
        XCTAssertTrue(m.captureNeedsRelaunch, "the window offers 退出并重新打开")
        XCTAssertEqual(relaunches, 1, "granted but macOS refused: relaunch once")
        m.captureRefused(DesktopCaptureDenial.code)
        XCTAssertEqual(relaunches, 1, "while relaunching: once")
        m.setEnabled(false)
        let again = RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state2"),
                                       grants: { current }, log: nil, relaunch: { _ in relaunches += 1 })
        again.setEnabled(true)
        again.captureRefused("screen_recording_denied")
        XCTAssertEqual(relaunches, 1, "within 10 minutes: no second relaunch")
        XCTAssertTrue(again.captureNeedsRelaunch, "but the window still offers it")
        again.relaunchNow()
        XCTAssertEqual(relaunches, 2, "the button always works")
        again.setEnabled(false)
        let now = Date()
        XCTAssertFalse(PostEventRelaunch.dueForCapture(grants: current, inputIdle: false, last: nil, now: now), "input under way")
        XCTAssertTrue(PostEventRelaunch.dueForCapture(grants: current, inputIdle: true, last: now.timeIntervalSince1970 - 601, now: now))
        var off = current; off.screenRecording = false
        XCTAssertFalse(PostEventRelaunch.dueForCapture(grants: off, inputIdle: true, last: nil, now: now))
        // Which failures are macOS's refusal.
        let declined = NSError(domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain", code: -3801)
        XCTAssertTrue(DesktopCaptureDenial.isDenial(declined))
        XCTAssertTrue(DesktopCaptureDenial.isDenial(NSError(domain: "x", code: 1, userInfo: [NSUnderlyingErrorKey: declined])))
        XCTAssertFalse(DesktopCaptureDenial.isDenial(NSError(domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain", code: -3817)), "stopped by the user")
        XCTAssertFalse(DesktopCaptureDenial.isDenial(NSError(domain: "com.apple.ScreenCaptureKit.SCStreamErrorDomain", code: -3805)))
    }
}

extension RemoteDesktopTests {
    func testRepairDoesNotBypassConsentOrReopenGrantedPanes() {
        let m = model()
        XCTAssertEqual(m.repair(.resume), .disabled)
        XCTAssertEqual(m.repair(.screen), .disabled)
        m.setEnabled(true)
        defer { m.setEnabled(false) }
        var opened: [PrivacyPane] = []
        XCTAssertEqual(m.repair(.screen) { pane, _ in opened.append(pane); return true }, .settings)
        XCTAssertEqual(opened, [.screenRecording])
        XCTAssertEqual(m.repair(.screen) { _, _ in XCTFail(); return true }, .cooldown)
        XCTAssertEqual(m.repair(.accessibility) { pane, _ in opened.append(pane); return false }, .failed)
        XCTAssertEqual(opened, [.screenRecording, .accessibility])
        XCTAssertTrue(m.enabled && !m.grants.screenRecording && !m.grants.accessibility)
        XCTAssertTrue(exists(marker))
    }

    func testRepairCanRelaunchWithStalePreflightAfterGrant() {
        var attempts = 0
        let m = RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state"),
            grants: { .init(screenRecording: false, accessibility: false, postEvents: false) },
            log: nil, relaunch: { failed in attempts += 1; failed() })
        m.setEnabled(true)
        defer { m.setEnabled(false) }
        XCTAssertEqual(m.repair(.restart), .restarting)
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(m.grants.screenRecording)
        XCTAssertFalse(m.grants.accessibility)
    }

    func testRepairProtectsViewerAndVerifiesActualRestartFailure() async throws {
        var attempts = 0
        let m = RemoteDesktopModel(defaults: defaults, hosting: DesktopHosting(stateDirectory: root + "/state"),
            grants: { .init(screenRecording: true, accessibility: true, postEvents: false) },
            log: nil, relaunch: { failed in attempts += 1; failed() })
        m.setEnabled(true)
        defer { m.setEnabled(false) }
        XCTAssertEqual(m.repair(.accessibility) { _,_ in XCTFail(); return true }, .changed)
        let fd = try XCTUnwrap(connect())
        await wait { m.hosting.service.viewerCount > 0 }
        XCTAssertEqual(m.repair(.restart), .busy)
        XCTAssertEqual(attempts, 0)
        close(fd)
        await wait { m.hosting.service.viewerCount == 0 }
        XCTAssertEqual(m.repair(.restart), .restarting)
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(m.hosting.isRunning && exists(socket))
        XCTAssertEqual(m.repair(.restart), .cooldown)
        XCTAssertEqual(attempts, 1)
    }

    func testRepairMailboxAndListenerRecovery() async throws {
        let m = model()
        let d = m.hosting.directory
        XCTAssertEqual(DesktopRepair.exchange(.resume, instance: nil, directory: d) { XCTFail(); return true }, .disabled)
        m.setEnabled(true)
        defer { m.setEnabled(false) }
        let run = try XCTUnwrap(DesktopHealth.report(d)["instance"])
        XCTAssertEqual(DesktopRepair.exchange(.screen, instance: UUID().uuidString, directory: d) { XCTFail(); return false }, .changed)
        m.hosting.suspend()
        DesktopHealth.clear(d)
        XCTAssertFalse(m.hosting.isRunning)
        let request = Task.detached {
            DesktopRepair.exchange(.resume, instance: nil, directory: d) { true }
        }
        await wait { self.exists(d + "/repair-v1") }
        XCTAssertEqual(DesktopRepair.exchange(.resume, instance: nil, directory: d) { XCTFail(); return true }, .busy)
        m.pollRepair()
        let result = await request.value
        XCTAssertEqual(result, .resumed)
        XCTAssertTrue(m.hosting.isRunning && exists(socket))
        XCTAssertEqual(DesktopHealth.report(d)["state"], "listening")
        let task = Task.detached {
            DesktopRepair.exchange(.restart, instance: run, directory: d) { false }
        }
        await wait { self.exists(d + "/repair-v1") }
        var handled = 0
        for _ in 0..<2 {
            DesktopRepair.poll(d, instance: run) { _ in handled += 1; return .changed }
        }
        let reply = await task.value
        XCTAssertEqual(reply, .changed)
        XCTAssertEqual(handled, 1)
        let trap = d + "/trap"
        try Data("sentinel".utf8).write(to: URL(fileURLWithPath: trap))
        XCTAssertEqual(symlink(trap, d + "/repair-v1"), 0)
        DesktopRepair.poll(d, instance: run) { _ in XCTFail(); return .changed }
        XCTAssertEqual(DesktopRepair.exchange(.screen, instance: run, directory: d) { false }, .failed)
        XCTAssertEqual(try String(contentsOfFile: trap, encoding: .utf8), "sentinel")
    }

    func testPermissionHeartbeat() throws {
        let m = model()
        let dir = m.hosting.directory
        func report(_ seconds: Double = 0) -> [String:String] {
            DesktopHealth.report(dir, now: Date().addingTimeInterval(seconds))
        }
        XCTAssertEqual(report()["state"], "off")
        m.setEnabled(true)
        defer { m.setEnabled(false) }
        XCTAssertEqual(report()["state"], "listening")
        XCTAssertEqual(report()["screen"], "no")
        XCTAssertEqual(report()["ax"], "no")
        XCTAssertEqual(report()["post"], "yes")
        XCTAssertEqual(report(30), ["state":"unavailable"])
        XCTAssertEqual(report(-60), ["state":"unavailable"])
        let path = dir + "/preflight-v1.json"
        XCTAssertEqual(chmod(path, 0o644), 0)
        XCTAssertEqual(report()["state"], "unavailable")
        XCTAssertEqual(unlink(path), 0)
        XCTAssertEqual(symlink(marker, path), 0)
        XCTAssertEqual(report()["state"], "unavailable")
        // On a failed start there is deliberately no enabled marker. Disable clears both.
        XCTAssertEqual(unlink(marker), 0)
        XCTAssertTrue(FileManager.default.createFile(atPath: dir + "/listen_failed", contents: Data(), attributes: [.posixPermissions: 0o600]))
        XCTAssertEqual(report(), ["state":"listener_failed"])
        m.setEnabled(false)
        XCTAssertEqual(report(), ["state":"off"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}
