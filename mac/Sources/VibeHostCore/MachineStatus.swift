import Darwin
import Foundation

/// `machine_status` (helper 0.29.0, docs/MULTI_MAC.md): how busy this Mac is and with what.
/// No subprocess or command line access. Only CPUHistory keeps counters. Other users’ processes
/// are not visible and not guessed at. The RPC envelope carries integers only: CPU is in
/// thousandths of the whole Mac (`cpu_permille`), load averages are times 100 (`load_x100`).
/// `cpu_avg` (0.34.0) is what decides whether the Mac is busy: the true share over the last two minutes. Called while the phone shows the page, never on a timer here.
enum MachineStatus {
    static let sampleSeconds = 0.4
    /// Disk: under a tenth free and under 40 GB, or under 15 GB on any disk (an Xcode build needs that).
    static func diskLow(free: Int64, total: Int64) -> Bool {
        total > 0 && free >= 0 && (free < 15_000_000_000 || (free < 40_000_000_000 && free * 10 < total))
    }
    /// The average over at least half a minute, so a short build is no alert.
    static func cpuBusy(_ average: CPUHistory.Average?) -> Bool { average.map { permille($0.share) >= 900 && $0.seconds >= 30 } ?? false }
    /// The kernel's own judgement: 1 normal, 2 warning, 4 critical (Activity Monitor's yellow and red).
    static func memoryTight(level: Int) -> Bool { level == 2 || level == 4 }
    static func memoryPermille(used: Int, total: Int) -> Int? {
        guard used > 0, used <= total else { return nil }
        return Int(Double(used) / Double(total) * 1000)
    }

    struct Use: Equatable {
        var cpu, memory, start, at: UInt64
        func share(since before: Use, cores: Int) -> Double? {
            guard cores > 0, start > 0, start == before.start, cpu >= before.cpu, at > before.at else { return nil }
            // Both times are mach ticks on Darwin, not nanoseconds.
            let value = Double(cpu - before.cpu) / Double(at - before.at) / Double(cores)
            return value <= 1.25 ? min(1, value) : nil
        }
    }
    struct Row: Equatable { var name: String; var session: String?; var cpu: Double; var memory: UInt64; var complete = true }

