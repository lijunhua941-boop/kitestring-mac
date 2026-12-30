import Foundation

/// 画质自适应 (docs/DESKTOP.md §4.5, §5): the phone picks a mode; the host moves along a ladder of
/// (bitrate, fps, scale) steps from the round trip of its video frames (`ack`) and its drops.
public enum DesktopQualityMode: String, Sendable, CaseIterable {
    case dataSaver = "data_saver", balanced, sharp

    /// The steps, best first: bitrate in bps for a 1-megapixel picture (scaled by the real
    /// pixel count), frames per second, picture scale.
    var ladder: [(bitsPerMegapixel: Int, fps: Int, scale: Double)] {
        switch self {
        case .dataSaver: return [(900_000, 15, 0.75), (600_000, 12, 0.75), (400_000, 10, 0.5), (250_000, 8, 0.5)]
        // Build 97 (B3): the top two steps run at 60 fps while the picture moves (capture stays
        // change-driven, so a still window costs nothing more); data saver is unchanged.
        case .balanced: return [(3_500_000, 60, 1), (2_500_000, 60, 1), (2_000_000, 30, 1), (1_300_000, 24, 1), (900_000, 20, 0.75),
                                (600_000, 15, 0.75), (400_000, 10, 0.5)]
        case .sharp: return [(7_000_000, 60, 1), (5_000_000, 60, 1), (4_000_000, 30, 1), (2_500_000, 24, 1), (1_500_000, 20, 1), (900_000, 15, 0.75)]
        }
    }
    /// How much more a refinement frame (the static picture re-sent once motion stops) may spend.
    public var refineFactor: Double { self == .dataSaver ? 1.5 : self == .balanced ? 3 : 5 }
}

public final class DesktopAdaptive {
    public struct Step: Equatable {
        public let bitrate: Int; public let fps: Int; public let scale: Double
        public init(bitrate: Int, fps: Int, scale: Double) { self.bitrate = bitrate; self.fps = fps; self.scale = scale }
    }

