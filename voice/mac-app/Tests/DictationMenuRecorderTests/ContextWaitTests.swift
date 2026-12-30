import XCTest
@testable import DictationMenu

/// The bounded wait for the screen context before recognition (build 60, decision 7).
final class ContextWaitTests: XCTestCase {
    private func handle(_ progress: ContextCapture.Progress, finishAfter delay: TimeInterval?) -> ContextHandle {
        let task = Task.detached { () -> DictationContext in
            if let delay { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } else { while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) } }
            var ctx = progress.current
            ctx.before = "done"
            progress.finish(ctx)
            return ctx
        }
        return ContextHandle(task: task, progress: progress)
    }

    func testFinishedCaptureReturnsAtOnce() async {
        let progress = ContextCapture.Progress(DictationContext(bundleID: "a", appName: "A"))
        let h = handle(progress, finishAfter: 0)
        _ = await h.task.value
        let t0 = ProcessInfo.processInfo.systemUptime
        let r = await h.value(within: 0.4)
        XCTAssertTrue(r.complete)
        XCTAssertEqual(r.context.before, "done")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - t0, 0.05)
    }

    func testSlowCaptureGivesPartialContextAtTheCap() async {
        var partial = DictationContext(bundleID: "a", appName: "A")
        partial.title = "Window"
        let progress = ContextCapture.Progress(partial)
        let h = handle(progress, finishAfter: nil) // never finishes until cancelled
        let t0 = ProcessInfo.processInfo.systemUptime
        let r = await h.value(within: 0.1)
        let waited = ProcessInfo.processInfo.systemUptime - t0
        XCTAssertFalse(r.complete)
        XCTAssertEqual(r.context.title, "Window")
        XCTAssertNil(r.context.before)
        XCTAssertGreaterThanOrEqual(waited, 0.1)
        XCTAssertLessThan(waited, 0.25)
        h.task.cancel()
    }

    func testCaptureFinishingInsideTheWindowIsComplete() async {
        let progress = ContextCapture.Progress(DictationContext(bundleID: "a", appName: "A"))
        let h = handle(progress, finishAfter: 0.05)
        let r = await h.value(within: 0.4)
        XCTAssertTrue(r.complete)
        XCTAssertEqual(r.context.before, "done")
    }
}
