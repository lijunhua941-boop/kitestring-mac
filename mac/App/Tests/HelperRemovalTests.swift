import Foundation
import ServiceManagement
import XCTest

final class HelperRemovalTests: XCTestCase {
    private enum Failure: Error { case blocked }
    private let clean = HelperRemoval.Helper(keysRemoved: true, remaining: [], hadTerminalItem: false)

    func testInspectionAndConsentAreSharedAndSingleUse() throws {
        var state = HelperRemoval()
        XCTAssertFalse(state.canRemove)
        XCTAssertTrue(state.check())
        XCTAssertFalse(state.check())
        state.checked([], error: "unavailable")
        XCTAssertEqual(state.error, "unavailable")
        XCTAssertFalse(state.canRemove)
        XCTAssertTrue(state.needsCheck)
        XCTAssertTrue(state.check())
        state.checked(["01 Test", "02 Test"])
        XCTAssertNil(state.begin(busy: false))
        state.keepSessions = true
        XCTAssertNil(state.begin(busy: true))
        let request = try XCTUnwrap(state.begin(busy: false))
        XCTAssertTrue(request.keepSessions)
        XCTAssertFalse(state.check())
        XCTAssertNil(state.begin(busy: false))
        XCTAssertThrowsError(try request.execute(uninstall: { _ in throw Failure.blocked }, retryAfterRemoval: { _ in XCTFail(); return false }, stopDictation: {
            XCTFail("must not change settings when refused"); return nil
        }, stopLogin: { XCTFail("must not change settings when refused"); return true }))
        state.finish(nil, error: "refused")
        XCTAssertFalse(state.done)
        XCTAssertTrue(state.needsCheck)
        XCTAssertFalse(state.keepSessions)
        XCTAssertFalse(state.canRemove)
        XCTAssertTrue(state.check())
        state.checked([])
        state.keepSessions = true
        XCTAssertFalse(try XCTUnwrap(state.begin(busy: false)).keepSessions)
    }

    func testFailedCleanupKeepsRetryAndHidesCompletion() throws {
        for helper in [HelperRemoval.Helper(keysRemoved: true, remaining: ["/left"], hadTerminalItem: true),
                       HelperRemoval.Helper(keysRemoved: false, remaining: ["/left"], hadTerminalItem: true)] {
            var state = HelperRemoval()
            XCTAssertTrue(state.check())
            state.checked([])
            let first = try XCTUnwrap(state.begin(busy: false))
            let partial = try first.execute(uninstall: { _ in helper }, retryAfterRemoval: { _ in XCTFail(); return false }, stopDictation: { nil }, stopLogin: { true })
            state.finish(partial, error: nil)
            XCTAssertFalse(state.done)
            XCTAssertEqual(state.receipt?.helper, helper)
            XCTAssertTrue(state.needsCheck)
            XCTAssertFalse(state.canRemove)
            XCTAssertTrue(state.check())
            state.checked(["new session"])
            XCTAssertNil(state.begin(busy: false))
            state.keepSessions = true
            let retry = try XCTUnwrap(state.begin(busy: false))
            let result = try retry.execute(uninstall: { keep in XCTAssertTrue(keep); return clean },
                                           retryAfterRemoval: { _ in XCTFail(); return false },
                                           stopDictation: { nil }, stopLogin: { true })
            state.finish(result, error: nil)
            XCTAssertTrue(state.done)
            XCTAssertTrue(result.helper.hadTerminalItem)
            XCTAssertFalse(state.canRemove)
            XCTAssertFalse(state.check())
        }
    }

    func testLoginAndDictationFailuresNeverRepeatCompletedHelperWork() throws {
        var state = HelperRemoval()
        XCTAssertTrue(state.check())
        state.checked([])
        var attempts = 0
        for (dictation, login) in [("in use", true), (nil, false), (nil, true)] as [(String?, Bool)] {
            let request = try XCTUnwrap(state.begin(busy: false))
            let result = try request.execute(uninstall: { _ in attempts += 1; return clean },
                                             retryAfterRemoval: { revoke in XCTAssertFalse(revoke); return true },
                                             stopDictation: { dictation }, stopLogin: { login })
            state.finish(result, error: nil)
            XCTAssertEqual(result.dictationProblem, dictation)
            XCTAssertEqual(result.loginOff, login)
            XCTAssertEqual(state.done, dictation == nil && login)
            XCTAssertFalse(state.needsCheck)
            XCTAssertTrue(state.filesGone)
        }
        XCTAssertEqual(attempts, 1)
    }

