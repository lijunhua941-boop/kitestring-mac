import DesktopHostCore
import Foundation

// Build 112 (docs/DESKTOP.md §4.5): a small seeded link simulator for 画质自适应 (tests only).
// Each tick (1 s) the scenario turns the controller's current step into the frames captured,
// skipped (the phone had not taken the earlier ones), dropped, and the acks' round trips.
struct SplitMix64 {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
    /// Exponential with this mean.
    mutating func exp(_ mean: Double) -> Double { -mean * log(1 - unit()) }
}

struct SimTick {
    var rtts: [Double] = []   // µs, one per delivered frame
    var captured = 0, skipped = 0, dropped = 0
}

/// One second of video: `fps` frames over a link with this base round trip (µs), a standing
/// `queue`, exponential jitter (mean µs), the share of frames the link `carried`, and ack
/// stalls (`hiccups`, µs each): the frames captured during a stall are skipped and the frame in
/// flight comes back late by the stall.
func linkSecond(fps: Int, base: Double, jitter: Double, queue: Double = 0, carried: Double = 1, hiccups: [Double] = [],
                _ rng: inout SplitMix64) -> SimTick {
    var t = SimTick()
    t.captured = fps
    let interval = 1_000_000 / Double(fps)
    var skipped = 0
    var late: [Double] = []
    for h in hiccups { skipped += Int(h / interval); late.append(base + queue + h) }
    skipped += Int((Double(fps) * (1 - min(1, carried))).rounded())
    skipped = min(skipped, fps - 1)
    t.skipped = skipped
    let delivered = fps - skipped
    for i in 0..<delivered {
        t.rtts.append(i < late.count ? late[i] : base + queue + rng.exp(jitter))
    }
    // The late frames anywhere in the second, not first.
    for i in stride(from: t.rtts.count - 1, to: 0, by: -1) { t.rtts.swapAt(i, Int(rng.next() % UInt64(i + 1))) }
    return t
}

struct SimRun {
    var levels: [Int] = []      // the level after each tick
    var events: [String] = []
    var bases: [Double?] = []
}

/// Runs `a` for `seconds` ticks from `start` (µs); acks are spread over each second.
/// `skipsAsDrops`: the build 111 wiring (every skip added to the drop count).
func simulate(_ a: DesktopAdaptive, seconds: Int, seed: UInt64, start: UInt64 = 1_000_000, skipsAsDrops: Bool = false,
              _ scenario: (_ tick: Int, _ level: Int, _ step: DesktopAdaptive.Step, _ rng: inout SplitMix64) -> SimTick) -> SimRun {
    var rng = SplitMix64(seed)
    var run = SimRun()
    var dropped = 0, skipped = 0, captured = 0
    var now = start
    for tick in 0..<seconds {
        let t = scenario(tick, a.level, a.step, &rng)
        for (i, r) in t.rtts.enumerated() {
            let at = now + UInt64((Double(i) + 0.5) * 1_000_000 / Double(max(1, t.rtts.count)))
            a.roundTrip(UInt64(max(0, r)), now: at)
        }
        dropped += t.dropped; skipped += t.skipped; captured += t.captured
        now += 1_000_000
        _ = skipsAsDrops ? a.tick(dropped: dropped + skipped, now: now) : a.tick(dropped: dropped, skipped: skipped, captured: captured, now: now)
        run.levels.append(a.level)
        run.bases.append(a.baseRTT)
        if let e = a.lastEvent { run.events.append("t=\(tick + 1) \(e)") }
    }
    return run
}

/// The ack hiccups of a tick: one of `size` µs every `every` ticks on average.
func hiccupsAt(_ every: Double, size: ClosedRange<Double>, _ rng: inout SplitMix64) -> [Double] {
    rng.unit() < 1 / every ? [rng.range(size.lowerBound, size.upperBound)] : []
}

/// A link of this capacity (bps): the frames over it are skipped in proportion, and a standing
/// queue builds while the step sends more than it carries, the longer the more it sends over
/// (`queueScale` × the share not carried, at most 150 ms; 0: no queue).
func capacityLink(_ capacity: Double, base: Double, jitter: Double, queueScale: Double = 600_000) -> (Int, Int, DesktopAdaptive.Step, inout SplitMix64) -> SimTick {
    return { _, _, step, rng in
        let carried = min(1, capacity / Double(step.bitrate))
        return linkSecond(fps: step.fps, base: base, jitter: jitter, queue: min(150_000, queueScale * (1 - carried)), carried: carried, &rng)
    }
}

/// The first level that `capacityLink` gives no evidence of congestion at: carried whole without
/// a queue model, else over 75 % carried and a queue under `under` µs.
func fitting(_ a: DesktopAdaptive, capacity: Double, queueScale: Double = 600_000, under: Double = 60_000) -> Int {
    (0..<a.levelCount).first { level in
        let carried = min(1, capacity / Double(a.step(at: level).bitrate))
        return queueScale == 0 ? carried >= 1 : carried > 0.75 && queueScale * (1 - carried) < under
    } ?? a.levelCount - 1
}
