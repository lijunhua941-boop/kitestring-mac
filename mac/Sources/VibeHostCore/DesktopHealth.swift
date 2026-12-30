import Foundation
import Darwin

/// Written by the Mac App only. Pure observations, never authority to capture or post.
public struct DesktopHealth: Codable, Equatable {
    public enum Console: String, Codable { case unlocked, screen_locked, display_asleep, login_window, unknown }
    public static let currentInstance = UUID().uuidString
    let instance: String?
    let process: Int32
    /// A PID can be reassigned before a heartbeat expires.
    let processStart, processMicro: UInt64?
    let sampled: Date
    let screen, accessibility, posting, refused, frame, press: Bool
    let console: Console

    public init(screen: Bool, accessibility: Bool, posting: Bool, refused: Bool, console: Console,
                frame: Bool, press: Bool, now: Date = Date()) {
        instance = Self.currentInstance; self.process = getpid(); sampled = now
        let identity = ServerOriginRecord.identity(Int(getpid()))
        processStart = identity?.start; processMicro = identity?.micro
        self.screen = screen; self.accessibility = accessibility; self.posting = posting
        self.refused = refused; self.console = console; self.frame = frame; self.press = press
    }

    public func shouldReplace(_ old: DesktopHealth?) -> Bool {
        guard let old else { return true }
        return instance != old.instance || process != old.process ||
            processStart != old.processStart || processMicro != old.processMicro ||
            !(0..<10).contains(sampled.timeIntervalSince(old.sampled))
            || screen != old.screen || accessibility != old.accessibility || posting != old.posting
            || console != old.console || refused != old.refused || frame != old.frame || press != old.press
    }

    private static func file(_ directory: String) -> String { directory + "/preflight-v1.json" }
    static func privateDirectory(_ directory: String) -> Bool {
        var s = stat()
        return lstat(directory, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR && s.st_uid == getuid() && s.st_mode & 0o077 == 0
    }
    public func publish(_ directory: String) throws {
        // Never publish a new sample as if it had come from a legacy GUI
        // when identity could not be read. The App retries on its next tick.
        guard process == getpid(), processStart != nil, processMicro != nil,
              instance == Self.currentInstance else { throw CocoaError(.fileWriteUnknown) }
        guard Self.privateDirectory(directory) else { throw CocoaError(.fileWriteNoPermission) }
        let dest = Self.file(directory)
        let tmp = dest + "." + UUID().uuidString
        defer { unlink(tmp) }
        try JSONEncoder().encode(self).write(to: URL(fileURLWithPath: tmp), options: .withoutOverwriting)
        guard chmod(tmp, 0o600) == 0, rename(tmp, dest) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    public static func clear(_ directory: String) {
        if privateDirectory(directory) { unlink(file(directory)) }
    }

    /// No IPC, wake, TCC, unbounded file read or device-to-device clock comparison.
    public static func report(_ directory: String, now: Date = Date()) -> [String: String] {
        let unknown = ["state": "unavailable"]
        if DesktopWake.isMarker(directory + "/listen_failed") { return ["state": "listener_failed"] }
        guard DesktopWake.isMarker(directory + "/enabled") else { return ["state": "off"] }
        guard privateDirectory(directory) else { return unknown }
        let fd = open(file(directory), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return unknown }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid(),
              s.st_nlink == 1, s.st_mode & 0o077 == 0, (1...1024).contains(s.st_size) else { return unknown }
        var data = Data(count: Int(s.st_size))
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard n == data.count, let h = try? JSONDecoder().decode(Self.self, from: data),
              let live = ServerOriginRecord.identity(Int(h.process)) else { return unknown }
        if h.processStart != nil || h.processMicro != nil {
            guard h.processStart == live.start, h.processMicro == live.micro else { return unknown }
        } else {
            // The GUI might still be an older build during an update. Even
            // then its process must have existed when it took the reading.
            guard Double(live.start) + Double(live.micro) / 1e6 <= h.sampled.timeIntervalSince1970 else { return unknown }
        }
        let age = now.timeIntervalSince(h.sampled)
        guard (0..<25).contains(age), DesktopWake.isMarker(directory + "/enabled") else { return unknown }
        var report = ["state":"listening", "console":h.console.rawValue, "age":String(Int(age)),
                "screen": h.screen ? "yes":"no", "ax": h.accessibility ? "yes":"no", "post": h.posting ? "yes":"no",
                "refused": h.refused ? "yes":"no", "frame": h.frame ? "yes":"no", "press": h.press ? "yes":"no"]
        if let id = h.instance, UUID(uuidString: id) != nil { report["instance"] = id }
        return report
    }
}
