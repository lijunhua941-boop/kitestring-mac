import CryptoKit
import Darwin
import Foundation

/// One header and one file over the dedicated transfer connection. Reading the next bounded
/// chunk only after the previous write completes preserves backpressure all the way to SSH.
enum Inbox {
    static let maxBytes = 200 * 1024 * 1024
    static let keepDays = 14
    static func root(_ paths: Paths) -> String { paths.state + "/inbox" }

    static func safeName(_ raw: String) -> String {
        var out = ""
        for scalar in (raw as NSString).lastPathComponent.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || "/:\\".unicodeScalars.contains(scalar) { continue }
            if CharacterSet.whitespaces.contains(scalar) || "\"'`$;&|<>*?()[]{}!#".unicodeScalars.contains(scalar) { out += "-" }
            else { out.unicodeScalars.append(scalar) }
        }
        while out.contains("..") { out = out.replacingOccurrences(of: "..", with: "-") }
        out = String(out.drop(while: { $0 == "." || $0 == "-" }))
        let ext = (out as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 40 ? "" : "." + ext
        // NAME_MAX counts bytes, not Characters (one emoji may contain many UTF-8 scalars).
        var stem = ""
        for character in (out as NSString).deletingPathExtension {
            guard stem.utf8.count + String(character).utf8.count <= 180 - suffix.utf8.count else { break }
            stem.append(character)
        }
        return (stem.isEmpty ? "file" : stem) + suffix
    }

    static func destination(root: String, date: Date) -> (path: String, time: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let dir = root + "/" + formatter.string(from: date)
        formatter.dateFormat = "HHmmss"
        return (dir, formatter.string(from: date))
    }

    static func directory(root: String, date: Date) throws -> (path: String, time: String) {
        let result = destination(root: root, date: date)
        try makeDir(root); try makeDir(result.path)
        return result
    }

    /// Read-only preflight for doctor: check today's directory or its nearest existing parent.
    /// Never create a test file or change permissions just to diagnose a failed upload.
    static func inspectionError(root: String) -> HostError? {
        var path = destination(root: root, date: Date()).path
        var info = stat()
        while stat(path, &info) != 0 {
            guard errno == ENOENT else { return diskError(errno) }
            let parent = (path as NSString).deletingLastPathComponent
            guard parent != path else { return diskError() }
            path = parent
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, access(path, W_OK | X_OK) == 0 else {
            return diskError(EACCES)
        }
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
           (attributes[.systemFreeSize] as? NSNumber)?.uint64Value == 0 { return diskError(ENOSPC) }
        return nil
    }

    /// link(2) publishes the completed file without ever replacing a concurrent upload. Each
    /// writer owns a unique .part; no lock is held while receiving or writing the body.
    static func publish(_ temp: String, directory: String, time: String, name: String) throws -> String {
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for n in 1...999 {
            let path = directory + "/" + time + "-" + stem + (n == 1 ? "" : "-\(n)") + (ext.isEmpty ? "" : "." + ext)
            if link(temp, path) == 0 { return path }
            if errno != EEXIST { throw diskError() }
        }
        throw HostError("internal", "收件目录里同名文件过多")
    }

    static func diskError(_ code: Int32 = errno) -> HostError {
        // Stable codes, so the phone can say what to do (its own localized text).
        switch code {
        case ENOSPC, EDQUOT: return HostError("disk_full", "Mac 磁盘空间不足，请释放空间后重试", "host")
        case EACCES, EPERM, EROFS: return HostError("inbox_unwritable", "无法写入收件目录，请在 Mac 上检查文件权限", "host")
        default: return HostError("internal", "磁盘写入失败", "host")
        }
    }

    /// Foundation wraps mkdir failures in Cocoa errors. Preserve the actionable disk/permission
    /// reason just as we do for open/write/fsync/link, including nested POSIX errors.
    static func diskError(_ error: Error) -> HostError {
        var current = error as NSError
        for _ in 0..<8 {
            if current.domain == NSPOSIXErrorDomain { return diskError(Int32(current.code)) }
            if current.domain == NSCocoaErrorDomain {
                if current.code == NSFileWriteOutOfSpaceError { return diskError(ENOSPC) }
                if [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains(current.code) { return diskError(EACCES) }
            }
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = underlying
        }
        return HostError("internal", "无法写入收件目录", "host")
    }

    /// A cheap timestamp check instead of enumerating the inbox on every upload. An interrupted
    /// process can leave a .part; old day directories still expire after keepDays.
    static func prune(root: String, now: Date = Date()) {
        let fd = open(root + "/.prune.lock", O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return }
        defer { _ = close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { _ = flock(fd, LOCK_UN) }
        var info = stat()
        if fstat(fd, &info) == 0, info.st_size > 0,
           now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) < 3600 { return }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; f.isLenient = false
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86400)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            guard let day = f.date(from: name), f.string(from: day) == name, day < cutoff else { continue }
            try? FileManager.default.removeItem(atPath: root + "/" + name)
        }
        var marker: UInt8 = 1
        _ = write(fd, &marker, 1)
    }
}

