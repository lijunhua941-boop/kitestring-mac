import Darwin
import DesktopHostCore
import ServiceManagement
@testable import VibeHostCore
import XCTest

/// The App's helper calls (VibeHostCore, in-process as the App makes them), each in a temporary
/// HOME and VIBETERM_STATE_DIR: install from a bundle, take over an older install, update by
/// atomic replacement, uninstall, and the pairing library. scripts/test_mac_app.sh passes the
/// helper and tmux to copy into the fake bundle (TEST_RUNNER_KITE_TEST_HELPER / _TMUX).
final class KitestringMacTests: XCTestCase {
    var root = "", home = "", saved: [String: String?] = [:]
    var helper: String { ProcessInfo.processInfo.environment["KITE_TEST_HELPER"] ?? "" }
    var tmux: String { ProcessInfo.processInfo.environment["KITE_TEST_TMUX"] ?? "" }

    override func setUpWithError() throws {
        try XCTSkipIf(helper.isEmpty || tmux.isEmpty, "KITE_TEST_HELPER / KITE_TEST_TMUX not set (run scripts/test_mac_app.sh)")
        var template = Array("/tmp/kite-app-test.XXXXXX".utf8CString)
        root = String(cString: mkdtemp(&template)!)
        home = root + "/h"
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        set("HOME", home); set("VIBETERM_STATE_DIR", root + "/state"); set("VIBETERM_TMUX_SOCKET", root + "/s")
        set("VIBETERM_AUTHORIZED_KEYS", home + "/.ssh/authorized_keys"); set("VIBETERM_TMUX_BIN", nil)
    }
    override func tearDownWithError() throws {
        if !root.isEmpty {
            _ = try? command(tmux, ["-S", root + "/s", "kill-server"], timeout: 5)
            try? FileManager.default.removeItem(atPath: root)
        }
        for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
        saved = [:]
    }
    func set(_ key: String, _ value: String?) {
        if saved[key] == nil { saved[key] = ProcessInfo.processInfo.environment[key] }
        if let value { setenv(key, value, 1) } else { unsetenv(key) }
    }
    func bundle(helper source: String? = nil) throws -> String {
        let app = root + "/Kitestring.app", fm = FileManager.default
        try? fm.removeItem(atPath: app)
        try fm.createDirectory(atPath: app + "/Contents/Helpers", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: app + "/Contents/Resources/helper/zsh", withIntermediateDirectories: true)
        try fm.copyItem(atPath: source ?? helper, toPath: app + "/Contents/Helpers/vibe-host")
        try fm.copyItem(atPath: tmux, toPath: app + "/Contents/Helpers/tmux")
        try "#!/bin/zsh -l\n".write(toFile: app + "/Contents/Resources/helper/vibeterm-start.command", atomically: true, encoding: .utf8)
        _ = chmod(app + "/Contents/Resources/helper/vibeterm-start.command", 0o755)
        for name in InstallSource.zshFiles { try "# \(name)\n".write(toFile: app + "/Contents/Resources/helper/zsh/" + name, atomically: true, encoding: .utf8) }
        return app
    }

    func testDiskCleanupAfterCapacityDisappearsAndInvalidFolderSamples() throws {
        let paths = Paths(), now = Disk.clock, id = UUID().uuidString
        try Disk.save([Disk.Sample(at: now - 90000, free: 80, folders: ["one": -1]),
                       Disk.Sample(at: now - 80000, free: 70, folders: ["one": 4])], paths, "days")
        let samples = Disk.history(paths)
        XCTAssertNil(samples.first?.folders)
        XCTAssertEqual(samples.last?.folders?["one"], 4)
        let plan = Disk.Plan(id: id, at: now, total: 100, free: 0, items: [], folders: [], limited: true)
        XCTAssertTrue(Disk.valid(plan, at: now))
        try Disk.archive(.init(at: now, auto: false, freed: 10, before: 0, after: 10, items: [], job: id, partial: false), paths)
        set("HOME", root + "/missing")
        Disk.saveRemainder(plan, went: [:], paths: Paths())
        XCTAssertNil(Disk.read(Disk.Plan.self, paths, "plan"))
        let result = Disk.status(Paths())
        XCTAssertEqual(result["issue"] as? String, "unknown")
        XCTAssertEqual((result["log"] as? [[String: Any]])?.first?["freed"] as? Int, 10)
    }