    static func sysctlInt(_ name: String) -> Int64? {
        var value: Int64 = 0, size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        if size == 4 { return Int64(withUnsafeBytes(of: value) { $0.load(as: Int32.self) }) }
        return size == 8 ? value : nil
    }
    /// Every core's own counters: `host_statistics` answers a frequent caller from a cache, and two equal
    /// readings give no number.
    static func ticks() -> [(busy: UInt32, idle: UInt32)]? {
        var cores: natural_t = 0, count: mach_msg_type_number_t = 0
        var info: processor_info_array_t?
        let host = mach_host_self(); defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cores, &info, &count) == KERN_SUCCESS, let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        let states = Int(CPU_STATE_MAX)
        guard cores > 0, Int(count) >= Int(cores) * states else { return nil }
        return (0..<Int(cores)).map { core in
            func at(_ state: Int32) -> UInt32 { UInt32(bitPattern: info[core * states + Int(state)]) }
            return (at(CPU_STATE_USER) &+ at(CPU_STATE_SYSTEM) &+ at(CPU_STATE_NICE), at(CPU_STATE_IDLE))
        }
    }
    /// The counters are 32 bits and wrap; the difference does not mind.
    static func share(_ a: [(busy: UInt32, idle: UInt32)], _ b: [(busy: UInt32, idle: UInt32)], seconds: Double) -> Double? {
        guard a.count == b.count, seconds > 0, seconds.isFinite else { return nil }
        // The Mac reports about 100 ticks/s. Allow substantial variation, never a reset.
        let maxTicks = seconds * 1000 + 100
        var busy = 0.0, all = 0.0
        for (x, y) in zip(a, b) {
            let u = Double(y.busy &- x.busy), ticks = u + Double(y.idle &- x.idle)
            guard ticks <= maxTicks else { return nil }
            busy += u; all += ticks
        }
        return all > 0 ? busy / all : nil
    }
    /// App memory + wired + compressed, as Activity Monitor counts "Memory Used".
    static func memoryUsed() -> UInt64? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self(); defer { mach_port_deallocate(mach_task_self_, host) }
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return nil }
        let app = UInt64(info.internal_page_count) - min(UInt64(info.purgeable_count), UInt64(info.internal_page_count))
        guard let size = UInt64(exactly: sysconf(_SC_PAGESIZE)), size > 0 else { return nil }
        let bytes = (app + UInt64(info.wire_count) + UInt64(info.compressor_page_count)).multipliedReportingOverflow(by: size)
        return bytes.overflow ? nil : bytes.partialValue
    }
    static func processes() -> [Int32] {
        let user = getuid(), kind = UInt32(PROC_UID_ONLY)
        let bytes = Int(proc_listpids(kind, user, nil, 0))
        guard bytes >= 0, bytes < 16 << 20 else { return [] }
        var pids = [Int32](repeating: 0, count: bytes / MemoryLayout<Int32>.stride + 256)
        let n = pids.withUnsafeMutableBytes { proc_listpids(kind, user, $0.baseAddress, Int32($0.count)) }
        return n > 0 ? pids.prefix(Int(n) / MemoryLayout<Int32>.stride).filter { $0 > 0 } : []
    }

    static func ownParent(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info)), user = getuid()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == user, info.pbi_ruid == user else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }
    static func use(_ pid: Int32) -> Use? {
        var info = rusage_info_v2()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        let at = mach_absolute_time()
        guard r == 0, info.ri_proc_start_abstime > 0, info.ri_proc_exit_abstime == 0 else { return nil }
        return Use(cpu: info.ri_user_time &+ info.ri_system_time, memory: info.ri_phys_footprint,
                   start: info.ri_proc_start_abstime, at: at)
    }
    /// The App a process belongs to (outermost bundle), or its executable's name. Never its arguments.
    static func name(path: String) -> String {
        // Bundled recognition engines can each hold a large model. Keep them distinct
        // from the Mac UI, including processes still running from a moved bundle.
        if let resources = path.range(of: "/Kitestring.app/Contents/Resources/Dictation/") {
            let relative = path[resources.upperBound...]
            if relative == "bin/whisper-server" { return "Kitestring · Whisper" }
            if relative == "bin/node" { return "Kitestring · Dictation" }
            if relative.hasPrefix("python/bin/python3"), !relative.dropFirst("python/bin/python3".count).contains("/") {
                return "Kitestring · ASR2"
            }
        }
        for part in path.split(separator: "/") where part.hasSuffix(".app") { return String(part.dropLast(4)) }
        return (path as NSString).lastPathComponent
    }
    static func path(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
    /// Rows by session (everything below its pane) or App; the busiest and the largest, at most `limit`.
    static func rows(_ list: [(pid: Int32, parent: Int32, name: String, cpu: Double, memory: UInt64)],
                     sessions: [Int32: String], limit: Int = 6, incomplete: Set<Int32> = []) -> [Row] {
        let parents = Dictionary(list.map { ($0.pid, $0.parent) }, uniquingKeysWith: { a, _ in a })
        func session(_ pid: Int32) -> String? {
            var current = pid, seen = 0
            while current > 1, seen < 64 {
                if let found = sessions[current] { return found }
                guard let next = parents[current] else { return nil }
                current = next; seen += 1
            }
            return nil
        }
        var groups: [String: Row] = [:]
        for p in list {
            let owner = session(p.pid)
            let key = owner.map { "s:" + $0 } ?? "a:" + p.name
            var row = groups[key] ?? Row(name: p.name, session: owner, cpu: 0, memory: 0)
            if incomplete.contains(p.pid) { row.complete = false }
            row.cpu += p.cpu
            let sum = row.memory.addingReportingOverflow(p.memory)
            row.memory = sum.overflow ? UInt64.max : sum.partialValue
            groups[key] = row
        }
        let all = groups.values.sorted { ($0.memory, $0.name) > ($1.memory, $1.name) }
        // What uses the CPU first, then what holds the memory.
        var out = Array(all.filter { $0.cpu >= 0.01 }.sorted { $0.cpu > $1.cpu }.prefix(limit / 2))
        for row in all where out.count < limit && !out.contains(row) { out.append(row) }
        return out
    }

    static func read(home: String, panes: [Int32: String], average: CPUHistory.Average? = nil, clean: Int64? = nil) -> [String: Any] {
        let cores = max(1, Int(sysctlInt("hw.logicalcpu") ?? Int64(ProcessInfo.processInfo.activeProcessorCount)))
        let first = processes().compactMap { pid in use(pid).map { (pid, $0) } }
        let t0 = ticks(), began = ProcessInfo.processInfo.systemUptime
        usleep(useconds_t(sampleSeconds * 1_000_000))
        let t1 = ticks(), seconds = ProcessInfo.processInfo.systemUptime - began
        var incomplete: Set<Int32> = []
        var names: [String: String] = [:]
        var list: [(pid: Int32, parent: Int32, name: String, cpu: Double, memory: UInt64)] = []
        list.reserveCapacity(first.count)
        for (pid, before) in first {
            // Check owner before reading a path and process lifetime afterwards.
            guard let parent = ownParent(pid), let path = path(pid), let after = use(pid),
                  before.start == after.start else { continue }
            let cpu = after.share(since: before, cores: cores)
            if cpu == nil { incomplete.insert(pid) }
            let label = names[path] ?? name(path: path)
            names[path] = label
            list.append((pid, parent, label, cpu ?? 0, after.memory))
        }
        var out: [String: Any] = ["cores": cores, "at": now()]
        var alerts: [String] = []
        if let t0, let t1, let share = share(t0, t1, seconds: seconds) {
            out["cpu_permille"] = permille(share)
            // The system's own processes, and those that came and went meanwhile, are in no row.
            let rest = share - list.reduce(0) { $0 + $1.cpu }
            if incomplete.isEmpty, rest >= 0.02 { out["cpu_rest"] = permille(rest) }
        }
        if let average { out["cpu_avg"] = ["permille": permille(average.share), "seconds": average.seconds] }
        if cpuBusy(average) { alerts.append("cpu") }
        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 {
            out["load_x100"] = load.map { Int(($0 * 100).rounded()) }
        }
        if let level = sysctlInt("kern.memorystatus_vm_pressure_level"), [1, 2, 4].contains(level) {
            if memoryTight(level: Int(level)) { alerts.append("memory") }
            if let total = sysctlInt("hw.memsize"), total > 0,
               let used = memoryUsed().flatMap({ Int64(exactly: $0) }), used > 0, used <= total {
                out["memory"] = ["total": total, "used": used, "pressure": Int(level)] as [String: Any]
            }
        }
        // statfs matches the disk page. Space that the OS might purge later is not free yet.
        let volume = Disk.space(home)
        if volume.total > 0, volume.free >= 0, volume.free <= volume.total {
            var disk = ["total": volume.total, "free": volume.free]
            if let clean, clean >= 0 { disk["clean"] = clean }
            out["disk"] = disk
            if diskLow(free: volume.free, total: volume.total) { alerts.append("disk") }
        }
        // 0.36.0: drives plugged in here, and the names of the shared ones mounted from elsewhere.
        let external = ExternalDrives.report()
        out["drives"] = external.drives
        out["linked"] = external.linked
        out["alerts"] = alerts
        out["top"] = rows(list, sessions: panes, incomplete: incomplete).map { row -> [String: Any] in
            var item: [String: Any] = ["name": row.name, "cpu_permille": permille(row.cpu), "memory": Int64(clamping: row.memory)]
            if !row.complete { item["cpu_complete"] = false }
            if let s = row.session { item["session"] = s }
            return item
        }
        return out
    }
    private static func permille(_ v: Double) -> Int { v.isFinite ? Int((min(max(v, 0), 1) * 1000).rounded()) : 0 }
}

public enum MachineStatusProbe {
    public static func read() -> [String: Any] { MachineStatus.read(home: NSHomeDirectory(), panes: [:]) }
    public static func diskLow(_ free: Int64, _ total: Int64) -> Bool { MachineStatus.diskLow(free: free, total: total) }
    public static func cpuBusy(_ share: Double, _ seconds: Int) -> Bool { MachineStatus.cpuBusy(.init(share: share, seconds: seconds)) }
    public static func name(_ path: String) -> String { MachineStatus.name(path: path) }
    public static func rows(_ list: [(pid: Int32, parent: Int32, name: String, cpu: Double, memory: UInt64)],
                            sessions: [Int32: String]) -> [(name: String, session: String?, cpu: Double, memory: UInt64)] {
        MachineStatus.rows(list, sessions: sessions).map { ($0.name, $0.session, $0.cpu, $0.memory) }
    }
}