struct InboxInput {
    let fd: Int32
    private var buffered = Data()
    /// Optional limits (remote files): no byte for `idle` milliseconds, or past `deadline`
    /// (system uptime), ends the transfer as incomplete instead of waiting forever.
    var idle: Int32 = -1
    var deadline: TimeInterval?
    init(fd: Int32) { self.fd = fd }
    mutating func read(_ count: Int) throws -> Data {
        if !buffered.isEmpty {
            let data = Data(buffered.prefix(count)); buffered.removeFirst(data.count); return data
        }
        if idle >= 0 || deadline != nil {
            var wait = idle
            if let deadline {
                let left = deadline - ProcessInfo.processInfo.systemUptime
                guard left > 0 else { throw HostError("incomplete", "传输超时", "host") }
                wait = wait < 0 ? Int32(min(left * 1000, Double(Int32.max))) : min(wait, Int32(min(left * 1000, Double(Int32.max))))
            }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var ready: Int32
            repeat { ready = poll(&p, 1, max(1, wait)) } while ready < 0 && errno == EINTR
            guard ready > 0 else { throw HostError("incomplete", "传输超时", "host") }
        }
        var data = Data(count: count)
        let size = try data.withUnsafeMutableBytes { bytes -> Int in
            while true {
                let n = Darwin.read(fd, bytes.baseAddress, bytes.count)
                if n >= 0 { return n }
                if errno != EINTR { throw HostError("incomplete", "传输中断，请重试") }
            }
        }
        data.count = size
        return data
    }
    mutating func header() throws -> [String: Any] {
        var data = Data()
        while data.count <= 4096 {
            let chunk = try read(4097 - data.count)
            if chunk.isEmpty { break }
            if let newline = chunk.firstIndex(of: 10) {
                data.append(chunk[..<newline]); buffered = Data(chunk[chunk.index(after: newline)...])
                if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return object }
                break
            }
            data.append(chunk)
        }
        throw HostError("bad_request", "文件头格式错误")
    }
}

extension HostService {
    func put() -> Int32 {
        var language = HostLanguage.zh   // the header's `lang` (0.13.0)
        do {
            _ = setpriority(PRIO_PROCESS, 0, 10)
            _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_THROTTLE)
            var input = InboxInput(fd: STDIN_FILENO)
            let object = try input.header()
            language = HostLanguage.rpc(object["lang"] as? String)
            guard jsonInteger(object["v"]) == 1 else { throw HostError("unsupported_version", "不支持的协议版本") }
            guard let name = object["name"] as? String, let size = jsonInteger(object["size"]), let digest = object["sha256"] as? String,
                  digest.range(of: "\\A[0-9a-f]{64}\\z", options: .regularExpression) != nil else {
                throw HostError("bad_request", "缺少文件名、大小或校验值")
            }
            guard (0...Inbox.maxBytes).contains(size) else { throw HostError("too_large", "文件超过 \(Inbox.maxBytes / 1024 / 1024) MB") }
            let root = Inbox.root(paths)
            let destination = try Inbox.directory(root: root, date: Date())
            Inbox.prune(root: root)
            let temp = destination.path + "/" + uuid() + ".part"
            let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw Inbox.diskError() }
            defer { _ = close(fd); _ = unlink(temp) }
            var hasher = SHA256(), received = 0
            while received < size {
                let chunk = try input.read(min(256 * 1024, size - received))
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                try writeAll(chunk, to: fd, onError: Inbox.diskError)
                received += chunk.count
            }
            guard received == size else { throw HostError("incomplete", "传输中断（收到 \(received) / \(size) 字节）") }
            guard try input.read(1).isEmpty else { throw HostError("bad_request", "文件大小与文件头不符") }
            let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == digest else { throw HostError("checksum_mismatch", "文件校验失败，请重试") }
            guard fsync(fd) == 0 else { throw Inbox.diskError() }
            let path = try Inbox.publish(temp, directory: destination.path, time: destination.time, name: Inbox.safeName(name))
            emitJSON(["v": 1, "ok": true, "result": ["path": path, "size": size]])
        } catch {
            let e = error as? HostError ?? Inbox.diskError(error)
            emitJSON(["v": 1, "ok": false, "error": ["code": e.code, "message": HostText.error(e, language), "layer": e.layer]])
        }
        return 0
    }
}