    public let mode: DesktopQualityMode
    /// Pixels of the full-scale picture.
    public let pixels: Int
    public let maxFPS: Int
    public private(set) var level = 0
    /// Smoothed round trip of video frames, µs (the status line; the rules read each tick's median).
    public private(set) var rtt: Double?
    private var lastDropped: Int, lastSkipped: Int, lastCaptured: Int
    /// New drops in each of the last ticks (about a second each), newest last.
    private var recentDrops: [Int] = []
    /// Build 112: the last starvation evaluations (when, starved), newest last.
    private var recentStarved: [(at: UInt64, starved: Bool)] = []
    /// Consecutive slow evaluations, and when the last slow one was.
    private var slowTicks = 0
    private var lastSlowAt: UInt64?
    /// 审核 r2 #1: when the newest evaluation was starved / slow (nil: it was not); kept over a step.
    private var pendingStarvedAt: UInt64?, pendingSlowAt: UInt64?
    private var calmSince: UInt64
    private var lastChange: UInt64
    /// Build 97 (B6): only sustained congestion steps down: drops in 2 of the last 3 ticks, 4 or
    /// more drops over them, or a slow round trip for 2 ticks in a row (one collision in the
    /// pending slot is not congestion). Calm (no drop, round trip under `good`) for `upAfter` steps
    /// up; on a calm LAN (round trip under `lan`) after `upAfterLAN`.
    static let bad: Double = 350_000, good: Double = 150_000, lan: Double = 60_000
    /// Build 104 (P0-B): congestion is the queue this stream builds, not the link's length. With a
    /// base round trip known (the smallest of the last `baseSeconds` ticks), "slow" is the round
    /// trip `queueBad` over it and "calm" under `queueGood`: on a 200 ms Tailscale link a 350 ms
    /// round trip is 150 ms of video standing in front of every keystroke's echo. Without a base
    /// yet, the absolute thresholds as before.
    static let queueBad: Double = 80_000, queueGood: Double = 30_000
    static let baseSeconds = 30
    /// Build 112 (docs/DESKTOP.md §4.5): congestion is a *sustained* inability to deliver. A
    /// frame skipped because the phone had not taken the earlier ones is harmless by itself (the
    /// newest wins); one ack hiccup at 60 fps skips 6 of them. So skips count only as a share of
    /// the captured frames: a tick with at least `starveMinFrames` captured and `starveRatio` of
    /// them skipped is starved, and starved in 2 of the last 3 ticks steps down. Not before
    /// `warmUp` after the first round trip (a watch starts with a key frame to decode).
    static let starveMinFrames = 8, starveRatio = 0.25
    /// 0.28.0: skipped frames with (almost) no queue are Wi-Fi's uneven acks, not a link that is
    /// full: the owner's desktop went to 24 fps with median queues of 4 to 36 ms, and a smaller
    /// picture would not have helped. Under `starveSevere` skipped, starvation counts only with at
    /// least this much queue in the median round trip (or no median at all, no acks); from there
    /// on always: a phone that takes less than half is behind, whatever the queue says.
    static let starveQueue: Double = 50_000, starveSevere = 0.5
    static let warmUp: UInt64 = 2_000_000
    /// A tick's round trip is its median of at least `minSamples` acks (an idle or app-limited
    /// stream is no evidence either way); at most `maxSamples` are kept.
    static let minSamples = 5, maxSamples = 240
    /// Codex b112 r1 #2: a slow capture (7 frames a second, 5 of them skipped, 2 acks) never has a
    /// full tick of evidence. A tick under `starveMinFrames` captured carries its counts into the
    /// next, and one under `minSamples` round trips its samples: evaluated once the carried total
    /// reaches the minimum, then cleared; what is `carryFor` old or more is dropped. A tick with
    /// full evidence of its own is evaluated alone (the carried counts are dropped). "Starved in 2
    /// of the last 3" and "slow 2 in a row" count evaluations, not ticks: a tick with nothing to
    /// evaluate adds none and does not break a run, but an evaluation `sustainFor` old or more no
    /// longer counts. 审核 r2 #1: while the newest starvation evaluation was starved, or the
    /// newest round-trip evaluation slow, and it is under `sustainFor` old, a tick with nothing of
    /// that kind to evaluate is not calm (a step down does not end this; a calm evaluation does).
    static let carryFor: UInt64 = 5_000_000, sustainFor: UInt64 = 8_000_000
    /// A route change (direct ↔ relay) is not a queue: after a step down for slow ticks alone the
    /// next one waits `slowHold` ticks, and when in each of them the smallest round trip stays
    /// over the base (at the step) by `queueBad` and within max(`rebaseSlack`, `rebaseShare` × the
    /// queue before the step) of the minimum before the step (the step did not shorten the queue;
    /// Codex b112 r1 #1: measured against the queue, not the whole round trip), that is the link:
    /// it becomes the base. 审核 r2 #2: the hold and the watch count round-trip evaluations, not
    /// ticks (a tick without one neither passes nor fails); `slowHoldFor` after the step without
    /// enough of them ends both.
    static let slowHold = 3, rebaseSlack: Double = 15_000, rebaseShare = 0.15
    static let slowHoldFor: UInt64 = 3 * carryFor
    /// The smallest round trip of each of the last ticks (µs), newest last; this tick's so far.
    private var minima: [Double] = []
    private var tickMin: Double?
    /// This tick's round trips (µs).
    private var samples: [Double] = []
    /// Carried from ticks with too little evidence (each with its tick's time).
    private var carriedSamples: [(at: UInt64, values: [Double])] = []
    private var carriedFrames: [(at: UInt64, captured: Int, skipped: Int)] = []
    /// When this controller saw its first round trip (µs; nil: none yet).
    private var firstSampleAt: UInt64?
    /// After a slow step: the ticks since, the reference minimum before it, the minima seen since
    /// (nil when the test failed or no slow step is being watched).
    private var slowStepTicks: Int?
    private var slowStepAt: UInt64 = 0
    private var rebaseWatch: (reference: Double, base: Double, minima: [Double])?
    /// The link's own round trip as this stream has seen it (nil: no tick with a sample yet).
    public var baseRTT: Double? { minima.min() }
    /// The smoothed round trip's queue over the base (µs; nil without both).
    public var queueDelay: Double? { rtt.flatMap { r in baseRTT.map { max(0, r - $0) } } }
    /// Build 112: what the last tick did to the level, for the log (nil: nothing), e.g.
    /// `adapt level 0→1 starved (skipped 31/58, median queue 12 ms, drops 0)`.
    public private(set) var lastEvent: String?
    static let upAfter: UInt64 = 4_000_000, upAfterLAN: UInt64 = 2_000_000, minGap: UInt64 = 1_500_000

