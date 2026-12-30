import Darwin
import Foundation

/// One live exchange between the authenticated helper and the menu-bar process.
/// Never a queued job. An unlinked file descriptor can only answer its original caller.
public enum DesktopRepair {
    public enum Action: String, Codable, Sendable { case resume, restart, screen, accessibility }
    public enum Outcome: String, Codable, Sendable {
        case resumed, restarting, settings, changed, busy, cooldown, disabled, failed, unconfirmed
    }

    private struct Message: Codable {
        let action: Action
        let instance: String?
        var result: Outcome?
        let id: UUID
        let issued: Date
        let sender: Int32
    }
    private static let path = "/repair-v1"
    private static func safe(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
            && info.st_nlink == 1 && info.st_mode & 0o077 == 0 && (0...1024).contains(info.st_size)
    }
    private static func readMessage(_ fd: Int32) -> Message? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = pread(fd, &buffer, 1024, 0)
        guard count > 0 else { return nil }
        return try? JSONDecoder().decode(Message.self, from: Data(buffer.prefix(count)))
    }
    private static func writeMessage(_ message: Message, _ fd: Int32) -> Bool {
        guard let data = try? JSONEncoder().encode(message), data.count <= 1024, ftruncate(fd, 0) == 0 else { return false }
        return data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) == $0.count }
    }

    /// No remote paths, shell commands, TCC database writes, or choice of launch target.
    static func request(_ action: Action, instance: String?, paths: Paths) -> Outcome {
        let env = ProcessInfo.processInfo.environment
        return exchange(action, instance: instance, directory: paths.state + "/desktop") {
            guard let bundle = DesktopWake.locatedApp(Installer(home: paths.home), environment: env) else { return false }
            return DesktopWake.systemOpener(env)(bundle)
        }
    }

    public static func exchange(_ action: Action, instance: String?, directory: String,
                                wake: () -> Bool) -> Outcome {
        guard DesktopHealth.privateDirectory(directory) else { return .disabled }
        let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let gate = open(directory + path + ".lock", flags | O_CREAT, 0o600)
        guard gate >= 0 else { return .failed }
        defer { close(gate) }
        guard safe(gate), flock(gate, LOCK_EX | LOCK_NB) == 0 else { return .busy }
        let health = DesktopHealth.report(directory)
        switch health["state"] {
        case "off": return .disabled
        case "listening":
            guard action != .resume, let instance, health["instance"] == instance else { return .changed }
        default:
            guard action == .resume, instance == nil else { return .changed }
            // Use the gate's normal quiet wake only for a locally enabled service.
            // A running process with listen_failed retries from its existing grant timer.
            // Throttle repeated launches (including across separate SSH processes).
            // Reading the control lock does not touch mtime. Empty on first use.
            var st = stat()
            guard fstat(gate, &st) == 0 else { return .failed }
            let since = Date().timeIntervalSince1970 - Double(st.st_mtimespec.tv_sec)
            if st.st_size > 0, (0..<30).contains(since) { return .cooldown }
            var mark: UInt8 = 1
            guard pwrite(gate, &mark, 1, 0) == 1 else { return .failed }
            if health["state"] == "unavailable" {
                guard DesktopWake.isMarker(directory + "/enabled"), wake() else { return .failed }
            }
        }

        let file = directory + path
        // Under the single writer lock, remove only an abandoned regular mailbox.
        if DesktopWake.isMarker(file) { unlink(file) }
        let fd = open(file, flags | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return .failed }
        defer { unlink(file); close(fd) }
        let message = Message(action: action, instance: instance, id: UUID(), issued: Date(), sender: getpid())
        guard safe(fd), writeMessage(message, fd) else { return .failed }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if let response = readMessage(fd), response.id == message.id, let result = response.result { return result }
            usleep(75_000)
        }
        return .unconfirmed
    }

    /// Called on the existing grant timer only while the owner's switch is on.
    @MainActor public static func poll(_ directory: String, instance: String,
                                      handle: (Action) -> Outcome) {
        guard DesktopHealth.privateDirectory(directory) else { return }
        let fd = open(directory + path, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard safe(fd), flock(fd, LOCK_EX | LOCK_NB) == 0,
              var request = readMessage(fd), request.result == nil,
              request.sender > 1, kill(request.sender, 0) == 0,
              (0..<6).contains(Date().timeIntervalSince(request.issued)),
              safe(fd), ftruncate(fd, 0) == 0 else { return }
        let current = request.action == .resume ? request.instance == nil : request.instance == instance
        request.result = current ? handle(request.action) : .changed
        _ = writeMessage(request, fd)
    }
}
