import Foundation
@testable import VibeHostCore
import XCTest

/// Build 80: installing a downloaded App update when the App is idle, the quiet relaunch, the
/// phone's request merge, the install-lock probe and the App record `app_update` reads.
final class UpdateInstallGateTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testNothingWaitingNeverInstalls() {
        var gate = UpdateInstallGate()
        XCTAssertEqual(gate.decide(.idle, at: t0), .nothing)
        XCTAssertFalse(gate.waiting)
    }

    func testIdleAppInstallsAtOnce() {
        var gate = UpdateInstallGate()
        gate.updateReady()
        XCTAssertEqual(gate.decide(.idle, at: t0), .install)
    }

    func testEveryBlockerWaitsAndRestartsTheQuietPeriod() {
        let cases: [(UpdateInstallGate.Activity, UpdateInstallGate.Blocker)] = [
            (.init(windowOpen: true), .window), (.init(menuOpen: true), .menu), (.init(appBusy: true), .busy),
            (.init(dictationBusy: true), .dictation), (.init(installLocked: true), .install),
            (.init(windowOpen: true, menuOpen: true, installLocked: true), .window),
        ]
        for (activity, blocker) in cases {
            var gate = UpdateInstallGate()
            gate.updateReady()
            XCTAssertEqual(gate.decide(activity, at: t0), .wait(blocker), "\(activity)")
            XCTAssertEqual(gate.lastActive, t0)
            // The first look that finds it idle starts the quiet period (when the blocker cleared
            // between the two looks is unknown).
            let cleared = t0 + UpdateInstallGate.retryInterval
            XCTAssertEqual(gate.decide(.idle, at: cleared), .wait(.quiet))
            XCTAssertEqual(gate.lastActive, cleared)
            XCTAssertEqual(gate.decide(.idle, at: cleared + UpdateInstallGate.quietPeriod - 1), .wait(.quiet))
            XCTAssertEqual(gate.decide(.idle, at: cleared + UpdateInstallGate.quietPeriod), .install)
        }
    }

    func testAbandonedUpdateStopsWaiting() {
        var gate = UpdateInstallGate()
        gate.updateReady()
        XCTAssertEqual(gate.decide(.init(menuOpen: true), at: t0), .wait(.menu))
        gate.updateAbandoned()
        XCTAssertFalse(gate.waiting)
        XCTAssertEqual(gate.decide(.idle, at: t0 + 600), .nothing)
        // The next download is installed on its own merits.
        gate.updateReady()
        XCTAssertEqual(gate.decide(.idle, at: t0 + 700), .install)
    }

    func testActivityNoticedBetweenLooksDelaysTheInstall() {
        var gate = UpdateInstallGate()
        gate.noteActivity(at: t0)            // a window closed just before the update was ready
        gate.updateReady()
        XCTAssertEqual(gate.decide(.idle, at: t0 + 10), .wait(.quiet))
        gate.noteActivity(at: t0 + 50)       // the menu was opened and closed
        XCTAssertEqual(gate.decide(.idle, at: t0 + 70), .wait(.quiet))
        XCTAssertEqual(gate.decide(.idle, at: t0 + 111), .install)
    }

    func testInstallIsRetriedOnlyWhenTheAppIsStillRunningLongAfter() {
        var gate = UpdateInstallGate()
        gate.updateReady()
        XCTAssertEqual(gate.decide(.idle, at: t0), .install)
        XCTAssertEqual(gate.decide(.idle, at: t0 + 60), .wait(.quiet), "the quit is under way")
        XCTAssertEqual(gate.decide(.idle, at: t0 + UpdateInstallGate.reinstallAfter), .install, "the quit was cancelled: again")
        // A new download starts over.
        gate.updateReady()
        XCTAssertNil(gate.installedAt)
    }

    func testPhoneRequestsCloseTogetherAreMerged() {
        var gate = UpdateInstallGate()
        XCTAssertTrue(gate.acceptRequest(at: t0))
        XCTAssertFalse(gate.acceptRequest(at: t0), "the Darwin and the distributed notification of one request")
        XCTAssertFalse(gate.acceptRequest(at: t0 + UpdateInstallGate.requestInterval - 1))
        XCTAssertTrue(gate.acceptRequest(at: t0 + UpdateInstallGate.requestInterval))
        XCTAssertTrue(gate.acceptRequest(at: t0 - 3600), "a clock set back does not block requests")
        XCTAssertLessThanOrEqual(UpdateInstallGate.retryInterval, 180)
        XCTAssertGreaterThanOrEqual(UpdateInstallGate.quietPeriod, 30)
    }

    final class MemoryStore: QuietRelaunchStore {
        var values: [String: Any] = [:]
        func object(forKey key: String) -> Any? { values[key] }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
        func removeObject(forKey key: String) { values[key] = nil }
    }

    func testQuietRelaunchMarkIsReadOnceAndExpires() throws {
        let defaults = MemoryStore()
        XCTAssertFalse(QuietRelaunch.consume(defaults, at: t0), "no mark")
        QuietRelaunch.mark(defaults, at: t0)
        XCTAssertTrue(QuietRelaunch.consume(defaults, at: t0 + 20))
        XCTAssertFalse(QuietRelaunch.consume(defaults, at: t0 + 21), "read once")
        QuietRelaunch.mark(defaults, at: t0)
        XCTAssertFalse(QuietRelaunch.consume(defaults, at: t0 + QuietRelaunch.maxAge), "too old: a normal launch")
        XCTAssertNil(defaults.object(forKey: QuietRelaunch.key), "an old mark is cleared too")
        QuietRelaunch.mark(defaults, at: t0 + 600)
        XCTAssertFalse(QuietRelaunch.consume(defaults, at: t0), "a mark from the future is not trusted")
    }
}

extension KitestringMacTests {
    func testInstallLockProbe() throws {
        let installer = Installer()
        XCTAssertFalse(installer.installLockHeld, "no lock file yet")
        try installer.withInstallLock {
            XCTAssertTrue(Installer().installLockHeld, "held by an install")
        }
        XCTAssertFalse(installer.installLockHeld, "released")
    }

    /// `app_update` reads which App manages the helper: written by the App's install and by its
    /// launch (also for an adopted install), never a disk image or translocated path; uninstall
    /// removes it.
    func testTheAppRecordsItselfForAppUpdate() throws {
        let app = try bundle()
        try FileManager.default.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "sh.kitestring.tests.app", "CFBundleExecutable": "Kitestring"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
        let installer = Installer()
        _ = try installer.install(from: InstallSource.bundle(app))
        let want = AppRecord(path: URL(fileURLWithPath: app).standardizedFileURL.path, bundleID: "sh.kitestring.tests.app", executable: "Kitestring")
        XCTAssertEqual(installer.appRecord, want)
        // Removed (e.g. a helper 0.16.6 install): the next launch writes it again.
        try FileManager.default.removeItem(atPath: installer.appRecordPath)
        _ = HelperLaunch(options: .init(bundlePath: app, urlScheme: "kitestring")).run()
        XCTAssertEqual(installer.appRecord, want)
        try? KiteHelper.stopServer()
        // Not a path that goes away.
        installer.recordApp(bundle: "/Volumes/Kitestring/Kitestring.app")
        installer.recordApp(bundle: "/private/var/folders/x/AppTranslocation/1234/d/Kitestring.app")
        XCTAssertEqual(installer.appRecord, want)
        _ = try Installer().uninstall(.init(keepKeys: false, forceKeepSessions: true))
        XCTAssertNil(installer.appRecord)
    }
}
