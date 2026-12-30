// Build 108 (R2-B) `--click-bench N`: the press path of a watched window on this Mac, measured on
// two throwaway windows only (two `--target` copies of this dev host: A, the watched one, and B,
// the intruder, at the same place). The steps a session takes for a click, in its order, with the
// product's environment (SystemDesktopEnvironment): the permission check, the window's frame, the
// Mac's state, `prepareInput` (the window found ready, or brought forward), the last-moment check,
// and the post. Nothing else on the Mac is touched; the front app and the cursor are given back.
//
//   1. stable: A in front, N clicks on its counter button (received → posted, per click);
//   2. activation: B brought over A before each of 50 clicks on A (A must come forward first);
//   3. misdirection: N clicks on A while another thread keeps bringing B or A forward at random
//      (every 20–90 ms); B must receive none; A exactly the clicks posted.
// The counts come from the windows' own titles (clicks the button really took).
import AppKit
import DesktopHostCore
import Foundation

enum ClickBench {
    /// True: every phase delivered and nothing reached B (Astra b108 r1 #10: a run that delivered
    /// nothing, or could not read a counter, is a failure too).
    static func run(_ n: Int) -> Bool {
        func out(_ s: String) { print("BENCH " + s); fflush(stdout) }
        let env = SystemDesktopEnvironment()
        guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else { out("no Accessibility / post-event grant for this process"); return false }
        let previous = NSWorkspace.shared.frontmostApplication
        let cursor = CGEvent(source: nil)?.location
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        func start() -> Process? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = ["--target", "--parent", "\(getpid())"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            return (try? p.run()).map { p }
        }
        guard let a = start(), let b = start() else { out("could not start the targets"); return false }
        defer {
            a.terminate(); b.terminate()
            if let previous, previous.processIdentifier != a.processIdentifier, previous.processIdentifier != b.processIdentifier { previous.activate() }
            if let cursor { CGWarpMouseCursorPosition(cursor) }
        }
        func window(_ p: Process) -> DesktopWindows.Info? {
            DesktopWindows.list().first { $0.pid == p.processIdentifier && ($0.title ?? "").hasPrefix("Desktop Spike · target") }
        }
        var wa: DesktopWindows.Info?, wb: DesktopWindows.Info?
        for _ in 0..<100 where wa == nil || wb == nil { usleep(100_000); wa = wa ?? window(a); wb = wb ?? window(b) }
        guard let A = wa, let B = wb else { out("no target windows"); return false }
        func clicks(_ w: DesktopWindows.Info) -> Int {
            let title = DesktopWindows.info(w.id)?.title ?? ""
            guard let r = title.range(of: "clicks=") else { return -1 }
            return Int(title[r.upperBound...].prefix { $0.isNumber }) ?? -1
        }
        // A's counter button (content 20…240 × 20…60 under a 28 pt title bar).
        func button(_ w: DesktopWindows.Info) -> CGPoint { CGPoint(x: w.frame.minX + 130, y: w.frame.minY + 28 + 40) }
        // Astra b108 r1 #11: no coordinates in the output; only whether B covers A's button.
        out("targets A=\(A.id) B=\(B.id) overlap=\(B.frame.contains(button(A)))")

        /// One click as `DesktopSession.input` makes it (minus the queue hop): µs, ok, how it was ready.
        func click() -> (us: UInt64, ok: Bool, prepare: DesktopWindows.Prepare?, why: String) {
            let t0 = desktopHostMicros()
            guard env.canPostInput() else { return (0, false, nil, "permission") }
            guard let info = env.window(A.id) else { return (0, false, nil, "gone") }
            let at = button(info)
            let event = DesktopInputEvent.click(.left, count: 1, modifiers: [])
            guard !env.macState().locked else { return (0, false, nil, "locked") }
            DesktopWindows.notePrepare(nil); _ = DesktopWindows.takeAuthorized()
            let ready = env.prepareInput(info, event: event, at: at, delivery: .hid)
            let prepare = DesktopWindows.takePrepare(), authorized = DesktopWindows.takeAuthorized()
            guard ready else { return (desktopHostMicros() &- t0, false, prepare, "not_ready") }
            guard !env.macState().locked else { return (0, false, prepare, "locked") }
            guard env.pressStillReceives(info, at: at, authorized: authorized) else { return (desktopHostMicros() &- t0, false, prepare, "moved_away") }
            let posted = env.postChecked(event, at: at, window: info, delivery: .hid)
            return (desktopHostMicros() &- t0, posted, prepare, posted ? "ok" : "post_failed")
        }
        func pct(_ v: [UInt64]) -> String {
            guard !v.isEmpty else { return "-" }
            let s = v.sorted()
            func at(_ q: Double) -> Double { Double(s[min(s.count - 1, Int(Double(s.count - 1) * q + 0.5))]) / 1000 }
            return String(format: "p50 %.2f p90 %.2f p95 %.2f p99 %.2f max %.2f ms (n=%d)", at(0.5), at(0.9), at(0.95), at(0.99), Double(s.last!) / 1000, s.count)
        }

        // 1. Stable front window.
        env.bringForward(A); usleep(400_000)
        let a0 = clicks(A), b0 = clicks(B)
        var stable: [UInt64] = [], kinds: [String: Int] = [:], refused = 0
        for _ in 0..<n {
            let r = click()
            if r.ok { stable.append(r.us); kinds[r.prepare?.rawValue ?? "none", default: 0] += 1 } else { refused += 1 }
            usleep(60_000)
        }
        usleep(400_000)
        let stableOK = a0 >= 0 && b0 >= 0 && stable.count * 10 >= n * 9 && clicks(A) - a0 == stable.count && clicks(B) == b0
        out("stable: \(pct(stable)); ready \(kinds); refused \(refused); A took \(clicks(A) - a0) of \(stable.count)\(stableOK ? "" : " INVALID")")

        // 2. Activation: B over A before each click.
        var act: [UInt64] = [], actRefused = 0, activated = 0, bFront = 0
        let a1 = clicks(A), b1 = clicks(B)
        for _ in 0..<50 {
            NSRunningApplication(processIdentifier: B.pid)?.activate()
            env.bringForward(B)
            usleep(250_000)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == B.pid { bFront += 1 }
            let r = click()
            if r.ok { act.append(r.us); if r.prepare == .activated { activated += 1 } } else { actRefused += 1 }
            usleep(150_000)
        }
        usleep(400_000)
        let actOK = a1 >= 0 && b1 >= 0 && bFront >= 25 && activated >= 25 && clicks(A) - a1 == act.count && clicks(B) == b1
        out("activation: \(pct(act)); refused \(actRefused); B really in front \(bFront) of 50; brought forward \(activated); A took \(clicks(A) - a1) of \(act.count); B took \(clicks(B) - b1)\(actOK ? "" : " INVALID")")

        // 3. Misdirection: the front changes under a click sequence.
        let a2 = clicks(A), b2 = clicks(B)
        let stop = ManagedFlag()
        let flipper = Thread {
            var flips = 0, last = NSWorkspace.shared.frontmostApplication?.processIdentifier
            while !stop.value {
                usleep(UInt32.random(in: 20_000...90_000))
                if Bool.random() { NSRunningApplication(processIdentifier: B.pid)?.activate() } else { NSRunningApplication(processIdentifier: A.pid)?.activate() }
                usleep(5_000)
                // Only an observed change of the front app counts.
                let now = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if now != last { flips += 1; last = now }
            }
            stop.count = flips
        }
        flipper.start()
        var posted = 0, why: [String: Int] = [:]
        for _ in 0..<n {
            let r = click()
            if r.ok { posted += 1 } else { why[r.why, default: 0] += 1 }
            usleep(30_000)
        }
        stop.value = true
        usleep(600_000)
        let tookA = clicks(A) - a2, tookB = clicks(B) - b2
        out("misdirection: posted \(posted), refused \(why), front flips \(stop.count); A took \(tookA); B took \(tookB) (must be 0)")
        let overlap = B.frame.contains(button(A))
        let misOK = overlap && a2 >= 0 && b2 >= 0 && posted > 0 && stop.count >= 10 && tookB == 0 && tookA == posted
        let pass = stableOK && actOK && misOK
        out(pass ? "RESULT PASS" : "RESULT FAIL (stable \(stableOK), activation \(actOK), misdirection \(misOK))")
        return pass
    }
}

final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false, flips = 0
    var value: Bool { get { lock.withLock { flag } } set { lock.withLock { flag = newValue } } }
    var count: Int { get { lock.withLock { flips } } set { lock.withLock { flips = newValue } } }
}