    func testKeysOnlyRetryRequiresNoTmuxAndNoSecondUninstall() throws {
        var state = HelperRemoval()
        XCTAssertTrue(state.check())
        state.checked(["keep this"])
        state.keepSessions = true
        let request = try XCTUnwrap(state.begin(busy: false))
        let first = try request.execute(uninstall: { keep in
            XCTAssertTrue(keep)
            return .init(keysRemoved: false, remaining: [], hadTerminalItem: true)
        }, retryAfterRemoval: { _ in XCTFail(); return false }, stopDictation: { nil }, stopLogin: { true })
        state.finish(first, error: nil)
        XCTAssertFalse(state.check())
        XCTAssertFalse(state.done)
        XCTAssertFalse(state.needsCheck)
        let retry = try XCTUnwrap(state.begin(busy: false))
        let result = try retry.execute(uninstall: { _ in XCTFail(); return clean }, retryAfterRemoval: { revoke in
            XCTAssertTrue(revoke); return true
        }, stopDictation: { nil }, stopLogin: { true })
        state.finish(result, error: nil)
        XCTAssertTrue(state.done)
        state.observe(installed: false, login: .needsApproval)
        XCTAssertFalse(state.done)
        XCTAssertTrue(state.canRemove)
        state.observe(installed: true, login: .off)
        XCTAssertTrue(state.needsCheck)
        XCTAssertNil(state.receipt)
    }

    @MainActor func testRemovalAndPairingCannotOverlap() {
        XCTAssertTrue(PairingModel.reserveRemoval())
        defer { PairingModel.endRemoval() }
        let pairing = PairingModel(factory: { XCTFail(); throw Failure.blocked })
        pairing.begin()
        guard case .cancelled = pairing.phase else { return XCTFail() }
        XCTAssertFalse(PairingModel.reserveRemoval())
    }

    private final class Login: LoginItemService {
        var status: SMAppService.Status = .notRegistered
        var fail = false
        var stuck = true
        func register() throws {}
        func unregister() throws {
            if fail { throw Failure.blocked }
            if !stuck { status = .notRegistered }
        }
        func openSettings() {}
    }

    func testLoginRequiresObservedStatusAndDoesNotRecreateOrEmptyMarker() throws {
        let service = Login()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let marker = dir.appendingPathComponent("marker")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let controller = LoginItemController(service: service, marker: marker.path, bundlePath: "/test")
        XCTAssertNotNil(controller.set(true).1)
        for status in [SMAppService.Status.enabled, .requiresApproval] {
            service.status = status
            XCTAssertFalse(controller.removeForUninstall())
            XCTAssertEqual(controller.sync(updateMarker: false), status == .enabled ? .on : .needsApproval)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            XCTAssertNotNil(controller.set(false).1)
            service.fail = true
            XCTAssertFalse(controller.removeForUninstall())
            service.fail = false
            // set(false) intentionally mirrors a stuck enabled service. Reset
            // the fixture as a fresh helper removal would before the next case.
            XCTAssertEqual(FileManager.default.fileExists(atPath: marker.path), status == .enabled)
            if status == .enabled { try FileManager.default.removeItem(at: marker) }
        }
        service.status = .enabled
        service.stuck = false
        XCTAssertTrue(controller.removeForUninstall())
        XCTAssertEqual(service.status, .notRegistered)
        XCTAssertTrue(controller.removeForUninstall())
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        let file = marker.appendingPathComponent("personal")
        try Data([1]).write(to: file)
        XCTAssertFalse(controller.removeForUninstall())
        XCTAssertEqual(controller.sync(), .off)
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
    }
}