    /// `dropped`, `skipped`, `captured`: the connection's counts now (they run for the whole
    /// connection; a new controller must not read the ones before it as new).
    public init(mode: DesktopQualityMode, pixels: Int, maxFPS: Int, now: UInt64, dropped: Int = 0, skipped: Int = 0, captured: Int = 0) {
        self.mode = mode; self.pixels = max(1, pixels); self.maxFPS = max(1, maxFPS)
        calmSince = now; lastChange = now; lastDropped = dropped; lastSkipped = skipped; lastCaptured = captured
    }

    /// The frame rate and scale a watch in this mode starts at (its first step), before its
    /// first picture (review 2 B11).
    public static func first(_ mode: DesktopQualityMode) -> (fps: Int, scale: Double) {
        let s = mode.ladder[0]
        return (s.fps, s.scale)
    }

    public var step: Step { step(at: level) }
    /// The number of steps on this mode's ladder.
    public var levelCount: Int { mode.ladder.count }

    /// The step at a level of this mode's ladder (`step` is the current one).
    public func step(at level: Int) -> Step {
        let s = mode.ladder[max(0, min(level, mode.ladder.count - 1))]
        let bitrate = max(150_000, Int(Double(s.bitsPerMegapixel) * Double(pixels) / 1_000_000 * s.scale * s.scale))
        return Step(bitrate: min(bitrate, 20_000_000), fps: min(s.fps, maxFPS), scale: s.scale)
    }

    /// One video frame's round trip; `now` (µs) starts the warm-up with the first one (without
    /// it, the tick that sees the first sample does).
    public func roundTrip(_ micros: UInt64, now: UInt64? = nil) {
        let v = Double(micros)
        rtt = rtt.map { $0 * 0.8 + v * 0.2 } ?? v
        tickMin = min(tickMin ?? v, v)
        samples.append(v)
        if samples.count > Self.maxSamples { samples.removeFirst(samples.count - Self.maxSamples) }
        if firstSampleAt == nil, let now { firstSampleAt = now }
    }

