import Foundation

/// Build 97 (docs/DESKTOP.md §6): the desktop service's log on disk, for diagnosing a session
/// after the fact. Content-free by contract: the service logs counts, timings, outcomes, error
/// codes and window ids at most, never a title, typed text, clipboard or password (the unlock
/// test checks the last). The file is 0600 in a 0700 directory; past `maxBytes` it moves to
/// `<name>.1` (the one before is replaced), so at most about 2 × `maxBytes` stay.
public final class DesktopLogFile: @unchecked Sendable {
    public static var defaultPath: String { NSHomeDirectory() + "/Library/Logs/Kitestring/desktop.log" }

    public let path: String
    private let maxBytes: Int
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var size = 0
    private let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public init(path: String = DesktopLogFile.defaultPath, maxBytes: Int = 1 << 20) {
        self.path = path; self.maxBytes = max(4096, maxBytes)
    }

    deinit { if fd >= 0 { close(fd) } }

    /// One line, time-stamped; failures to write are ignored (logging never stops the service).
    public func write(_ line: String) {
        let text = stamp.string(from: Date()) + " " + line.replacingOccurrences(of: "\n", with: " ") + "\n"
        let bytes = Array(text.utf8)
        lock.lock(); defer { lock.unlock() }
        if fd < 0 { open() }
        guard fd >= 0 else { return }
        if size + bytes.count > maxBytes { rotate() }
        guard fd >= 0 else { return }
        let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if n > 0 { size += n }
    }

    private func open() {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        fd = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        fchmod(fd, 0o600)
        var st = stat()
        size = fstat(fd, &st) == 0 ? Int(st.st_size) : 0
    }

    private func rotate() {
        if fd >= 0 { close(fd); fd = -1 }
        rename(path, path + ".1")
        chmod(path + ".1", 0o600)
        open()
    }
}
