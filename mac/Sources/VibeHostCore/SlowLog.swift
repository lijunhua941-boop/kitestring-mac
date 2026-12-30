import Foundation

/// The helper's only log (0.12.0): requests that took longer than `thresholdMs`, one JSON line
/// each with the operation and the milliseconds, nothing else (no parameters, no content, no
/// session ids). Every RPC is a separate process, so a slow Mac-side path (a login shell in hello,
/// a whole transcript window, a dialog capture) was invisible: nothing recorded it anywhere.
/// state/slow-rpc.log, bounded: over `maxBytes` the newest half is kept. `vibeterm doctor` reports
/// how many entries it holds and the slowest of the last day.
enum SlowLog {
    /// `VIBETERM_SLOW_LOG_MS` overrides the threshold (tests: 0 records every request).
    static var thresholdMs: Int { ProcessInfo.processInfo.environment["VIBETERM_SLOW_LOG_MS"].flatMap(Int.init) ?? 200 }
    static let maxBytes = 256 * 1024
    static func file(_ paths: Paths) -> String { paths.state + "/slow-rpc.log" }
    static var enabled: Bool { ProcessInfo.processInfo.environment["VIBETERM_SLOW_LOG"] != "0" }

    static func note(op: String, since started: DispatchTime, paths: Paths) {
        let ms = Int((DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000)
        guard ms >= thresholdMs, enabled else { return }
        append(op: op, ms: ms, paths: paths)
    }
    static func append(op: String, ms: Int, at now: Date = Date(), paths: Paths) {
        let path = file(paths)
        let line = "{\"t\":\(Int(now.timeIntervalSince1970)),\"op\":\"\(op.filter { $0.isLetter || $0.isNumber || $0 == "_" })\",\"ms\":\(ms)}\n"
        // Only into a state directory that exists (a read-only request creates nothing).
        var dir = stat()
        guard stat(paths.state, &dir) == 0, (dir.st_mode & S_IFMT) == S_IFDIR else { return }
        let fd = open(path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        // Every helper process is a writer: the lock covers append and rotation, and rotation
        // keeps the inode (truncate + rewrite), so no entry is lost to a concurrent replacement.
        // Busy (another writer, or one stopped under a debugger): this entry is dropped rather
        // than making the reply wait — the only lock on the RPC path without a limit (0.16.1, E-5).
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        _ = line.utf8CString.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count - 1) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > maxBytes else { return }
        trim(fd, size: Int(info.st_size))
    }
    /// Keeps the newest half, on a line boundary, in place (the caller holds the lock).
    private static func trim(_ fd: Int32, size: Int) {
        var buffer = [UInt8](repeating: 0, count: size)
        let got = pread(fd, &buffer, size, 0)
        guard got > 0 else { return }
        var tail = buffer[max(0, got - maxBytes / 2)..<got]
        if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) { tail = tail[(newline + 1)...] }
        guard ftruncate(fd, 0) == 0 else { return }
        _ = tail.withUnsafeBufferPointer { pwrite(fd, $0.baseAddress, $0.count, 0) }
    }
    /// For doctor: entries in the file and the slowest of the last 24 hours (nil when none).
    static func summary(_ paths: Paths, now: Date = Date()) -> (entries: Int, slowest: (op: String, ms: Int)?) {
        guard let data = FileManager.default.contents(atPath: file(paths)) else { return (0, nil) }
        var entries = 0
        var slowest: (op: String, ms: Int)?
        let since = Int(now.timeIntervalSince1970) - 86_400
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let op = object["op"] as? String, let ms = object["ms"] as? Int, let t = object["t"] as? Int else { continue }
            entries += 1
            if t >= since, ms > (slowest?.ms ?? -1) { slowest = (op, ms) }
        }
        return (entries, slowest)
    }
}