    /// Called about once a second with the connection's totals: drops (and the CPU-budget
    /// pressure), frames skipped because the phone had not taken the earlier ones, frames
    /// captured; the new step when it changed.
    public func tick(dropped: Int, skipped: Int = 0, captured: Int = 0, now: UInt64) -> Step? {
        lastEvent = nil
        let fresh = max(0, dropped - lastDropped)
        lastDropped = max(lastDropped, dropped)
        let s = max(0, skipped - lastSkipped), c = max(0, captured - lastCaptured)
        lastSkipped = max(lastSkipped, skipped); lastCaptured = max(lastCaptured, captured)
        recentDrops.append(fresh)
        if recentDrops.count > 3 { recentDrops.removeFirst(recentDrops.count - 3) }
        if firstSampleAt == nil, !samples.isEmpty { firstSampleAt = now }
        // Rule 2: no starvation before the warm-up has passed.
        let warm = firstSampleAt.map { now >= $0 && now - $0 >= Self.warmUp } ?? false
        // Rule 1: the skipped share, of this tick or of the ticks carried into it.
        var judged: (captured: Int, skipped: Int)?
        if c >= Self.starveMinFrames {
            carriedFrames = []; judged = (c, s)
        } else if !warm {
            carriedFrames = []
        } else {
            carriedFrames.removeAll { now - $0.at >= Self.carryFor }
            if c > 0 || s > 0 { carriedFrames.append((now, c, s)) }
            let total = carriedFrames.reduce((0, 0)) { ($0.0 + $1.captured, $0.1 + $1.skipped) }
            if total.0 >= Self.starveMinFrames { carriedFrames = []; judged = total }
        }
        // Rule 3: the median of this tick's round trips, or of the ticks carried into it.
        var evaluated: [Double]?
        if samples.count >= Self.minSamples {
            carriedSamples = []; evaluated = samples
        } else {
            carriedSamples.removeAll { now - $0.at >= Self.carryFor }
            if !samples.isEmpty { carriedSamples.append((now, samples)) }
            let all = carriedSamples.flatMap { $0.values }
            if all.count >= Self.minSamples { carriedSamples = []; evaluated = all }
        }
        let median = evaluated.map { Self.median($0) }
        let evalMin = evaluated?.min()
        let thisMin = tickMin
        samples.removeAll(keepingCapacity: true)
        tickMin = nil
        // The base is taken from earlier ticks only: a queue that builds in this tick is not its own base.
        var base = baseRTT
        // Fewer round trips than a verdict on `slow` takes still say whether there is a queue; only
        // none at all (nothing comes back) leaves the skips to speak for themselves.
        let few = median ?? (carriedSamples.isEmpty ? nil : Self.median(carriedSamples.flatMap { $0.values }))
        if let q = few.flatMap({ m in base.map { max(0, m - $0) } }) { lastQueue = (now, q) }
        // Captures carried over from a tick whose answers were judged already keep that tick's queue.
        let queued = lastQueue.flatMap { now - $0.at < Self.carryFor ? $0.queue : nil }
        let share = judged.map { Double($0.skipped) / Double(max(1, $0.captured)) } ?? 0
        if judged != nil { skippingAt = share >= Self.starveRatio ? now : nil }
        let skipping = skippingAt.map { now - $0 < Self.skipHold } ?? false
        let starved = judged.map { _ -> Bool in
            return warm && (share >= Self.starveSevere || share >= Self.starveRatio && (queued.map { $0 >= Self.starveQueue } ?? true))
        } ?? false
        if judged != nil {
            pendingStarvedAt = starved ? now : nil
            recentStarved.append((now, starved))
            if recentStarved.count > 3 { recentStarved.removeFirst(recentStarved.count - 3) }
        }
        if let m = thisMin { minima.append(m); if minima.count > Self.baseSeconds { minima.removeFirst(minima.count - Self.baseSeconds) } }
        // Rule 4: the ticks after a slow step.
        var rebased = false
        if let n = slowStepTicks, let m = evalMin {
            let k = n + 1
            slowStepTicks = k < Self.slowHold ? k : nil
            if var watch = rebaseWatch {
                let queueBefore = max(0, watch.reference - watch.base)
                if fresh == 0, !starved, m > watch.base + Self.queueBad,
                   abs(m - watch.reference) <= max(Self.rebaseSlack, Self.rebaseShare * queueBefore) {
                    watch.minima.append(m)
                    rebaseWatch = watch
                    if watch.minima.count >= Self.slowHold {
                        minima = watch.minima; base = baseRTT; rebaseWatch = nil; rebased = true; slowTicks = 0; lastSlowAt = nil
                    }
                } else {
                    rebaseWatch = nil
                }
            }
        } else if slowStepTicks != nil, now - slowStepAt >= Self.slowHoldFor {
            slowStepTicks = nil; rebaseWatch = nil
        }
        let queue = median.flatMap { m in base.map { max(0, m - $0) } }
        let slow = median.map { m in queue.map { $0 > Self.queueBad } ?? (m > Self.bad) } ?? false
        let calmRTT = median.map { m in queue.map { $0 < Self.queueGood } ?? (m < Self.good) }
            ?? (rtt.flatMap { r in base.map { max(0, r - $0) < Self.queueGood } } ?? ((rtt ?? 0) < Self.good))
        if slow {
            slowTicks = lastSlowAt.map { now - $0 < Self.sustainFor } == true ? slowTicks + 1 : 1
            lastSlowAt = now
        } else if median != nil {
            slowTicks = 0; lastSlowAt = nil
        }
        if median != nil { pendingSlowAt = slow ? now : nil }
        let pending = (judged == nil && pendingStarvedAt.map { now - $0 < Self.sustainFor } == true)
            || (median == nil && pendingSlowAt.map { now - $0 < Self.sustainFor } == true)
        let byDrops = recentDrops.filter { $0 > 0 }.count >= 2 || recentDrops.reduce(0, +) >= 4
        let byStarving = recentStarved.filter { $0.starved && now - $0.at < Self.sustainFor }.count >= 2
        let bySlow = slowTicks >= 2 && slowStepTicks == nil && lastSlowAt.map { now - $0 < Self.sustainFor } == true
        let sustained = byDrops || byStarving || bySlow
        // Skips without a queue are no reason to go down, nor a link with room to go up.
        if fresh > 0 || slow || starved || pending || skipping { calmSince = now }
        let detail = { () -> String in
            let q = queue.map { String(format: "%.0f ms", $0 / 1000) } ?? "-"
            let f = judged ?? (c, s)
            return "skipped \(f.skipped)/\(f.captured), median queue \(q), drops \(fresh)"
        }
        if rebased {
            lastEvent = String(format: "adapt rebase at level %d (base %.0f ms, ", level, (base ?? 0) / 1000) + detail() + ")"
        }
        guard now - lastChange >= Self.minGap else { return nil }
        if sustained, level < mode.ladder.count - 1 {
            let reason = byDrops ? "drops" : byStarving ? "starved" : "slow"
            lastEvent = "adapt level \(level)→\(level + 1) \(reason) (" + detail() + ")"
            level += 1; lastChange = now; recentDrops = []; recentStarved = []; slowTicks = 0; lastSlowAt = nil
            if reason == "slow", let b = base {
                // The reference: the mean of the last two tick minima before the step, of those
                // already over the base by `queueBad` (a route that changed within the first slow
                // tick leaves that tick's minimum on the old route).
                let last = minima.suffix(2).filter { $0 > b + Self.queueBad }
                slowStepTicks = 0; slowStepAt = now
                rebaseWatch = last.isEmpty ? nil : (last.reduce(0, +) / Double(last.count), b, [])
            } else {
                slowStepTicks = reason == "slow" ? 0 : nil; slowStepAt = now; rebaseWatch = nil
            }
            return step
        }
        let calmFor = (rtt ?? .infinity) < Self.lan ? Self.upAfterLAN : Self.upAfter
        if !sustained, fresh == 0, !starved, level > 0, calmRTT, now - calmSince >= calmFor {
            lastEvent = "adapt level \(level)→\(level - 1) calm (" + detail() + ")"
            level -= 1; lastChange = now; calmSince = now; return step
        }
        return nil
    }

    private var lastQueue: (at: UInt64, queue: Double)?
    /// The last verdict of many skips; it stands until a better one, at most this long.
    private var skippingAt: UInt64?
    static let skipHold: UInt64 = 5_000_000

    static func median(_ values: [Double]) -> Double {
        let v = values.sorted()
        return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
    }
}
