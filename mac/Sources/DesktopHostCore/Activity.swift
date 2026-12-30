import Darwin
import Foundation

/// Build 104 (P0-B): is a terminal session on this Mac busy right now? Remote is an add-on: while
/// the helper's tmux server is producing output or taking input (Claude Code, Codex or a shell, from
/// ANY client: an iPhone, an Android phone, a Mac window), every desktop stream backs off. Client-
/// neutral by construction: it looks at the Mac's tmux server, never at who is attached.
///
/// How: the server's pid from `<state>/server-origin.json` (written by the helper when it starts
/// the server; read here without contacting tmux), and its CPU time (`proc_pid_rusage`) sampled
/// every `interval` while at least one watch is live. tmux spends CPU on every byte of a pane's
/// output and on every key; idle it spends none. Over `threshold` in a sample turns "busy" on, and
/// it stays on for `hold` after the last busy sample (bursts come in waves). No fork, no socket,
/// no file read per sample for a live server. Verify the process's birth time each tick and the
/// record every two seconds in case a new server supersedes a still-running one. No session data.
public final class DesktopTerminalActivity: @unchecked Sendable {
    /// The helper's state directory (VibeHostCore `Paths.state`).
    public let stateDirectory: String
    public var interval: TimeInterval = 0.2
    /// CPU share of one core in one sample that counts as busy (1.5 %: a burst or a redraw-heavy
    /// agent; a blinking cursor or an idle spinner in another pane stays under it).
    public var threshold: Double = 0.015
    public var hold: TimeInterval = 2
    /// Called on the sampling queue when busy turns on or off (the log line).
    public var onChange: ((Bool, Double) -> Void)?

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "desktop.terminal-activity", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var users = 0
    private var server: ProcessID?
    private var recheckAt: UInt64 = 0
    private var lastCPU: UInt64 = 0
    private var lastAt: UInt64 = 0
    private var busyUntil: UInt64 = 0
    private var busy = false
    /// Bumped when sampling starts or stops: a sample begun under an earlier watch is dropped.
    private var generation = 0
    /// Tests: a fixed answer instead of sampling.
    private var overrideValue: Bool?
    public var override: Bool? {
        get { lock.withLock { overrideValue } }
        set { lock.withLock { overrideValue = newValue } }
    }

    /// The CPU budget of this process while a watch is live (capture, encode, AX, the streams), in
    /// cores. Over it for `budgetSeconds` in a row: `overBudget`, and every stream steps down until
    /// it is not (the host's own share stays bounded whatever a window costs to capture).
    public var cpuBudget: Double = 2.0
    public var budgetSeconds = 3
    /// Called on the sampling queue when the budget is exceeded or back within it.
    public var onBudget: ((Bool, Double) -> Void)?
    private var selfCPU: UInt64 = 0, selfAt: UInt64 = 0, overSeconds = 0, over = false
    public var overBudget: Bool { lock.withLock { over } }

    public init(stateDirectory: String) { self.stateDirectory = stateDirectory }

    public var isBusy: Bool {
        lock.withLock { overrideValue ?? busy }
    }

    /// Watches holding the sampler now (round 3: zero once every watch ended).
    public var watchCount: Int { lock.withLock { users } }

