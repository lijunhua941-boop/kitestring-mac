import CryptoKit
import Darwin
import Foundation
import ServiceManagement
import VibeHostCore

/// 本机听写 (docs/DECISIONS.md 5.19): the dictation service this App carries in
/// Contents/Resources/Dictation (scripts/build_dictation_runtime.sh), its models downloaded when the
/// user turns it on into ~/Library/Application Support/Kitestring/Dictation/models, three login
/// agents (Contents/Library/LaunchAgents, started by kite-dictation) on 127.0.0.1, and the phone
/// told to use it (the helper's dictation.json). A dictation service this App did not start (on
/// 3005, DictationMenu's) is left alone. Each outside part sits behind a protocol for the tests.

/// One model of Dictation/manifest.json.
struct DictationAsset: Decodable, Equatable {
    let id: String
    let title: String
    let url: URL
    let size: Int64
    let sha256: String
    /// "none" (the file is the model), "zip" or "tar.bz2".
    let unpack: String
    let file: String
    /// Relative to the models folder; there once the model is in place.
    let check: String
    // Relative to the archive's single top-level directory. A CoreML header
    // alone is just 319 bytes and can survive a failed 1.2 GB extraction.
    var unpackedSizes: [String: Int64]? = nil

    private static func relative(_ name: String) -> Bool {
        !name.utf8.contains(0) && name.components(separatedBy: "/").allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    var root: String { check.components(separatedBy: "/")[0] }
    var valid: Bool {
        guard size > 0, size <= 128 * 1024 * 1024 * 1024, Self.relative(file), !file.contains("/"),
              Self.relative(check) else { return false }
        if unpack == "none" { return unpackedSizes == nil }
        guard ["zip", "tar.bz2"].contains(unpack), check.contains("/") else { return false }
        return unpackedSizes?.allSatisfy { Self.relative($0.key) && $0.value > 0 } ?? true
    }

    func present(in directory: String) -> Bool {
        func intact(_ name: String, size: Int64?) -> Bool {
            let names = name.components(separatedBy: "/")
            var path = directory, info = stat()
            for parent in names.dropLast() {
                path += "/" + parent
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
            }
            guard lstat(directory + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0 else { return false }
            return size.map { info.st_size == $0 } ?? true
        }
        guard valid, intact(check, size: unpack == "none" ? size : nil) else { return false }
        return unpackedSizes?.allSatisfy { intact(root + "/" + $0.key, size: $0.value) } ?? true
    }
}

struct DictationManifest: Decodable {
    let models: [DictationAsset]
    var totalSize: Int64 { models.reduce(0) { $0 + $1.size } }
    var valid: Bool {
        guard (1...256).contains(models.count), models.allSatisfy(\.valid),
              Set(models.map(\.file)).count == models.count, Set(models.map(\.check)).count == models.count else { return false }
        // An archive swaps its entire top-level directory. No other model may own a file under it.
        return models.filter { $0.unpack != "none" }.allSatisfy { archive in
            models.filter { $0.root == archive.root }.count == 1
        }
    }
    static func load(_ path: String) -> DictationManifest? {
        guard let data = FileManager.default.contents(atPath: path),
              let value = try? JSONDecoder().decode(DictationManifest.self, from: data), value.valid else { return nil }
        return value
    }
}

/// Where everything is.
struct DictationLayout {
    /// The runtime inside the App (read-only, signed).
    let runtime: String
    /// The user's models, data and settings.
    let home: String
    var manifestPath: String { runtime + "/manifest.json" }
    var models: String { home + "/models" }
    var downloads: String { home + "/downloads" }
    var data: String { home + "/data" }
    /// {"enabled": Bool, "runtime": VERSION, "phone"?: true}: what the App turned on, with which
    /// runtime, and (build 109) whether the phone is still to be pointed at it once it answers.
    var statePath: String { home + "/state.json" }
    var logs: String

    static func standard(bundlePath: String, home: String = NSHomeDirectory()) -> DictationLayout {
        DictationLayout(runtime: bundlePath + "/Contents/Resources/Dictation",
                        home: home + "/Library/Application Support/Kitestring/Dictation",
                        logs: home + "/Library/Logs/Kitestring")
    }
    var bundled: Bool { FileManager.default.isExecutableFile(atPath: runtime + "/bin/kite-dictation") && FileManager.default.fileExists(atPath: manifestPath) }
    var runtimeVersion: String {
        ((try? String(contentsOfFile: runtime + "/VERSION", encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func installed(_ asset: DictationAsset) -> Bool { asset.present(in: models) }

    func checkModelDirectories() throws {
        for dir in [models, downloads] {
            var info = stat()
            if lstat(dir, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else { throw DictationError.modelLocation }
            } else if errno != ENOENT { throw DictationError.modelLocation }
        }
    }

    /// Serialize mutation across app instances, including interrupted-upgrade recovery.
    func lockModels() throws -> Int32 {
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(home + "/.models.lock", O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw DictationError.modelBusy }
        return fd
    }

    struct State: Codable, Equatable {
        var enabled: Bool
        var runtime: String
        /// Build 109 (M3): turned on, the phone not yet pointed at it (it has not answered yet).
        /// Absent in files of earlier versions: nothing pending.
        var phone: Bool? = nil
    }
    func readState() -> State? {
        guard let data = FileManager.default.contents(atPath: statePath) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }
    func writeState(_ state: State) throws {
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(state)
        try data.write(to: URL(fileURLWithPath: statePath), options: .atomic)
    }
}

/// The three processes, in the order they start.
enum DictationRole: String, CaseIterable {
    case whisper, asr2, service
    var port: Int { switch self { case .service: 3005; case .whisper: 3008; case .asr2: 3010 } }
    /// Contents/Library/LaunchAgents/<bundle id>.dictation.<role>.plist (written by the App's build).
    func plistName(_ bundleID: String) -> String { "\(bundleID).dictation.\(rawValue).plist" }
    func label(_ bundleID: String) -> String { "\(bundleID).dictation.\(rawValue)" }
}

protocol DictationAgentService {
    func status(_ role: DictationRole) -> SMAppService.Status
    func register(_ role: DictationRole) throws
    func unregister(_ role: DictationRole) throws
    /// Starts the process again (a new runtime after an App update).
    func restart(_ role: DictationRole) -> Bool
    func openSettings()
}

struct SystemDictationAgents: DictationAgentService {
    let bundleID: String
    func service(_ role: DictationRole) -> SMAppService { SMAppService.agent(plistName: role.plistName(bundleID)) }
    func status(_ role: DictationRole) -> SMAppService.Status { service(role).status }
    func register(_ role: DictationRole) throws { try service(role).register() }
    func unregister(_ role: DictationRole) throws { try service(role).unregister() }
    func restart(_ role: DictationRole) -> Bool {
        let args = ["kickstart", "-k", "gui/\(getuid())/\(role.label(bundleID))"]
        guard let result = try? VibeHostCore.command("/bin/launchctl", args, timeout: 12, outputLimit: 32768) else { return false }
        return result.exitedNormally && result.code == 0
    }
    func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// What answers on the loopback ports.
protocol DictationProbe {
    /// GET /dictate/health on 3005: nil when nothing answers; else the polish engine it uses (nil:
    /// neither Claude Code nor Codex, recognition only).
    func service() -> (up: Bool, polish: PolishEngine?)?
    /// Something accepts connections on the port.
    func listening(_ port: Int) -> Bool
    /// The named engine's health response, never just a page on its port.
    func engineReady(_ role: DictationRole) -> Bool
}

struct LoopbackProbe: DictationProbe {
    private final class LocalOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()
    func get(_ port: Int, _ path: String, timeout: TimeInterval = 2) -> Data? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        let task = Self.session.dataTask(with: request) { data, response, error in
            if error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data, data.count <= 65536 { box.set(data) }
            done.signal()
        }
        task.resume()
        if done.wait(timeout: .now() + timeout) == .timedOut { task.cancel(); return nil }
        return box.get()
    }
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
        func get() -> Data? { lock.lock(); defer { lock.unlock() }; return data }
    }
    func service() -> (up: Bool, polish: PolishEngine?)? {
        get(3005, "/dictate/health").flatMap(Self.serviceAnswer)
    }
    private static func flag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
    static func serviceAnswer(_ data: Data) -> (up: Bool, polish: PolishEngine?)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              flag(object["ok"]) == true else { return nil }
        let dependencies = object["dependencies"] as? [String: Any]
        let whisper = (dependencies?["whisper"] as? [String: Any])?["status"] as? String
        // A generic {"ok":true} from an unrelated listener does not identify a dictation service.
        guard whisper != nil || object.keys.contains("polishEngine") || object.keys.contains("asr2") else { return nil }
        let ready = object["ready"].map { flag($0) == true } ?? (whisper == "ready")
        return (ready, PolishEngine.of(health: object))
    }
    func listening(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&p, 1, 250) > 0 else { return false }
        var code: Int32 = 0
        var count = socklen_t(MemoryLayout.size(ofValue: code))
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &count) == 0 && code == 0
    }
    static func engineAnswer(_ role: DictationRole, _ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        switch role {
        case .whisper: return object["status"] as? String == "ok"
        case .asr2: return flag(object["ok"]) == true && object["engine"] as? String == "qwen3_asr"
        case .service: return serviceAnswer(data)?.up == true
        }
    }
    func engineReady(_ role: DictationRole) -> Bool {
        guard let data = get(role.port, role == .service ? "/dictate/health" : "/health") else { return false }
        return Self.engineAnswer(role, data)
    }
}

/// The phone's side: the helper's dictation.json (VibeHostCore).
protocol DictationEndpoint {
    /// The phone's voice input goes to this Mac's own service (127.0.0.1, the helper's default port).
    var usesLocal: Bool { get }
    /// Any endpoint at all is set (this Mac's or another's).
    var configured: Bool { get }
    func useLocal() throws
    func off() throws
}

/// What the window shows.
/// What polishes the recognised text (the dictation service, 2026-11-16): the user's own
/// Claude Code or Codex on this Mac.
enum PolishEngine: String, Equatable {
    case claude, codex

    /// From the service's health answer. `dependencies.claude` is the polish engine whichever it
    /// is (`missing`: none); `polishEngine` names it. A service before Codex has no
    /// `polishEngine`: it only knew Claude Code.
    static func of(health object: [String: Any]) -> PolishEngine? {
        let status = ((object["dependencies"] as? [String: Any])?["claude"] as? [String: Any])?["status"] as? String
        if status == "missing" { return nil }
        guard object.keys.contains("polishEngine") else { return status == nil ? nil : .claude }
        return (object["polishEngine"] as? String).flatMap(PolishEngine.init(rawValue:))
    }
}

enum DictationPhase: Equatable {
    case checking
    case otherNotReady
    case incomplete
    case missingModels
    /// This App carries no runtime (a development build).
    case notBundled
    /// An Intel Mac: the runtime is Apple silicon only.
    case needsAppleSilicon
    /// Something this App did not start answers on 3005 (another install): left alone.
    case otherService
    /// A port it needs is taken by another program.
    case portTaken(Int)
    case off(modelsReady: Bool)
    case needsApproval
    /// Turned on; not every process answers yet (the first start compiles the model for the
    /// Neural Engine and can take minutes).
    case starting
    case on(polish: PolishEngine?)
}

struct DictationStatus {
    let layout: DictationLayout
    let agents: DictationAgentService
    let probe: DictationProbe
    let appleSilicon: Bool

    var manifest: DictationManifest? { DictationManifest.load(layout.manifestPath) }
    var modelsReady: Bool { manifest.map { $0.models.allSatisfy(layout.installed) } ?? false }
    var registered: Bool { DictationRole.allCases.contains { agents.status($0) == .enabled || agents.status($0) == .requiresApproval } }

    func phase() -> DictationPhase {
        guard layout.bundled else { return .notBundled }
        guard appleSilicon else { return .needsAppleSilicon }
        let statuses = DictationRole.allCases.map(agents.status)
        if (statuses.contains(.requiresApproval) || statuses.contains(.enabled)) && !modelsReady { return .missingModels }
        if statuses.contains(.requiresApproval) { return .needsApproval }
        if statuses.contains(.enabled) {
            guard statuses.allSatisfy({ $0 == .enabled }) else { return .incomplete }
            guard let s = probe.service(), s.up,
                  probe.engineReady(.whisper), probe.engineReady(.asr2) else { return .starting }
            return .on(polish: s.polish)
        }
        // None of ours runs: whatever answers on these ports belongs to someone else.
        if let service = probe.service() { return service.up ? .otherService : .otherNotReady }
        if let port = DictationRole.allCases.map(\.port).first(where: probe.listening) { return .portTaken(port) }
        return .off(modelsReady: modelsReady)
    }

    /// Bytes still to download, and the free space needed for them (archives unpack beside
    /// themselves before they are deleted).
    func download() -> (remaining: Int64, needed: Int64) {
        let missing = (manifest?.models ?? []).filter { !layout.installed($0) }
        let remaining = missing.reduce(0) { $0 + $1.size }
        return (remaining, missing.isEmpty ? 0 : remaining * 2 + 512 * 1024 * 1024)
    }
}

enum DictationError: Error, Equatable {
    case checksum(String)
    case unpack(String)
    case missingAfterUnpack(String)
    case cancelled
    case notReady
    case stillEnabled
    case stillRegistered
    case modelBusy
    case modelLocation
    case missingModels
}

/// Downloads, checks and unpacks the models one after another. `progress(done, total)` in bytes.
/// Build 109 (M2): a model of `parallelMinimum` bytes or more comes over `connections` ranged
/// requests at once (ParallelDownload: resumable across restarts, the same fixed URL and SHA-256
/// check); a server without ranges, and the small files, in one stream as before.
final class DictationDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let layout: DictationLayout
    var connections = 8
    var segmentSize: Int64 = 64 * 1024 * 1024
    var parallelMinimum: Int64 = 16 * 1024 * 1024
    /// First retry delay of a ranged segment (tests shorten it).
    var parallelRetryDelay: TimeInterval = 1
    /// For the ranged downloads (tests give one with a stub protocol).
    var parallelConfiguration: URLSessionConfiguration = ParallelDownload.defaultConfiguration()
    private var parallel: ParallelDownload?
    private let configuration: URLSessionConfiguration
    /// Includes CoreML extraction on slow external drives.
    var extractionTimeout: TimeInterval = 30 * 60
    private var finished: ((Result<URL, Error>) -> Void)?
    private var onBytes: ((Int64) -> Void)?
    private var task: URLSessionDownloadTask?
    private let lock = NSLock()
    private var cancelled = false
    /// Progress goes out every 4 MB, not for every chunk the network delivers.
    private var reported: Int64 = 0

    /// `stubbed`: tests' session configuration (a stand-in server) for both kinds of download.
    init(layout: DictationLayout, stubbed: URLSessionConfiguration? = nil) {
        self.layout = layout
        let config = (stubbed?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 6 * 3600
        config.waitsForConnectivity = true
        self.configuration = config
        super.init()
        if let stubbed { parallelConfiguration = stubbed }
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    private func checkCancellation() throws {
        if isCancelled { throw DictationError.cancelled }
    }

    func cancel() {
        lock.lock(); cancelled = true; let t = task; let p = parallel; lock.unlock()
        t?.cancel()
        p?.cancel()
    }

    enum Stage: Equatable { case downloading, installing }

    /// Phases belong to each asset. Cached archives start directly at
    /// verification, regardless of bytes left in other downloads.
    func run(_ assets: [DictationAsset], stage: (Stage) -> Void = { _ in },
             progress: @escaping (Int64, Int64) -> Void) throws {
        try checkCancellation()
        guard DictationManifest(models: assets).valid else { throw DictationError.notReady }
        let fd = try layout.lockModels()
        defer { close(fd) }
        try layout.checkModelDirectories()
        let fm = FileManager.default
        for dir in [layout.models, layout.downloads] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // A crash after the swap can leave the previous directory and a
        // multi-GB archive. Clean only our scratch names under the lock.
        for asset in assets {
            if asset.unpack != "none" { try? fm.removeItem(atPath: staging(asset)) }
            if layout.installed(asset) { cleanDownload(asset) }
        }
        for name in (try? fm.contentsOfDirectory(atPath: layout.downloads)) ?? [] where name.hasPrefix(".incoming-") {
            if UUID(uuidString: String(name.dropFirst(".incoming-".count))) != nil {
                _ = unlink(layout.downloads + "/" + name)
            }
        }
        let todo = assets.filter { !layout.installed($0) }
        let total = todo.reduce(0) { $0 + $1.size }
        var done: Int64 = 0
        for asset in todo {
            try checkCancellation()
            let archive = layout.downloads + "/" + asset.file
            if fm.fileExists(atPath: archive) { stage(.installing) }
            if try !verified(archive, asset) {
                try checkCancellation()
                stage(.downloading)
                guard unlink(archive) == 0 || errno == ENOENT else { throw DictationError.modelLocation }
                let base = done
                let part = archive + ".part"
                let report: (Int64) -> Void = { progress(base + max(0, min(asset.size, $0)), total) }
                if try fetchRanged(asset, part: part, progress: report) {
                    try fm.moveItem(atPath: part, toPath: archive)
                    _ = unlink(part + ".json")
                } else {
                    let temp = try fetch(asset.url, bytes: report)
                    defer { _ = unlink(temp.path) }
                    try checkCancellation()
                    try fm.moveItem(at: temp, to: URL(fileURLWithPath: archive))
                }
                stage(.installing)
                try checkCancellation()
                guard try verified(archive, asset) else {
                    _ = unlink(archive)
                    throw DictationError.checksum(asset.title)
                }
            }
            try unpack(asset, archive: archive)
            cleanDownload(asset)
            done += asset.size
            progress(done, total)
        }
        _ = rmdir(layout.downloads)
        try checkCancellation()
    }

    private func verified(_ path: String, _ asset: DictationAsset) throws -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == asset.size else { return false }
        return try Self.sha256(of: path, check: checkCancellation) == asset.sha256
    }

    private func cleanDownload(_ asset: DictationAsset) {
        for suffix in ["", ".part", ".part.json"] { _ = unlink(layout.downloads + "/" + asset.file + suffix) }
    }

    private func staging(_ asset: DictationAsset) -> String { layout.downloads + "/.extract-" + asset.file }

    func unpack(_ asset: DictationAsset, archive: String) throws {
        try checkCancellation()
        let fm = FileManager.default
        switch asset.unpack {
        case "none":
            let target = layout.models + "/" + asset.check
            var parent = layout.models
            for name in asset.check.components(separatedBy: "/").dropLast() {
                parent += "/" + name
                var info = stat()
                if mkdir(parent, 0o700) != 0 {
                    guard errno == EEXIST, lstat(parent, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                        throw DictationError.unpack(asset.title)
                    }
                }
            }
            // The old file stays in place until the complete replacement is ready.
            try checkCancellation()
            guard rename(archive, target) == 0 else { throw DictationError.unpack(asset.title) }
        case "zip", "tar.bz2":
            let stage = staging(asset)
            try fm.createDirectory(atPath: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(atPath: stage) }
            let tool = asset.unpack == "zip" ? "/usr/bin/ditto" : "/usr/bin/tar"
            let args = asset.unpack == "zip" ? ["-x", "-k", archive, stage] : ["-xjf", archive, "-C", stage]
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try runExtractor(p, title: asset.title)
            try checkCancellation()
            guard asset.present(in: stage) else { throw DictationError.missingAfterUnpack(asset.title) }
            let prepared = stage + "/" + asset.root, target = layout.models + "/" + asset.root
            var info = stat()
            if lstat(target, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR, renamex_np(prepared, target, UInt32(RENAME_SWAP)) == 0
                else { throw DictationError.unpack(asset.title) }
            } else {
                guard errno == ENOENT, renamex_np(prepared, target, UInt32(RENAME_EXCL)) == 0
                else { throw DictationError.unpack(asset.title) }
            }
            try? fm.removeItem(atPath: archive)
        default:
            throw DictationError.unpack(asset.title)
        }
        guard layout.installed(asset) else { throw DictationError.missingAfterUnpack(asset.title) }
    }

    /// Only the process we started here can be interrupted. No wait on the
    /// main queue, and a wedged extractor cannot keep the model lock forever.
    func runExtractor(_ process: Process, title: String) throws {
        try checkCancellation()
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let deadline = DispatchTime.now() + extractionTimeout
        while done.wait(timeout: .now() + .milliseconds(150)) != .success {
            guard isCancelled || DispatchTime.now() >= deadline else { continue }
            if process.isRunning { process.terminate() }
            if done.wait(timeout: .now() + 2) != .success, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 2)
            }
            try checkCancellation()
            throw DictationError.unpack(title)
        }
        try checkCancellation()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw DictationError.unpack(title) }
    }

    /// The model over ranged requests into `part`; false when it is too small for that or the
    /// server takes no ranges (nothing written then: the caller fetches it in one stream).
    private func fetchRanged(_ asset: DictationAsset, part: String, progress: @escaping (Int64) -> Void) throws -> Bool {
        guard asset.size >= parallelMinimum, asset.url.scheme == "https" || asset.url.scheme == "http" else { return false }
        // About four segments per connection (so a 44 MB model also spreads), 4–64 MB each.
        let segment = min(segmentSize, max(4 * 1024 * 1024, asset.size / Int64(max(1, connections) * 4)))
        let download = ParallelDownload(url: asset.url, size: asset.size, sha256: asset.sha256, part: part,
                                        connections: connections, segmentSize: segment, configuration: parallelConfiguration)
        download.retryDelay = parallelRetryDelay
        lock.lock()
        if cancelled { lock.unlock(); throw DictationError.cancelled }
        parallel = download
        lock.unlock()
        defer { lock.lock(); parallel = nil; lock.unlock() }
        return try download.run(progress: progress) == .complete
    }

    private func fetch(_ url: URL, bytes: @escaping (Int64) -> Void) throws -> URL {
        let done = DispatchSemaphore(value: 0)
        var result: Result<URL, Error> = .failure(DictationError.cancelled)
        // URLSession retains its delegate until invalidation. Do not create
        // a session for cached installs or leave one alive after a fetch.
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        lock.lock()
        if cancelled { lock.unlock(); throw DictationError.cancelled }
        finished = { result = $0; done.signal() }
        onBytes = bytes
        reported = 0
        let t = session.downloadTask(with: url)
        task = t
        lock.unlock()
        t.resume()
        done.wait()
        lock.lock(); task = nil; finished = nil; onBytes = nil; let stop = cancelled; lock.unlock()
        if stop {
            if case .success(let temp) = result { _ = unlink(temp.path) }
            throw DictationError.cancelled
        }
        return try result.get()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock()
        guard task === downloadTask, finished != nil, !cancelled else { lock.unlock(); return }
        let due = totalBytesWritten - reported >= 4 * 1024 * 1024 || totalBytesWritten == totalBytesExpectedToWrite
        if due { reported = totalBytesWritten }
        let report = due ? onBytes : nil
        lock.unlock()
        report?(totalBytesWritten)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is removed when this returns: move it next to the downloads first.
        let keep = URL(fileURLWithPath: layout.downloads + "/.incoming-\(UUID().uuidString)")
        lock.lock()
        guard task === downloadTask, let finish = finished else { lock.unlock(); return }
        finished = nil
        lock.unlock()
        if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, status != 200 {
            finish(.failure(URLError(.badServerResponse))); return
        }
        do { try FileManager.default.moveItem(at: location, to: keep); finish(.success(keep)) }
        catch { _ = unlink(keep.path); finish(.failure(error)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard self.task === task, let finish = finished else { lock.unlock(); return }
        finished = nil
        lock.unlock()
        finish(.failure(error ?? URLError(.badServerResponse)))
    }

    static func sha256(of path: String, check: () throws -> Void = {}) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            try check()
            guard let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Turning it on and off, outside the UI.
struct DictationSwitch {
    let status: DictationStatus
    let endpoint: DictationEndpoint
    var layout: DictationLayout { status.layout }
    var agents: DictationAgentService { status.agents }

    /// After the models are in place: start the processes. The phone is pointed at them only once
    /// they answer (build 109, M3: `pointPhoneIfReady`); until then it keeps its own recognition
    /// instead of failing against a service that is still starting or waits for approval.
    func enable() throws {
        let fd = try layout.lockModels()
        defer { close(fd) }
        try layout.checkModelDirectories()
        guard status.modelsReady else { throw DictationError.missingModels }
        // A model download can take hours. Check the ports again right
        // before registration, not just when the button was drawn.
        switch status.phase() {
        case .off, .on, .starting, .needsApproval, .incomplete: break
        default: throw DictationError.notReady
        }
        var added: [DictationRole] = []
        do {
            for role in DictationRole.allCases {
                let before = agents.status(role)
                guard before != .enabled && before != .requiresApproval else { continue }
                do {
                    try agents.register(role)
                } catch {
                    // Registration can report that approval is required.
                    // Leave that decision to System Settings.
                    let reported = agents.status(role)
                    if reported == .enabled { added.append(role) }
                    guard reported == .requiresApproval else { throw error }
                }
                let after = agents.status(role)
                guard after == .enabled || after == .requiresApproval else { throw DictationError.notReady }
                added.append(role)
            }
            guard DictationRole.allCases.allSatisfy({ [.enabled, .requiresApproval].contains(agents.status($0)) }) else {
                throw DictationError.notReady
            }
            try layout.writeState(.init(enabled: true, runtime: layout.runtimeVersion, phone: true))
        } catch {
            for role in added.reversed() { try? agents.unregister(role) }
            throw error
        }
        _ = pointPhoneWhileLocked(status.phase())
    }

    /// Turned on and waiting for the phone (state `phone`), and the service answers now (`phase`
    /// is `.on`): writes the helper's dictation.json and clears the wait. Anything else changes
    /// nothing, so a user who later points the phone elsewhere is not overruled. Returns whether
    /// the phone is still waiting.
    @discardableResult
    func pointPhoneIfReady(_ phase: DictationPhase) -> Bool {
        guard layout.readState()?.phone == true else { return false }
        guard let fd = try? layout.lockModels() else { return true }
        defer { close(fd) }
        guard case .on = phase else { return true }
        // The earlier probe can predate a close/reopen or an approval change.
        return pointPhoneWhileLocked(status.phase())
    }

    private func pointPhoneWhileLocked(_ phase: DictationPhase) -> Bool {
        guard let state = layout.readState(), state.enabled, state.phone == true else { return false }
        guard case .on = phase, status.modelsReady, status.registered else { return true }
        // Astra r1: a choice made meanwhile (another Mac's service) is never replaced.
        if endpoint.configured && !endpoint.usesLocal {
            do { try layout.writeState(.init(enabled: true, runtime: state.runtime)) } catch { return true }
            return false
        }
        if !endpoint.usesLocal { do { try endpoint.useLocal() } catch { return true } }
        do { try layout.writeState(.init(enabled: true, runtime: state.runtime)) } catch { return true }
        return false
    }

    func usePhone() throws {
        // Our own agents may change between the click and this call.
        // A standalone voice service has no installation folder to lock.
        let fd = FileManager.default.fileExists(atPath: layout.home) ? try layout.lockModels() : nil
        defer { if let fd { close(fd) } }
        switch status.phase() {
        case .on where fd != nil, .otherService: try endpoint.useLocal()
        default: throw DictationError.notReady
        }
    }

    /// Stops the processes; the phone goes back to its own recognition if it used this Mac's.
    func disable() throws {
        // A clean uninstall of a never-used service need not create its folder.
        let fd = FileManager.default.fileExists(atPath: layout.home) ? try layout.lockModels() : nil
        defer { if let fd { close(fd) } }
        // Cancel the delayed phone assignment *before* unregistering.
        // A partial failure must not reattach the phone on the next poll.
        let recorded = layout.readState()
        if let recorded, recorded.phone == true {
            try layout.writeState(.init(enabled: recorded.enabled, runtime: recorded.runtime))
        }
        var first: Error?
        for role in DictationRole.allCases.reversed() {
            let current = agents.status(role)
            guard current == .enabled || current == .requiresApproval else { continue }
            do { try agents.unregister(role) } catch { first = first ?? error }
        }
        // A successful API return alone cannot certify removal. If an
        // agent remains, retain the runtime record and let the user retry.
        let stillRegistered = status.registered
        if stillRegistered { first = first ?? DictationError.stillRegistered }
        // Never turned on: nothing to record (no folder appears for someone who never used it).
        if !stillRegistered, recorded != nil {
            do { try layout.writeState(.init(enabled: false, runtime: layout.runtimeVersion)) }
            catch { first = first ?? error }
        }
        if endpoint.usesLocal {
            do { try endpoint.off() } catch { first = first ?? error }
        }
        if let first { throw first }
    }

    var needsRuntimeUpdate: Bool {
        guard let state = layout.readState(), state.enabled, layout.bundled, state.runtime != layout.runtimeVersion,
              !layout.runtimeVersion.isEmpty, status.modelsReady else { return false }
        let roles = DictationRole.allCases.map(agents.status)
        return roles.contains(.enabled) && roles.allSatisfy { $0 == .enabled || $0 == .requiresApproval }
    }

    /// At launch: a new runtime (the App was updated) restarts the processes that run the old one.
    @discardableResult
    func adoptRuntime() -> Bool {
        guard layout.readState()?.enabled == true, let fd = try? layout.lockModels() else { return false }
        defer { close(fd) }
        guard status.modelsReady, let state = layout.readState(), state.enabled, state.runtime != layout.runtimeVersion, layout.bundled else { return false }
        let enabled = DictationRole.allCases.filter { agents.status($0) == .enabled }
        // A role still waiting for approval will launch from the
        // installed bundle. It has no old process to restart.
        guard !layout.runtimeVersion.isEmpty,
              DictationRole.allCases.allSatisfy({ [.enabled, .requiresApproval].contains(agents.status($0)) }) else { return false }
        var succeeded = true
        for role in enabled where !agents.restart(role) { succeeded = false }
        guard succeeded else { return false }
        do {
            try layout.writeState(.init(enabled: true, runtime: layout.runtimeVersion, phone: state.phone))
            return true
        } catch { return false }
    }

    /// Deletes the downloaded models (only while it is off).
    func removeModels() throws {
        let fd = try layout.lockModels()
        defer { close(fd) }
        try layout.checkModelDirectories()
        guard case .off = status.phase() else { throw status.registered ? DictationError.stillEnabled : DictationError.notReady }
        let fm = FileManager.default
        for path in [layout.models, layout.downloads] where fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
    }
}

enum DictationHardware {
    static var appleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }
    static var memoryGB: Int { Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) }
    static func freeBytes(at path: String) -> Int64? {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path) { url.deleteLastPathComponent() }
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }
}