    func testInstallFromBundleWritesTheCommandLineLayout() throws {
        let installer = Installer()
        XCTAssertEqual(installer.status().state, .none)
        let report = try installer.install(from: InstallSource.bundle(try bundle()))
        XCTAssertFalse(report.upgraded)
        XCTAssertEqual(report.installedVersion, KiteHelper.version)
        let share = home + "/.local/share/vibeterm"
        XCTAssertEqual(try String(contentsOfFile: share + "/.installed-by-vibeterm", encoding: .utf8), installMarkerText + "\n")
        XCTAssertEqual(try String(contentsOfFile: share + "/tmux.conf", encoding: .utf8), managedTmuxConfig)
        XCTAssertTrue(managedTmuxConfig.contains(tmuxConfigMarkerLine))
        XCTAssertEqual(try String(contentsOfFile: share + "/claude-hooks.json", encoding: .utf8), claudeHooksJSON(helper: share + "/bin/vibe-host"))
        // 0.11.1: bin/tmux → bin/tmux-<version>, the bundled bytes.
        XCTAssertTrue(try FileManager.default.destinationOfSymbolicLink(atPath: share + "/bin/tmux").hasPrefix("tmux-"))
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: Installer.realPath(share + "/bin/tmux"), andPath: Installer.realPath(tmux)))
        let status = installer.status()
        XCTAssertTrue(status.adoptable && status.hasBundledTmux)
    }

    func testOlderInstallIsAdoptedThenUpdatedAtomically() throws {
        // An older command-line install (0.10.x): marker, answering helper, managed config.
        let share = home + "/.local/share/vibeterm"
        try FileManager.default.createDirectory(atPath: share + "/bin", withIntermediateDirectories: true)
        try "#!/bin/sh\n[ \"$1\" = version ] && echo 0.10.12\n".write(toFile: share + "/bin/vibe-host", atomically: true, encoding: .utf8)
        _ = chmod(share + "/bin/vibe-host", 0o755)
        try (installMarkerText + "\n").write(toFile: share + "/.installed-by-vibeterm", atomically: true, encoding: .utf8)
        try managedTmuxConfig.write(toFile: share + "/tmux.conf", atomically: true, encoding: .utf8)
        // A phone paired with the old install.
        try "restrict,pty,command=\"\(share)/bin/vibe-host ssh-gate\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm:iphone\n"
            .write(toFile: home + "/.ssh/authorized_keys", atomically: true, encoding: .utf8)
        let installer = Installer()
        let before = installer.status()
        XCTAssertTrue(before.adoptable)
        XCTAssertEqual(before.version, "0.10.12")
        XCTAssertTrue(Installer.isOlder(before.version!, than: KiteHelper.version))
        var info = stat(); stat(share + "/bin/vibe-host", &info)
        let oldInode = info.st_ino
        let fd = open(share + "/bin/vibe-host", O_RDONLY)
        defer { close(fd) }
        let report = try installer.install(from: InstallSource.bundle(try bundle()))
        XCTAssertTrue(report.upgraded)
        XCTAssertEqual(report.previousVersion, "0.10.12")
        stat(share + "/bin/vibe-host", &info)
        XCTAssertNotEqual(info.st_ino, oldInode, "replaced by rename, not rewritten in place")
        var held = stat(); fstat(fd, &held)
        XCTAssertEqual(held.st_ino, oldInode, "a running copy keeps its file")
        XCTAssertEqual(installer.status().version, KiteHelper.version)
        XCTAssertEqual(KiteHelper.devices().count, 1, "the paired phone stays paired")
    }

    func testRepairFromTerminalExpiresPartialReceiptAndInvalidatesPendingPairing() throws {
        let installer = Installer(), fm = FileManager.default
        let source = try InstallSource.bundle(try bundle())
        _ = try installer.install(from: source)
        let before = try XCTUnwrap(installer.installationStamp)
        var state = HelperRemoval()
        XCTAssertTrue(state.check())
        state.checked([])
        _ = try XCTUnwrap(state.begin(busy: false))
        try fm.createDirectory(atPath: installer.appLoginItemMarker, withIntermediateDirectories: false)
        let partial = try installer.uninstall()
        XCTAssertFalse(partial.remaining.isEmpty)
        XCTAssertEqual(partial.previousInstallation, before)
        let helper = HelperRemoval.Helper(keysRemoved: partial.keysRemoved, remaining: partial.remaining,
                                          hadTerminalItem: false, installation: partial.previousInstallation)
        state.finish(.init(helper: helper, loginOff: true, dictationProblem: nil), error: nil)
        let interrupted = Installer().status()
        XCTAssertEqual(interrupted.state, .incomplete)
        XCTAssertEqual(interrupted.problemCode, "uninstall_incomplete")
        XCTAssertTrue(interrupted.repairable)
        XCTAssertNotNil(HelperText.status(interrupted))
        state.observe(installed: false, stamp: installer.installationStamp, login: .off)
        XCTAssertNotNil(state.receipt)
        try pairingEnvironment()
        XCTAssertThrowsError(try PairingSession(host: HostService(), address: "100.64.0.9", installation: before, startServer: true)) {
            XCTAssertEqual(hostErrorCode($0), "uninstall_incomplete")
            XCTAssertEqual(HelperText.error($0), HelperText.status(interrupted))
        }
        XCTAssertFalse(keys().contains("vibeterm:pairing"))
        try fm.removeItem(atPath: installer.appLoginItemMarker)
        _ = try installer.install(from: source)
        let after = try XCTUnwrap(installer.installationStamp)
        XCTAssertNotEqual(after, before)
        state.observe(installed: true, stamp: after, login: .off)
        XCTAssertNil(state.receipt)
        XCTAssertTrue(state.needsCheck)
        XCTAssertThrowsError(try PairingSession(host: HostService(), address: "100.64.0.9", installation: before, startServer: true)) {
            XCTAssertEqual(hostErrorCode($0), "install_busy")
            XCTAssertEqual(hostErrorDetail($0), "install_changed")
            XCTAssertNotEqual(HelperText.error($0), HelperText.error(HostError("install_busy", "busy")))
            if let err = $0 as? HostError {
                XCTAssertTrue(HostText.error(err, .zh).contains("变化"))
                XCTAssertTrue(HostText.error(err, .en).contains("changed"))
                XCTAssertTrue(HostText.error(err, .es).contains("cambió"))
            }
        }
        XCTAssertFalse(keys().contains("vibeterm:pairing"))
        XCTAssertFalse(fm.fileExists(atPath: root + "/s"))
    }

    func testUninstallRetryDoesNotNeedTmuxAndDoesNotTouchANewerInstallation() throws {
        let installer = Installer(), fm = FileManager.default, keys = home + "/.ssh/authorized_keys"
        _ = try installer.install(from: InstallSource.bundle(try bundle()))
        try fm.createDirectory(atPath: keys, withIntermediateDirectories: false)
        let report = try installer.uninstall(.init(forceKeepSessions: true))
        XCTAssertFalse(report.keysRemoved)
        XCTAssertTrue(report.remaining.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: installer.tmuxPath))
        set("VIBETERM_TMUX_BIN", "/usr/bin/false")
        XCTAssertFalse(try installer.retryAfterFileRemoval(revokeKeys: true))
        try fm.removeItem(atPath: keys)
        XCTAssertTrue(try installer.retryAfterFileRemoval(revokeKeys: true))
        _ = try installer.install(from: InstallSource.bundle(try bundle()))
        for revoke in [true, false] {
            XCTAssertThrowsError(try installer.retryAfterFileRemoval(revokeKeys: revoke))
            XCTAssertTrue(fm.isExecutableFile(atPath: installer.helperPath))
        }
        XCTAssertTrue(KiteHelper.localDictationDisconnected)
        try "invalid".write(toFile: root + "/state/dictation.json", atomically: true, encoding: .utf8)
        XCTAssertFalse(KiteHelper.localDictationDisconnected)
        try KiteHelper.useLocalDictation()
        XCTAssertFalse(KiteHelper.localDictationDisconnected)
        try KiteHelper.turnOffDictation()
        XCTAssertTrue(KiteHelper.localDictationDisconnected)
    }

    func testUninstallRevokesKeysKeepsState() throws {
        let installer = Installer()
        _ = try installer.install(from: InstallSource.bundle(try bundle()))
        try FileManager.default.createDirectory(atPath: root + "/state", withIntermediateDirectories: true)
        try "{}".write(toFile: root + "/state/marker.json", atomically: true, encoding: .utf8)
        let report = try installer.uninstall()
        XCTAssertTrue(report.keysRemoved)
        XCTAssertEqual(installer.status().state, .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.helperPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.tmuxPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/state/marker.json"))
    }

    func testPairingLibraryPayloadAndCancel() throws {
        let hostKey = root + "/hostkey.pub"
        try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@test\n".write(toFile: hostKey, atomically: true, encoding: .utf8)
        set("VIBETERM_PAIR_IP", "100.64.0.9"); set("VIBETERM_PAIR_SKIP_SSH_CHECK", "1"); set("VIBETERM_PAIR_HOSTKEY", hostKey)
        let session = try PairingSession(startServer: false)
        XCTAssertTrue(session.offer.link.hasPrefix("vibeterm://pair?"))
        XCTAssertEqual(session.offer.address, "100.64.0.9")
        XCTAssertEqual(session.poll(), .waiting)
        XCTAssertTrue(try String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8).contains("vibeterm:pairing"))
        XCTAssertThrowsError(try PairingSession(startServer: false)) { XCTAssertEqual(hostErrorCode($0), "pairing_busy") }
        session.cancel()
        XCTAssertEqual(session.poll(), .cancelled)
        XCTAssertFalse(try String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8).contains("vibeterm:pairing"))
    }

    // MARK: 0.11.1 — the App's own logic (App/Sources/Core), run without the UI

    /// An older command-line install (0.10.12): marker, answering helper, managed config, a phone.
    func olderInstall() throws -> String {
        let share = home + "/.local/share/vibeterm"
        try FileManager.default.createDirectory(atPath: share + "/bin", withIntermediateDirectories: true)
        try "#!/bin/sh\n[ \"$1\" = version ] && echo 0.10.12\n".write(toFile: share + "/bin/vibe-host", atomically: true, encoding: .utf8)
        _ = chmod(share + "/bin/vibe-host", 0o755)
        try (installMarkerText + "\n").write(toFile: share + "/.installed-by-vibeterm", atomically: true, encoding: .utf8)
        try managedTmuxConfig.write(toFile: share + "/tmux.conf", atomically: true, encoding: .utf8)
        try "restrict,pty,command=\"\(share)/bin/vibe-host ssh-gate\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMz vibeterm:iphone\n"
            .write(toFile: home + "/.ssh/authorized_keys", atomically: true, encoding: .utf8)
        return share
    }

    func testLaunchTakesOverAndUpdatesAnOlderInstall() throws {
        let share = try olderInstall()
        set("PATH", "/usr/bin:/bin")
        let config = try String(contentsOfFile: share + "/tmux.conf", encoding: .utf8)
        let report = HelperLaunch(options: .init(bundlePath: try bundle(), urlScheme: "kitestring")).run()
        XCTAssertEqual(report.statusBefore.version, "0.10.12")
        XCTAssertEqual(report.update?.previousVersion, "0.10.12")
        XCTAssertNil(report.updateError)
        XCTAssertTrue(report.started, String(describing: report.startError))
        XCTAssertEqual(Installer().status().version, KiteHelper.version)
        XCTAssertEqual(try String(contentsOfFile: share + "/tmux.conf", encoding: .utf8), config, "tmux.conf byte for byte")
        XCTAssertEqual(KiteHelper.devices().count, 1, "no re-pairing")
        XCTAssertEqual(PairScheme.current, "kitestring", "the build's scheme is recorded")
        XCTAssertTrue(KiteHelper.server().startedByApp)
        // A second launch: nothing to update, the running service is left alone.
        let pid = HostService().socketPeerPID()
        let again = HelperLaunch(options: .init(bundlePath: try bundle(), urlScheme: "kitestring")).run()
        XCTAssertNil(again.update)
        XCTAssertEqual(HostService().socketPeerPID(), pid, "service not restarted")
        try KiteHelper.stopServer()
    }

    func testServiceErrorsClearOnlyWithMatchingEvidence() {
        let stopped = ServerSummary(running: false, status: "stopped", tmuxVersion: nil, startedByApp: false)
        let running = ServerSummary(running: true, status: "running", tmuxVersion: nil, startedByApp: true)
        let now = Date(), before = now.addingTimeInterval(-10), later = now.addingTimeInterval(1)
        var notices = ServiceNotices()
        let err = HostError("tmux_failed", "x", detail: "timeout")
        let (kind, timeout) = ServiceNotices.describe(err, kind: .stop, stopRetained: true)
        XCTAssertEqual(kind, .stopPending)
        XCTAssertNotEqual(timeout, ServiceNotices.describe(err, kind: .stop, stopRetained: false).1)
        notices.finish(kind, error: timeout, at: now)
        notices.observe(running, sampledAt: later, stoppedAt: nil)
        XCTAssertNil(notices.message, "an explicit restart removed the stop marker")
        notices.finish(kind, error: timeout, at: now)
        notices.observe(running, sampledAt: now, stoppedAt: before)
        XCTAssertEqual(notices.message, timeout)
        notices.finish(.other, error: "revoke")
        XCTAssertEqual(notices.message, "revoke")
        notices.finish(.other, error: nil)
        notices.observe(stopped, sampledAt: now, stoppedAt: before)
        XCTAssertNil(notices.message)
        notices.finish(.start, error: "startup", at: now)
        notices.observe(stopped, sampledAt: later, stoppedAt: before)
        notices.observe(running, sampledAt: before, stoppedAt: nil)
        XCTAssertEqual(notices.message, "startup")
        notices.finish(.other, error: "update")
        XCTAssertEqual(notices.message, "update")
        notices.finish(.start, error: "manual", at: now)
        XCTAssertEqual(notices.message, "manual")
        notices.observe(running, sampledAt: later, stoppedAt: nil)
        XCTAssertEqual(notices.message, "update")
        notices.finish(.start, error: "retry", at: now)
        notices.observe(stopped, sampledAt: later, stoppedAt: later)
        XCTAssertEqual(notices.message, "update")
        notices.finish(.other, error: nil)
        XCTAssertNil(notices.message)
    }

    func testBinaryLookupDoesNotAdoptALaterProcessWithTheRecordedPID() throws {
        _ = try Installer().install(from: InstallSource.bundle(try bundle()))
        try KiteHelper.startServer()
        let state = ServiceStart.stateDirectory
        XCTAssertNotNil(ServerOriginRecord.runningTmux(state: state))
        let file = URL(fileURLWithPath: state + "/server-origin.json")
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        record["started_at"] = "2000-01-01T00:00:00Z"
        try JSONSerialization.data(withJSONObject: record).write(to: file, options: .atomic)
        XCTAssertNotNil(ServerOriginRecord.runningTmux(state: state), "the kernel identity survives a clock correction")
        XCTAssertTrue(KiteHelper.server().startedByApp)
        record["process_start"] = nil
        record["process_micro"] = nil
        try JSONSerialization.data(withJSONObject: record).write(to: file, options: .atomic)
        XCTAssertNil(ServerOriginRecord.runningTmux(state: state))
        XCTAssertTrue(ServerOriginRecord.runningBinaries(state: state).isEmpty)
    }

    func testInstallReportsTheCompletedInstallIfTheStartFails() throws {
        let blocked = root + "/not-a-folder"
        try Data().write(to: URL(fileURLWithPath: blocked))
        set("VIBETERM_TMUX_SOCKET", blocked + "/s")
        let (report, error) = HelperLaunch.installNow(bundlePath: try bundle(), urlScheme: "vibeterm")
        XCTAssertNotNil(report)
        XCTAssertNotNil(error)
        XCTAssertEqual(Installer().status().state, .managed)
    }

    func testStoppingNeedsACompleteLiveSessionList() throws {
        let server = ServerSummary(running: true, status: "running", tmuxVersion: nil, startedByApp: true)
        XCTAssertFalse(server.canStop(sessions: nil))
        XCTAssertTrue(server.canStop(sessions: []))
        XCTAssertFalse(ServerSummary(running: false, status: "timed_out", tmuxVersion: nil, startedByApp: false).canStop(sessions: []))
        func read(_ rows: [[String: Any]], running: Bool = true) throws -> [SessionSummary] {
            try KiteHelper.parsedSessions(["server": ["running": running], "sessions": rows])
        }
        XCTAssertThrowsError(try read([], running: false))
        XCTAssertThrowsError(try read([["id":"x","state":"running"]]))
        XCTAssertThrowsError(try read([["id":"x","number":1,"state":"other"]]))
        XCTAssertFalse(server.canStop(sessions: try read([["id":"x","number":1,"state":"running"]])))
    }

    func testLaunchAtLoginLeavesTheServiceToTheTerminalLoginItem() throws {
        set("PATH", "/usr/bin:/bin")
        let installer = Installer()
        _ = try installer.install(from: InstallSource.bundle(try bundle()))
        let share = home + "/.local/share/vibeterm"
        try (share + "/vibeterm-start.command\n").write(toFile: share + "/.login-item-installed", atomically: true, encoding: .utf8)
        var options = HelperLaunch.Options(bundlePath: try bundle(), urlScheme: "vibeterm", atLogin: true)
        let command = share + "/vibeterm-start.command"
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: command)
        XCTAssertFalse(HelperLaunch(options: options).terminalLoginItemPresent, "a marker cannot run a missing or non-executable file")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command)
        let deferred = HelperLaunch(options: options).run()
        XCTAssertTrue(deferred.deferred)
        XCTAssertFalse(KiteHelper.server().running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/state/config.json"), "the default scheme writes nothing")
        options.deferToTerminalLoginItem = false
        XCTAssertTrue(HelperLaunch(options: options).run().started, "configurable: off starts as before")
        options.deferToTerminalLoginItem = true; options.atLogin = false
        XCTAssertFalse(HelperLaunch(options: options).run().deferred, "a launch by the user starts the service")
        try KiteHelper.stopServer()
    }

    /// An owner's stop holds through App launches, updates and repairs; a phone's request, taken
    /// once, and an explicit start end it.
    func testAStoppedServiceStaysStoppedUntilSomeoneAsks() throws {
        _ = try olderInstall()
        set("PATH", "/usr/bin:/bin")
        let state = ServiceStart.stateDirectory
        XCTAssertTrue(state.hasPrefix(root) || state.hasPrefix(home), "a test's own state")
        try KiteHelper.stopServer()   // already stopped: still the owner's word
        XCTAssertTrue(ServiceStart.stoppedByOwner(state: state))
        let app = try bundle(), launch = HelperLaunch(options: .init(bundlePath: app, urlScheme: "kitestring"))
        let updated = launch.run()
        XCTAssertNotNil(updated.update)
        XCTAssertTrue(updated.keptStopped); XCTAssertFalse(updated.started); XCTAssertNil(updated.startError)
        XCTAssertTrue(launch.run().keptStopped)
        XCTAssertNil(HelperLaunch.installNow(bundlePath: app, urlScheme: "kitestring").1)
        XCTAssertFalse(KiteHelper.server().running)

        XCTAssertNil(HelperLaunch.takeServiceRequest(), "no request, nothing to do")
        let request = state + "/service-start-v1"
        try "1\n".write(toFile: request, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: request)
        XCTAssertNil(HelperLaunch.takeServiceRequest(), "an old one is dropped")
        try "1\n".write(toFile: request, atomically: true, encoding: .utf8)
        XCTAssertNotNil(HelperLaunch.takeServiceRequest())
        XCTAssertNil(HelperLaunch.takeServiceRequest(), "once")
        XCTAssertTrue(try KiteHelper.startServer(), "what the App does with it")
        XCTAssertTrue(KiteHelper.server().running)
        XCTAssertFalse(ServiceStart.stoppedByOwner(state: state))
        XCTAssertFalse(launch.run().keptStopped)
        try KiteHelper.stopServer()
    }

    func testLaunchLeavesABrokenInstallForRepair() throws {
        let share = try olderInstall()
        try "#!/bin/sh\nexit 1\n".write(toFile: share + "/bin/vibe-host", atomically: true, encoding: .utf8)
        let app = try bundle()
        let report = HelperLaunch(options: .init(bundlePath: app, urlScheme: "vibeterm")).run()
        XCTAssertEqual(report.statusBefore.state, .broken)
        XCTAssertTrue(report.statusBefore.repairable)
        XCTAssertNil(report.update)
        XCTAssertFalse(report.started)
        XCTAssertNotNil(HelperText.status(report.statusBefore))
        let (repaired, error) = HelperLaunch.installNow(bundlePath: app, urlScheme: "vibeterm")
        XCTAssertNil(error)
        XCTAssertNotNil(repaired)
        XCTAssertTrue(Installer().status().adoptable)
        try KiteHelper.stopServer()
    }

    func pairingEnvironment() throws {
        let hostKey = root + "/hostkey.pub"
        try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy root@test\n".write(toFile: hostKey, atomically: true, encoding: .utf8)
        set("VIBETERM_PAIR_IP", "100.64.0.9"); set("VIBETERM_PAIR_SKIP_SSH_CHECK", "1"); set("VIBETERM_PAIR_HOSTKEY", hostKey)
    }
    func keys() -> String { (try? String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8)) ?? "" }
    func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor func testPairingWindowClosedWhileStartingVoidsTheCode() throws {
        try pairingEnvironment()
        let model = PairingModel(factory: { usleep(400_000); return try PairingSession(startServer: false) })
        model.begin()
        XCTAssertFalse(PairingModel.reserveRemoval())
        model.cancel()            // the window closes before the session exists
        XCTAssertFalse(PairingModel.reserveRemoval())
        spin(1.2)
        XCTAssertTrue(PairingModel.reserveRemoval())
        PairingModel.endRemoval()
        XCTAssertFalse(keys().contains("vibeterm:pairing"), "a late session must be voided")
        XCTAssertNil(model.session)
        let next = try PairingSession(startServer: false)   // the pairing lock is free again
        next.cancel()
    }

    @MainActor func testPairingIsVoidedWhenTheAppQuits() throws {
        try pairingEnvironment()
        let model = PairingModel(factory: { try PairingSession(startServer: false) })
        model.begin()
        spin(0.6)
        guard case .waiting = model.phase else { return XCTFail("not waiting: \(model.phase)") }
        XCTAssertTrue(keys().contains("vibeterm:pairing"))
        XCTAssertFalse(PairingModel.reserveRemoval())
        PairingModel.voidAll()
        XCTAssertTrue(PairingModel.reserveRemoval())
        PairingModel.endRemoval()
        guard case .cancelled = model.phase else { return XCTFail("not cancelled: \(model.phase)") }
        XCTAssertFalse(keys().contains("vibeterm:pairing"))
        // A failure carries its reason (the window offers the matching button).
        set("VIBETERM_PAIR_SKIP_SSH_CHECK", nil); set("VIBETERM_PAIR_IP", nil)
        let failing = PairingModel(factory: { throw makeRemoteLoginError() })
        failing.begin()
        spin(0.3)
        guard case .failed(.remoteLogin(.notAllowed)) = failing.phase else { return XCTFail("\(failing.phase)") }
    }

    final class FakeLoginItem: LoginItemService {
        var status: SMAppService.Status = .notRegistered
        var failRegister = false
        var opened = 0
        func register() throws {
            if failRegister { throw NSError(domain: "SMAppServiceErrorDomain", code: 1) }
            status = .requiresApproval
        }
        func unregister() throws { status = .notRegistered }
        func openSettings() { opened += 1 }
    }

    func testPowerKeepsMissingValuesUnknown() {
        let healthy = PowerObservation(" sleep 0 (sleep prevented by user)\n womp 1\n autorestart 1\n displaysleep 5")
        XCTAssertFalse(healthy.risk)
        XCTAssertEqual(healthy.sleep, 0)
        XCTAssertEqual(healthy.wake, 1)
        XCTAssertEqual(healthy.restart, 1)
        XCTAssertTrue(PowerObservation("sleep 0\nautorestart 0").risk)
        XCTAssertTrue(PowerObservation("sleep 5").risk)
        let unknown = PowerObservation("displaysleep 3\nautorestart 7\nwomp 1\nwomp 0")
        XCTAssertNil(unknown.restart)
        XCTAssertNil(unknown.sleep)
        XCTAssertNil(unknown.wake)
    }

    func testRemoteLoginNeedsCurrentUserEvidence() {
        func result(_ code: Int32, _ out: String = "") -> CommandResult { .init(code: code, out: out, err: "") }
        func status(_ member: CommandResult?) -> RemoteLoginStatus {
            HostService.remoteLoginStatus(loaded: result(0), member: member, port: nil)
        }
        XCTAssertEqual(status(result(0, "yes local is a member of com.apple.access_ssh")), .on)
        XCTAssertEqual(status(result(64, "Group not found.")), .on)
        XCTAssertEqual(status(result(67, "no local is NOT a member")), .notAllowed)
        XCTAssertEqual(status(result(124)), .unconfirmed)
        XCTAssertEqual(status(nil), .unconfirmed)
        XCTAssertEqual(HostService.remoteLoginStatus(loaded: result(113), member: nil, port: result(0)), .portInUse)
        XCTAssertEqual(HostService.remoteLoginStatus(loaded: result(113), member: nil, port: result(1)), .off)
        XCTAssertEqual(HostService.remoteLoginStatus(loaded: result(124), member: nil, port: result(0)), .unconfirmed)
    }

    func testPairingReportsUnconfirmedWithoutClaimingRemoteLoginIsOff() {
        let error = RemoteLoginStatus.unconfirmed.pairingError
        XCTAssertEqual(error.detail, "unconfirmed")
        for (lang, clue) in [(HostLanguage.zh, "无法确认"), (.en, "could not verify"), (.es, "no se pudo comprobar")] {
            let message = HostText.error(error, lang)
            XCTAssertTrue(message.contains(clue))
            XCTAssertFalse(message.contains("unconfirmed"))
            XCTAssertNotEqual(message, HostText.error(RemoteLoginStatus.off.pairingError, lang))
        }
    }

    func testDelegationNeedsEvidenceOfALoginItem() {
        let check = LoginHealth.delegation
        XCTAssertEqual(check(true, nil, false), .delegated)
        XCTAssertEqual(check(false, 0, true), .invalid)
        XCTAssertEqual(check(nil, 0, false), .noAppRecord)
        XCTAssertEqual(check(nil, 0, true), .delegated)
        XCTAssertNil(check(nil, 1, false))
        XCTAssertEqual(check(nil, 124, false), .unknown)
        XCTAssertEqual(check(nil, nil, false), .unknown)
        for state in LoginHealth.State.allCases {
            let info = [LoginHealth.State.active, .checking, .delegated, .pending].contains(state)
            XCTAssertEqual(state.severity, info ? "info" : "warn", state.rawValue)
        }
    }

    func testLoginFileAndLaunchdChecksAreSeparate() throws {
        let path = LoginHealth.script(home), job = LoginHealth.plist(home)
        XCTAssertEqual(LoginHealth.inspect(home), .absent)
        for file in [path, job] {
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        }
        let args = ["/bin/zsh", path]
        var plist: [String: Any] = ["Label":LoginHealth.label, "ProgramArguments":args,
                                   "RunAtLoad": true, "LimitLoadToSessionType":"Aqua"]
        func write() throws {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: URL(fileURLWithPath: job))
        }
        try write()
        XCTAssertEqual(LoginHealth.inspect(home), .invalid)
        try "#!/bin/zsh\n# Kitestring login check v2.\n".write(toFile: path, atomically: true, encoding: .utf8)
        _ = chmod(path, 0o700)
        XCTAssertEqual(LoginHealth.arguments(home), args)
        XCTAssertEqual(LoginHealth.inspect(home), .unknown, "an alternate home is not the logged-in account")
        let output = "state = not running\npath = \(job)\nprogram = /bin/zsh\narguments = {\n/bin/zsh\n\(path)\n}\nstate = active\nproperties = runatload | inferred program\nlast exit code = 0\n"
        func state(_ text: String, _ rc: Int32 = 0, _ err: String = "") -> LoginHealth.State {
            LoginHealth.registration(home: home, args: args, result: CommandResult(code: rc, out: text, err: err))
        }
        XCTAssertEqual(state(output), .active)
        XCTAssertEqual(state(output + "last terminating signal = 9\n"), .failed)
        XCTAssertEqual(state(output.replacingOccurrences(of: "code = 0", with: "code = 1")), .failed)
        XCTAssertEqual(state(output.replacingOccurrences(of: "not running", with: "running")), .checking)
        XCTAssertEqual(state(output.replacingOccurrences(of: "runatload", with: "other")), .unknown)
        XCTAssertEqual(state(output.replacingOccurrences(of: path, with: "/other")), .unknown)
        XCTAssertEqual(state("", 113, "Could not find service"), .unknown)
        let missing = CommandResult(code: 113, out: "", err: "Could not find service")
        XCTAssertEqual(LoginHealth.registration(home: home, args: args, result: missing, installed: 200, boot: 100), .pending)
        XCTAssertEqual(LoginHealth.registration(home: home, args: args, result: missing, installed: 100, boot: 200), .unloaded)
        XCTAssertEqual(state(output.replacingOccurrences(of: "code = 0", with: "code = 78: EX_CONFIG")), .failed)
        let key = "\"" + LoginHealth.label + "\" => "
        XCTAssertNil(LoginHealth.blockedByOverride(key + "enabled"))
        XCTAssertEqual(LoginHealth.blockedByOverride(key + "disabled"), .disabled)
        XCTAssertEqual(LoginHealth.blockedByOverride(key + "other"), .unknown)
        XCTAssertEqual(state("", 124), .unknown)
        plist["KeepAlive"] = true
        try write()
        XCTAssertEqual(LoginHealth.inspect(home), .invalid)
    }

    func testLoginItemFollowsTheSystemStatus() throws {
        let marker = home + "/.local/share/vibeterm/.login-item-app"
        try FileManager.default.createDirectory(atPath: (marker as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fake = FakeLoginItem()
        let controller = LoginItemController(service: fake, marker: marker, bundlePath: "/Applications/Kitestring.app")
        // Waiting for approval: not on yet, the marker does not claim it is.
        var (state, message) = controller.set(true)
        XCTAssertEqual(state, .needsApproval); XCTAssertNotNil(message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        // Approved in System Settings.
        fake.status = .enabled
        XCTAssertEqual(controller.sync(), .on)
        XCTAssertEqual(try String(contentsOfFile: marker, encoding: .utf8), "/Applications/Kitestring.app\n")
        // Switched off in System Settings: the marker goes at the next refresh (doctor stops claiming it).
        fake.status = .notRegistered
        XCTAssertEqual(controller.sync(), .off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        fake.status = .notFound
        XCTAssertEqual(controller.sync(), .off)
        fake.failRegister = true
        (state, message) = controller.set(true)
        XCTAssertEqual(state, .off); XCTAssertNotNil(message)
        XCTAssertFalse(message!.contains("Error Domain"), "no raw error text")
        (state, _) = controller.set(false)
        XCTAssertEqual(state, .off)
    }

    func testRefreshSchedulerMergesRequestsAndSlowsDownWhenTheMenuIsClosed() {
        var s = RefreshScheduler()
        XCTAssertTrue(s.request())
        XCTAssertFalse(s.request()); XCTAssertFalse(s.request())   // merged
        XCTAssertTrue(s.finished(), "one follow-up")
        XCTAssertFalse(s.finished(), "done")
        XCTAssertTrue(s.request())
        XCTAssertGreaterThanOrEqual(RefreshScheduler.interval(menuOpen: false), 30)
        XCTAssertLessThanOrEqual(RefreshScheduler.interval(menuOpen: true), 5)
    }

    /// D1 应修 15: child processes one refresh starts, before (0.11.0's sequence: `version` twice,
    /// probe + PID through tmux, list) and after (cached version, PID from the socket). Printed for
    /// tests/evidence; per minute = per refresh × refreshes per minute.
    func testRefreshSpawnCount() throws {
        set("PATH", "/usr/bin:/bin")
        let app = try bundle()
        _ = try Installer().install(from: InstallSource.bundle(app))
        try KiteHelper.startServer()
        let source = try InstallSource.bundle(app)
        func count(_ body: () throws -> Void) rethrows -> Int { let before = SpawnCounter.count; try body(); return SpawnCounter.count - before }
        Installer.versionCacheEnabled = false
        defer { Installer.versionCacheEnabled = true }
        let legacy = try count {
            let installer = Installer()
            _ = Installer.versionProbe(of: installer.helperPath)   // 0.11.0 checkOwnership asked too
            _ = installer.status()
            _ = HostService().probeServer(); _ = HostService().serverPID()
            _ = try KiteHelper.sessions(); _ = KiteHelper.devices()
        }
        Installer.versionCacheEnabled = true
        _ = Installer().status(source: source)   // the first read fills the cache
        let current = try count {
            _ = Installer().status(source: source)
            _ = KiteHelper.server()
            _ = try KiteHelper.sessions(); _ = KiteHelper.devices()
        }
        let legacyPerMinute = Double(legacy) * 60 / 5
        let closedPerMinute = Double(current) * 60 / RefreshScheduler.interval(menuOpen: false)
        let openPerMinute = Double(current) * 60 / RefreshScheduler.interval(menuOpen: true)
        print("SPAWN refresh before=\(legacy)/refresh → \(legacyPerMinute)/min (every 5 s); after=\(current)/refresh → \(closedPerMinute)/min menu closed, \(openPerMinute)/min menu open")
        let wizard = count { _ = PairingSession.remoteLogin() }
        print("SPAWN wizard remote-login check=\(wizard)/round (+ tailscale ip), every 5 s")
        XCTAssertLessThan(current, legacy)
        XCTAssertLessThan(closedPerMinute, legacyPerMinute / 5)
        try KiteHelper.stopServer()
    }

    func testConcurrentInstallsFromTheAppAndTheTerminalSerialize() throws {
        let app = try bundle()
        let group = DispatchGroup()
        var errors: [Error] = []
        let lock = NSLock()
        for _ in 0..<3 {
            group.enter()
            DispatchQueue.global().async {
                do { _ = try Installer().install(from: InstallSource.bundle(app)) } catch { lock.lock(); errors.append(error); lock.unlock() }
                group.leave()
            }
        }
        group.wait()
        XCTAssertTrue(errors.isEmpty, "\(errors)")
        XCTAssertTrue(Installer().status().adoptable)
    }

    func testInstallLocationAndFolderTick() throws {
        XCTAssertEqual(InstallLocation.of("/Applications/Kitestring.app"), .applications)
        XCTAssertEqual(InstallLocation.of("/Users/x/Applications/Kitestring.app", home: "/Users/x"), .applications)
        XCTAssertEqual(InstallLocation.of("/Volumes/Kitestring/Kitestring.app"), .diskImage)
        XCTAssertEqual(InstallLocation.of("/private/var/folders/ab/T/AppTranslocation/1234/d/Kitestring.app"), .translocated)
        XCTAssertEqual(InstallLocation.of("/Users/x/Downloads/Kitestring.app", home: "/Users/x"), .elsewhere)
        let defaults = UserDefaults(suiteName: "kite-test-\(getpid())")!
        FolderAccess.store(true, defaults, requirement: "identifier a")
        XCTAssertTrue(FolderAccess.storedDone(defaults, requirement: "identifier a"))
        XCTAssertFalse(FolderAccess.storedDone(defaults, requirement: "identifier b"), "another signature: start again")
        XCTAssertFalse(FolderAccess.storedDone(defaults, requirement: "identifier a"), "and the tick is gone")
        defaults.removePersistentDomain(forName: "kite-test-\(getpid())")
    }

    func testHelperTextNeverShowsTheHelpersOwnMessage() throws {
        // A foreign file: the App's wording with the path as ~, not the helper's Chinese message.
        try FileManager.default.createDirectory(atPath: home + "/.local/share/vibeterm", withIntermediateDirectories: true)
        try "set -g mouse on\n".write(toFile: home + "/.local/share/vibeterm/tmux.conf", atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try Installer().install(from: InstallSource.bundle(try bundle()))) { error in
            XCTAssertEqual(hostErrorCode(error), "foreign_file")
            let text = HelperText.error(error)
            XCTAssertFalse(text.contains("拒绝覆盖"), text)
            XCTAssertFalse(text.contains("vibeterm doctor"), text)
        }
        let status = Installer().status()
        XCTAssertEqual(status.state, .foreign)
        XCTAssertEqual(status.problemPath, home + "/.local/share/vibeterm/tmux.conf")
        XCTAssertNotNil(HelperText.status(status))
    }

    func testAboutLinksFollowTheAppsLanguage() throws {
        XCTAssertEqual(AboutLinks.site("https://example.com/privacy", language: .es)?.absoluteString, "https://example.com/privacy#es")
        XCTAssertEqual(AboutLinks.site(" https://example.com/ ", language: .zh)?.absoluteString, "https://example.com/#zh")
        XCTAssertEqual(AboutLinks.site("https://example.com/#top", language: .en)?.absoluteString, "https://example.com/#top")
        XCTAssertNil(AboutLinks.site(""))
        // The notices: the explanatory parts in one language, the licence texts once, untouched.
        let notices = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../THIRD_PARTY_NOTICES.md").standardizedFileURL
        let text = try String(contentsOf: notices, encoding: .utf8)
        for language in [HostLanguage.en, .es] {
            let shown = AboutLinks.notices(text, language: language)
            XCTAssertNil(shown.range(of: "\\p{Han}", options: .regularExpression), "\(language): no Chinese")
            XCTAssertFalse(shown.contains("<!--"), "\(language): no markers")
            XCTAssertTrue(shown.contains("Apache License") && shown.contains("Copyright (c) 2007 Nicholas Marriott"))
        }
        XCTAssertTrue(AboutLinks.notices(text, language: .es).contains("Componentes incluidos"))
        XCTAssertTrue(AboutLinks.notices(text, language: .zh).contains("随包组件"))
        XCTAssertEqual(AboutLinks.notices("a\n<!-- lang:en -->\nE\n<!-- /lang -->\n<!-- lang:es -->\nS\n<!-- /lang -->\nb", language: .es), "a\nS\nb")
    }

    func testBundledTmuxComesFirstAfterTheRunningServer() throws {
        _ = try Installer().install(from: InstallSource.bundle(try bundle()))
        set("PATH", "/usr/bin:/bin")
        try KiteHelper.startServer()
        let server = KiteHelper.server()
        XCTAssertTrue(server.running)
        XCTAssertTrue(server.startedByApp)
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root + "/state/server-origin.json"))) as? [String: Any]
        // The versioned file behind bin/tmux (a later install switches the link, not this file).
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: home + "/.local/share/vibeterm/bin/tmux")
        XCTAssertEqual(record?["tmux_path"] as? String, home + "/.local/share/vibeterm/bin/" + link)
        XCTAssertEqual(record?["launcher"] as? String, "app")
        try KiteHelper.stopServer()
    }

    /// Build 109 (M6a, Astra r1): 登录时启动 is turned on by itself only on a genuinely new install,
    /// never after the person touched it, never over an existing login item in any state.
    func testLoginItemDefaultsOnForAGenuinelyNewInstallOnly() throws {
        XCTAssertTrue(LoginItemDefault.shouldTurnOn(freshInstall: true, userSet: false, status: .notRegistered, location: .applications))
        XCTAssertFalse(LoginItemDefault.shouldTurnOn(freshInstall: false, userSet: false, status: .notRegistered, location: .applications), "an earlier install")
        XCTAssertFalse(LoginItemDefault.shouldTurnOn(freshInstall: true, userSet: true, status: .notRegistered, location: .applications), "the person chose")
        for status in [SMAppService.Status.enabled, .requiresApproval, .notFound] {
            XCTAssertFalse(LoginItemDefault.shouldTurnOn(freshInstall: true, userSet: false, status: status, location: .applications), "\(status)")
        }
        for place in [InstallLocation.diskImage, .translocated, .elsewhere] {
            XCTAssertFalse(LoginItemDefault.shouldTurnOn(freshInstall: true, userSet: false, status: .notRegistered, location: place), "\(place)")
        }
        // Fresh = no file an earlier install leaves (Astra r2: folders a launch creates do not count).
        var template = Array("/tmp/kite-fresh.XXXXXX".utf8CString)
        let home = String(cString: mkdtemp(&template)!)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let state = home + "/.local/state/vibeterm", share = home + "/.local/share/vibeterm"
        let suite = "kite-fresh-test-\(getpid())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // A first launch: desktop init runs first and creates the state folder, a helper folder
        // appears too; the verdict is still "fresh", and it is kept once taken.
        _ = DesktopHosting(stateDirectory: state)
        try FileManager.default.createDirectory(atPath: state + "/desktop", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: share, withIntermediateDirectories: true)
        XCTAssertTrue(LoginItemDefault.recordFirstLaunch(defaults, home: home, stateDir: state), "clean HOME after desktop init")
        FileManager.default.createFile(atPath: share + "/.installed-by-vibeterm", contents: Data())
        XCTAssertTrue(LoginItemDefault.recordFirstLaunch(defaults, home: home, stateDir: state), "the install this launch made does not change it")
        // A HOME with an earlier install: each trace alone makes it an upgrade.
        XCTAssertFalse(LoginItemDefault.freshInstall(home: home, stateDir: state), "install marker")
        try FileManager.default.removeItem(atPath: share + "/.installed-by-vibeterm")
        let other = try XCTUnwrap(UserDefaults(suiteName: suite + "-2"))
        defer { other.removePersistentDomain(forName: suite + "-2") }
        FileManager.default.createFile(atPath: share + "/.app-bundle.json", contents: Data("{}".utf8))
        XCTAssertFalse(LoginItemDefault.recordFirstLaunch(other, home: home, stateDir: state), "an earlier App launch's record")
        try FileManager.default.removeItem(atPath: share + "/.app-bundle.json")
        FileManager.default.createFile(atPath: state + "/devices.json", contents: Data("[]".utf8))
        XCTAssertFalse(LoginItemDefault.freshInstall(home: home, stateDir: state), "paired devices")
        try FileManager.default.removeItem(atPath: state + "/devices.json")
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        try "ssh-ed25519 AAAA vibeterm:phone\n".write(toFile: home + "/.ssh/authorized_keys", atomically: true, encoding: .utf8)
        XCTAssertFalse(LoginItemDefault.freshInstall(home: home, stateDir: state), "a paired phone's key")
        try FileManager.default.removeItem(atPath: home + "/.ssh/authorized_keys")
        XCTAssertTrue(LoginItemDefault.freshInstall(home: home, stateDir: state), "folders alone are not an install")
    }
}

/// A remote_login error as the helper throws it (detail: the reason).
func makeRemoteLoginError() -> Error { HostError("remote_login", "x", detail: RemoteLoginStatus.notAllowed.rawValue) }
