import Darwin
import Foundation

/// How busy the cores really were over the last two minutes (helper 0.34.0). The kernel counts each core's busy and
/// idle ticks since it started; two readings give the true share between them. A reading is kept whenever a phone or
/// the window lists sessions or looks at this Mac, at most one in ten seconds, in `<state>/cpu-history.json`.
///
/// Not the load average: that counts threads that would like to run, says 480% while a third of the Mac is idle,
/// and stays high for minutes after a burst.
enum CPUHistory {
    static let window = 120.0, spacing = 10.0, limit = 40
    /// `at` is time since boot, so that a changed clock does not matter; `boot` tells one start from another.
    struct Sample: Codable, Equatable {
        var at: Double; var boot: Int; var busy: [UInt32]; var idle: [UInt32]
        var bootID: UUID? = nil
        var awake: Double? = nil
        var valid: Bool {
            at.isFinite && at >= 0 && (bootID != nil || boot > 0) && !busy.isEmpty && busy.count <= 1024
                && busy.count == idle.count && (awake.map { $0.isFinite && $0 >= 0 } ?? true)
        }
    }
    struct Average: Equatable { var share: Double; var seconds: Int }

    static func file(_ paths: Paths) -> String { paths.state + "/cpu-history.json" }
    static func boot() -> Int {
        var t = timeval(), size = MemoryLayout<timeval>.size
        return sysctlbyname("kern.boottime", &t, &size, nil, 0) == 0 ? t.tv_sec : 0
    }
    /// Private to the local history. A new boot may follow the last one by seconds.
    static func bootID() -> UUID? {
        var bytes = [CChar](repeating: 0, count: 64), count = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &count, nil, 0) == 0, count == 37, bytes[36] == 0 else { return nil }
        return UUID(uuidString: String(cString: bytes))
    }
    static func now() -> Sample? {
        MachineStatus.ticks().map { t in
            Sample(at: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9, boot: boot(),
                   busy: t.map(\.busy), idle: t.map(\.idle), bootID: bootID(),
                   awake: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9)
        }
    }
    static func same(_ a: Sample, _ b: Sample) -> Bool {
        guard a.valid, b.valid, a.at <= b.at, a.busy.count == b.busy.count,
              a.bootID == b.bootID, a.bootID != nil || a.boot == b.boot else { return false }
        // A nap cannot turn five seconds of busy ticks into a minute of sustained load.
        if let first = a.awake, let last = b.awake {
            return last >= first && abs((b.at - a.at) - (last - first)) < 1
        }
        return a.awake == nil && b.awake == nil
    }
    static func load(_ paths: Paths) -> [Sample] {
        BriefStore.readFile(file(paths), limit: 1 << 18).flatMap { try? JSONDecoder().decode([Sample].self, from: $0) } ?? []
    }
    static func keep(_ new: Sample, in old: [Sample]) -> [Sample] {
        guard new.valid else { return [] }
        let valid = old.suffix(limit).filter { same($0, new) && new.at - $0.at <= window * 2 }.sorted { $0.at < $1.at }
        if let last = valid.last, new.at - last.at < spacing { return valid }
        return Array((valid + [new]).suffix(limit))
    }
    /// Since the oldest credible reading of the last two minutes. A damaged reading is skipped.
    static func average(_ new: Sample, _ old: [Sample]) -> Average? {
        let candidates = old.suffix(limit).filter {
            same($0, new) && (1...(window + spacing)).contains(new.at - $0.at)
        }.sorted { $0.at < $1.at }
        for from in candidates {
            let interval = new.at - from.at
            let a = Array(zip(from.busy, from.idle)), b = Array(zip(new.busy, new.idle))
            guard let share = MachineStatus.share(a, b, seconds: interval) else { continue }
            return Average(share: share, seconds: Int(interval))
        }
        return nil
    }
    /// Notes how it stands now; what a lost note costs is one reading.
    @discardableResult
    static func note(_ paths: Paths) -> Average? {
        guard let new = now(), new.valid else { return nil }
        let old = load(paths), next = keep(new, in: old)
        if next != old, (try? makeDir(paths.state)) != nil, let data = try? JSONEncoder().encode(next) { try? BriefStore.write(data, to: file(paths)) }
        return average(new, old)
    }
}

public enum CPUHistoryProbe {
    /// (time, busy, idle) of one core; the average at the last one.
    public static func average(_ samples: [(at: Double, boot: Int, busy: UInt32, idle: UInt32)]) -> (share: Double, seconds: Int)? {
        var kept: [CPUHistory.Sample] = [], out: CPUHistory.Average?
        for s in samples { let n = CPUHistory.Sample(at: s.at, boot: s.boot, busy: [s.busy], idle: [s.idle]); out = CPUHistory.average(n, kept); kept = CPUHistory.keep(n, in: kept) }
        return out.map { ($0.share, $0.seconds) }
    }
}