    /// A watch began (sampling runs while any does).
    public func retain() {
        lock.withLock {
            users += 1
            guard users == 1, timer == nil else { return }
            generation += 1
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.sample() }
            timer = t
            t.resume()
        }
    }

    /// A watch ended.
    public func release() {
        lock.withLock {
            users = max(0, users - 1)
            guard users == 0 else { return }
            generation += 1
            timer?.cancel(); timer = nil
            server = nil; recheckAt = 0; lastAt = 0; busy = false; busyUntil = 0
            selfAt = 0; overSeconds = 0; over = false
        }
    }

    private struct Origin: Decodable {
        let serverPid: Int32
        let processStart, processMicro: UInt64?
        let startedAt: String?
    }

    private struct ProcessID: Equatable {
        let pid: Int32
        let start, micro: UInt64
        init?(_ pid: Int32) {
            var p = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: p))
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &p, size) == size,
                  p.pbi_uid == getuid(), p.pbi_ruid == getuid() else { return nil }
            self.pid = pid; start = p.pbi_start_tvsec; micro = p.pbi_start_tvusec
        }
    }

    /// A damaged record must not block, allocate without limit or trap when
    /// converting a PID. The helper publishes whole files by atomic rename.
    private func recordedServer() -> ProcessID? {
        let fd = open(stateDirectory + "/server-origin.json", O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG,
              st.st_nlink == 1, (1...65536).contains(st.st_size) else { return nil }
        var data = Data(count: Int(st.st_size))
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard n == data.count, let record = try? decoder.decode(Origin.self, from: data),
              let live = ProcessID(record.serverPid) else { return nil }
        if record.processStart != nil || record.processMicro != nil {
            guard record.processStart == live.start, record.processMicro == live.micro else { return nil }
        } else if let timestamp = record.startedAt {
            // Old helpers wrote the time just after starting tmux.
            guard let at = try? Date(timestamp, strategy: .iso8601),
                  (-1...60).contains(at.timeIntervalSince1970 - Double(live.start)) else { return nil }
        } else {
            // PID-only records predate the timestamp. Never follow a process
            // newer than the record, including a reused PID in the same second.
            let stamp = st.st_mtimespec
            guard stamp.tv_sec > live.start || (stamp.tv_sec == live.start && stamp.tv_nsec / 1000 >= live.micro) else { return nil }
        }
        return live
    }

    static let timebase: (UInt64, UInt64) = {
        var info = mach_timebase_info(); mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(max(1, info.denom)))
    }()

    /// CPU time of `pid` in ns (nil: not readable).
    static func cpuNanoseconds(_ pid: pid_t) -> UInt64? {
        var usage = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        guard ok == 0 else { return nil }
        let (ticks, overflow) = usage.ri_user_time.addingReportingOverflow(usage.ri_system_time)
        let (scaled, tooLarge) = ticks.multipliedReportingOverflow(by: timebase.0)
        return overflow || tooLarge ? nil : scaled / timebase.1
    }

    private func sampleBudget(_ now: UInt64, generation expected: Int) {
        guard let cpu = Self.cpuNanoseconds(getpid()) else { return }
        var change: (Bool, Double)?
        lock.withLock {
            guard generation == expected, users > 0 else { return }
            guard selfAt > 0, now > selfAt, cpu >= selfCPU else { selfAt = now; selfCPU = cpu; return }
            guard now - selfAt >= 1_000_000_000 else { return }
            let share = Double(cpu - selfCPU) / Double(now - selfAt)
            selfAt = now; selfCPU = cpu
            overSeconds = share > cpuBudget ? overSeconds + 1 : 0
            let next = overSeconds >= budgetSeconds || (over && share > cpuBudget * 0.8)
            if next != over { over = next; change = (next, share) }
        }
        if let change { onBudget?(change.0, change.1) }
    }

    private func sample() {
        let now = DispatchTime.now().uptimeNanoseconds
        let (current, nextCheck, gen, watching) = lock.withLock { (server, recheckAt, generation, users > 0) }
        guard watching else { return }
        sampleBudget(now, generation: gen)
        let needsRead = now >= nextCheck || current.map { ProcessID($0.pid) != $0 } == true
        let live = needsRead ? recordedServer() : current
        guard let live, let cpu = Self.cpuNanoseconds(live.pid) else {
            // No server (stopped, restarting): nothing of the terminal's to protect; the hold runs
            // out as usual (Codex b104 r1 #4: busy never sticks for want of a sample).
            var change: (Bool, Double)?
            lock.withLock {
                guard gen == generation else { return }
                server = nil; lastAt = 0
                if needsRead || live != nil { recheckAt = now + 400_000_000 }
                if busy, now >= busyUntil { busy = false; change = (false, 0) }
            }
            if let change { onChange?(change.0, change.1) }
            return
        }
        var change: (Bool, Double)?
        lock.withLock {
            guard gen == generation else { return }
            if needsRead { recheckAt = now + 2_000_000_000 }
            defer { server = live; lastCPU = cpu; lastAt = now }
            let comparable = server == live && lastAt > 0 && now > lastAt && cpu >= lastCPU
            let share = comparable ? Double(cpu - lastCPU) / Double(now - lastAt) : 0
            if comparable, share >= threshold {
                let seconds = hold.isFinite ? min(3600, max(0, hold)) : 2
                busyUntil = now + UInt64(seconds * 1e9)
            }
            let next = now < busyUntil
            if next != busy { busy = next; change = (next, share) }
        }
        if let change { onChange?(change.0, change.1) }
    }
}
