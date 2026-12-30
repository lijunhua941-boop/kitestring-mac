import Darwin
import Foundation

/// Lock-screen alerts (helper 0.16.6; episodes and timeouts revised in 0.16.7; docs/ARCHITECTURE.md「锁屏提醒」, docs/SECURITY.md).
///
/// The phone registers its APNs device token here (`push_register`); when a managed session's hook
/// turns it into "waiting" (an approval, a question, a plan to review), the hook starts a detached
/// `vibe-host push-send`, which waits a moment, checks the session still waits (its snapshot and
/// the dialog on its screen), and asks the relay (`services/push`, stateless) to alert each
/// registered phone. What leaves the Mac: the token, the alert's kind, the agent, the session and
/// Mac ids and, only when the phone asked for it, a title someone gave the session (never one
/// derived from its folder), cut to 40 characters. Never terminal content, commands, paths or messages
/// in the clear: a phone that registered a `brief_key` (helper 0.19.0) also gets `enc`, the session's
/// summary or the question / approval text encrypted with that key (Brief.withEnc), which only the
/// phone can open (docs/SESSION_BRIEF.md §4, docs/SECURITY.md).
enum Push {
    /// Community builds do not supply a push relay. Use a trusted HTTPS relay with VIBETERM_PUSH_URL or push_url in the local configuration.
    static let defaultRelay = ""
    static let maxDevices = 8
    static let labelLimit = 40
    /// A second hook of the same dialog (Claude's Notification comes ~6 s after PermissionRequest)
    /// is the same waiting episode; a waiting snapshot older than this is a new one (a dialog that
    /// was denied fires no hook, so the next one would otherwise never alert). See `isNewEpisode`.
    static let episodeSeconds: TimeInterval = 45
    /// At most one alert per session in this time, whatever the hooks do. `VIBETERM_PUSH_COOLDOWN_MS` (tests).
    static var cooldownSeconds: TimeInterval {
        if let ms = ProcessInfo.processInfo.environment["VIBETERM_PUSH_COOLDOWN_MS"].flatMap(Int.init), (0...600_000).contains(ms) {
            return Double(ms) / 1000
        }
        return 10
    }
    /// `done` (0.18.0): a turn that ran at least `doneMinimumSeconds` has ended (the relay and the
    /// App's strings have had it since 0.16.6).
    static let kinds: Set<String> = ["approval", "question", "plan", "waiting", "done"]
    /// A reply that took less than this is read on the spot: only longer work alerts when it ends.
    /// `VIBETERM_PUSH_DONE_MIN_MS` (tests).
    static var doneMinimumSeconds: TimeInterval {
        if let ms = ProcessInfo.processInfo.environment["VIBETERM_PUSH_DONE_MIN_MS"].flatMap(Int.init), (0...3_600_000).contains(ms) {
            return Double(ms) / 1000
        }
        return 60
    }

    static func directory(_ paths: Paths) -> String { paths.state + "/push" }
    static func file(_ paths: Paths) -> String { directory(paths) + "/devices.json" }

    /// How long push-send waits before checking the session still waits: an approval answered at
    /// the Mac within this time sends nothing. `VIBETERM_PUSH_GRACE_MS` (tests).
    static var graceSeconds: TimeInterval {
        if let ms = ProcessInfo.processInfo.environment["VIBETERM_PUSH_GRACE_MS"].flatMap(Int.init), (0...60_000).contains(ms) {
            return Double(ms) / 1000
        }
        return 3
    }

    /// https anywhere; plain http only to this Mac (a test relay).
    static func validRelay(_ text: String) -> URL? {
        guard text.utf8.count <= 512, let url = URLComponents(string: text), url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty, let value = url.url else { return nil }
        if url.scheme == "https" { return value }
        if url.scheme == "http", ["127.0.0.1", "localhost"].contains(host) { return value }
        return nil
    }
    static func relay(_ paths: Paths) -> URL? {
        if let override = ProcessInfo.processInfo.environment["VIBETERM_PUSH_URL"] { return validRelay(override) }
        if let data = FileManager.default.contents(atPath: PairScheme.file(paths)),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let configured = object["push_url"] as? String {
            return validRelay(configured)
        }
        return validRelay(defaultRelay)
    }

    /// The session's title as the alert may show it: no control or format characters, at most
    /// `labelLimit` characters; nil when nothing is left.
    static func label(_ title: String) -> String? {
        let kept = title.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
                && ![.format, .lineSeparator, .paragraphSeparator, .surrogate].contains($0.properties.generalCategory)
        }
        var text = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.unicodeScalars.count > labelLimit {
            text = String(String.UnicodeScalarView(text.unicodeScalars.prefix(labelLimit - 1)))
                .trimmingCharacters(in: .whitespaces) + "…"
        }
        return text.isEmpty ? nil : text
    }

    /// The session's title only when someone gave it one (create with a title, `rename`): a title
    /// the helper derived from the working directory (its last component; the account name for a
    /// home-directory session) is a private path, so such a session alerts with the generic text.
    /// A given title equal to the derived one is left out too.
    static func givenTitle(_ session: SessionRecord) -> String? {
        session.title == resolvedTitle(nil, cwd: session.cwd) ? nil : session.title
    }
    /// The dialog the alert is about is still on the session's live screen, checked the way `list`
    /// checks every waiting snapshot (Tmux.choiceDialogs: the pane's identity and its dialog footer):
    /// a denied request fires no hook, and an approved tool that is still running reports nothing
    /// until PostToolUse, so a snapshot that still says waiting is not enough. Unknown → no alert.
    static func dialogStillShown(_ session: SessionRecord, seq: Int, paths: Paths) -> Bool {
        let tmux = Tmux(paths: paths)
        guard let panes = try? tmux.panes(timeout: 2), let pane = tmux.livePane(session, panes),
              let current = ActivityStore(paths: paths).current(session, pane: pane), current.activity == "waiting",
              (current.episode ?? current.seq) == seq else { return false }
        return tmux.choiceDialogs(in: [pane]).contains(pane.paneID)
    }
    /// The alert's kind for a hook that published "waiting".
    static func kind(reason: String, tool: String?) -> String {
        // Claude asks AskUserQuestion's questions through its permission dialog too.
        if reason == "question" || tool == "AskUserQuestion" { return "question" }
        return tool == "ExitPlanMode" ? "plan" : "approval"
    }
    /// A new waiting episode, decided once, when the hook publishes (ActivityStore.publish records
    /// it as the snapshot's `episode`). Only Claude's Notification repeats a dialog an earlier hook
    /// announced (it comes ~6 s after that dialog's PermissionRequest), so only it can continue the
    /// episode, and only when the snapshot before it is a waiting one from the last `episodeSeconds`
    /// whose sender did not find its dialog gone (`ended`, helper 0.16.7). Every other waiting hook
    /// (a PermissionRequest, Codex's request_user_input) opens a dialog of its own: a denial fires
    /// no hook, so a dialog opened right after one must not inherit the episode it ended.
    /// `ended`: the episode this session's sender found over; read only when it can matter.
    static func isNewEpisode(prior: ActivityRecord?, source: String, now: Date = Date(), ended: () -> Int? = { nil }) -> Bool {
        guard let prior, prior.activity == "waiting", let at = ActivityRecord.date(prior.at),
              now.timeIntervalSince(at) <= episodeSeconds, source.hasPrefix("claude:Notification:") else { return true }
        return ended() == (prior.episode ?? prior.seq)
    }
}

struct PushDevice: Codable, Equatable {
    var deviceId: String
    var token: String
    var topic: String
    var env: String
    var showLabels: Bool
    var registeredAt: String
    /// Alert when a long turn ends (0.18.0, `push_register` `done`); nil (an older App, or a file
    /// from 0.17) means yes.
    var done: Bool? = nil
    /// The phone's key for encrypted alert text (0.19.0, `push_register` `brief_key`), standard
    /// base64 of 32 bytes; nil: no summaries in its alerts (and nothing changes in the file).
    var briefKey: String? = nil
    /// Only a client explicitly registering this preference receives tool events.
    var toolAlerts: Bool? = nil
}

struct PushFile: Codable {
    var v = 1
    var devices: [PushDevice] = []
    /// Session id → when its last alert went out (cooldown); pruned after an hour.
    var sent: [String: String] = [:]
    /// Session id → the waiting episode its sender found over (the dialog no longer on the screen
    /// at its check, e.g. denied at the Mac during the grace: no hook fires), so the next dialog's
    /// hook starts a new episode (Push.isNewEpisode; helper 0.16.7). Pruned after an hour.
    /// Optional: a file written by 0.16.6 has none, and an unchanged file stays byte for byte.
    var ended: [String: PushEnded]? = nil

    struct PushEnded: Codable, Equatable { var episode: Int; var at: String }

    /// Nothing to keep for a session once no phone is registered; entries older than an hour go.
    mutating func prune(_ now: Date = Date()) {
        if devices.isEmpty { sent = [:]; ended = nil; return }
        let cutoff = now.addingTimeInterval(-3600)
        sent = sent.filter { (ActivityRecord.date($0.value) ?? .distantPast) > cutoff }
        if let kept = ended?.filter({ (ActivityRecord.date($0.value.at) ?? .distantPast) > cutoff }) {
            ended = kept.isEmpty ? nil : kept
        }
    }
}

struct PushRegistry {
    let paths: Paths
    var file: String { Push.file(paths) }

    /// The hook's only cost when nobody registered: one stat, nothing created.
    var hasDevices: Bool {
        var info = stat()
        return lstat(file, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size > 20
    }
    func load() -> PushFile {
        let fd = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return PushFile() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= 65536 else { return PushFile() }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size) + 1)
        let count = read(fd, &bytes, bytes.count)
        guard count > 0, count <= Int(info.st_size),
              let value = try? decoder().decode(PushFile.self, from: Data(bytes[..<count])), value.v == 1 else { return PushFile() }
        return value
    }
    /// Read-modify-write under the push lock; the file is written only when it changed (0600).
    @discardableResult
    func update<T>(_ body: (inout PushFile) throws -> T) throws -> T {
        try makeDir(paths.state)
        try makeDir(Push.directory(paths))
        return try withFileLock(Push.directory(paths) + "/push.lock") {
            var value = load()
            let before = try encoder().encode(value)
            let result = try body(&value)
            let after = try encoder().encode(value)
            if after != before {
                if value.devices.isEmpty && value.sent.isEmpty && value.ended == nil { _ = unlink(file) }
                else { try atomicWrite(after, to: file) }
            }
            return result
        }
    }

    /// The episode this session's sender found over (`PushFile.ended`). The hook reads it only for
    /// a Claude Notification right after a recent waiting snapshot, and only when phones are registered.
    func endedEpisode(_ id: String) -> Int? {
        guard hasDevices else { return nil }
        return load().ended?[id]?.episode
    }

    static func validToken(_ token: String) -> Bool {
        (64...200).contains(token.count) && token.count % 2 == 0
            && token.range(of: #"\A[0-9a-f]+\z"#, options: .regularExpression) != nil
    }
    /// A BCP-47 language tag as a phone sends it (`zh-Hans`, `es-419`, `pt_BR`): a 2–8 letter
    /// language, then subtags of 1–8 letters or digits. For when the helper uses it.
    static func validLocale(_ text: String) -> Bool {
        text.count <= 35 && text.range(of: #"\A[A-Za-z]{2,8}([_-][A-Za-z0-9]{1,8}){0,4}\z"#, options: .regularExpression) != nil
    }
    /// A bundle ID (the APNs topic); the relay holds the allowlist.
    static func validTopic(_ topic: String) -> Bool {
        topic.count <= 100 && topic.range(of: #"\A[A-Za-z0-9-]+(\.[A-Za-z0-9-]+){1,8}\z"#, options: .regularExpression) != nil
    }

    // MARK: RPC (push_register / push_unregister / push_status)

    static func invalid(_ name: String) -> HostError { HostError("bad_request", "推送参数无效：\(name)", detail: name) }

    func register(_ params: [String: Any]) throws -> [String: Any] {
        func field(_ name: String) throws -> String {
            guard let value = params[name] as? String else { throw Self.invalid(name) }
            return value
        }
        let device = try field("device_id").lowercased(), token = try field("token"), topic = try field("topic"), env = try field("env")
        guard validUUID(device) else { throw Self.invalid("device_id") }
        guard Self.validToken(token) else { throw Self.invalid("token") }
        guard Self.validTopic(topic) else { throw Self.invalid("topic") }
        guard ["sandbox", "production"].contains(env) else { throw Self.invalid("env") }
        if params["show_labels"] != nil && jsonBool(params["show_labels"]) == nil {
            throw Self.invalid("show_labels")
        }
        if params["tool_alerts"] != nil && jsonBool(params["tool_alerts"]) == nil { throw Self.invalid("tool_alerts") }
        if params["done"] != nil && jsonBool(params["done"]) == nil { throw Self.invalid("done") }
        // 0.19.0: absent or "" = no summaries in this phone's alerts (a stored key is dropped).
        var briefKey: String?
        if let value = params["brief_key"] {
            guard let text = value as? String else { throw Self.invalid("brief_key") }
            if !text.isEmpty {
                guard let key = Brief.key(text) else { throw Self.invalid("brief_key") }
                briefKey = key
            }
        }
        // `locale` is optional and not used or stored (the alert's words come from the phone's own
        // strings): whatever it holds, even something `validLocale` rejects, never fails registration.
        let entry = PushDevice(deviceId: device, token: token, topic: topic, env: env,
                               showLabels: jsonBool(params["show_labels"]) ?? true, registeredAt: now(),
                               done: jsonBool(params["done"]), briefKey: briefKey, toolAlerts: jsonBool(params["tool_alerts"]))
        let count = try update { file -> Int in
            // One entry per phone and per token (a reinstalled App gets a new device id).
            if let same = file.devices.first(where: { $0.deviceId == device }),
               same.token == token, same.topic == topic, same.env == env, same.showLabels == entry.showLabels, same.done == entry.done,
               same.briefKey == entry.briefKey, same.toolAlerts == entry.toolAlerts {
                return file.devices.count   // unchanged: no write on every connect
            }
            file.devices.removeAll { $0.deviceId == device || $0.token == token }
            file.devices.append(entry)
            if file.devices.count > Push.maxDevices { file.devices.removeFirst(file.devices.count - Push.maxDevices) }
            return file.devices.count
        }
        return ["registered": true, "devices": count]
    }
    func unregister(_ params: [String: Any]) throws -> [String: Any] {
        guard let device = (params["device_id"] as? String)?.lowercased(), validUUID(device) else {
            throw Self.invalid("device_id")
        }
        guard hasDevices else { return ["unregistered": false] }
        let removed = try update { file -> Bool in
            let before = file.devices.count
            file.devices.removeAll { $0.deviceId == device }
            if file.devices.isEmpty { file.prune() }
            return file.devices.count != before
        }
        return ["unregistered": removed]
    }
    /// Never the tokens. `registered`: whether `device_id` (when given) is on the list.
    func status(_ params: [String: Any]) -> [String: Any] {
        let file = load()
        var out: [String: Any] = ["devices": file.devices.map { d -> [String: Any] in
            ["device_id": d.deviceId, "topic": d.topic, "env": d.env, "show_labels": d.showLabels, "registered_at": d.registeredAt,
             "done": d.done ?? true, "brief": d.briefKey != nil]
        }, "relay": Push.relay(paths)?.host ?? NSNull()]
        if let device = (params["device_id"] as? String)?.lowercased() {
            out["registered"] = file.devices.contains { $0.deviceId == device }
            // 0.19.0: whether this phone's alerts carry its encrypted summaries (never the key).
            out["brief"] = file.devices.contains { $0.deviceId == device && $0.briefKey != nil }
        }
        return out
    }
}

/// The hook's part: decide, start push-send, return. Never blocks, never prints.
enum PushHook {
    static func waiting(id: String, agent: String, reason: String, tool: String?,
                        published: (prior: ActivityRecord?, seq: Int, episode: Int?)?, payload: [String: Any]? = nil, paths: Paths = Paths()) {
        // Only the hook that began the episode starts a sender; it names the episode by its seq.
        guard let published, published.episode == published.seq, PushRegistry(paths: paths).hasDevices else { return }
        // The question or approval text, for the phones that get encrypted text (0.19.0).
        if let payload, let text = Brief.waitingText(kind: Push.kind(reason: reason, tool: tool), payload: payload),
           PushRegistry(paths: paths).load().devices.contains(where: { $0.briefKey != nil }) {
            BriefStore(paths: paths).stash(id, "wait", ["seq": published.seq, "text": text])
        }
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        guard executable.hasPrefix("/"), access(executable, X_OK) == 0 else { return }
        _ = try? AuthProcess(executable, ["push-send", id, String(published.seq), Push.kind(reason: reason, tool: tool), agent], detached: true)
    }
    // A turn that ended (the main conversation's Stop): BriefHook.stopped starts the done alert's
    // sender when the turn ran long enough and a phone wants it (0.19.0: it makes the brief first).
}

/// `vibe-host push-send <session> <seq> <kind> <agent>`: started detached by a hook.
enum PushSender {
    static func run(_ args: [String]) -> Int32 {
        guard args.count == 5, validUUID(args[1]), args[1] == args[1].lowercased(), let seq = Int(args[2]), seq > 0,
              Push.kinds.contains(args[3]), Agents.hooked.contains(args[4]) else { return 2 }
        let paths = Paths(), id = args[1]
        let grace = Push.graceSeconds
        if grace > 0 { Thread.sleep(forTimeInterval: grace) }
        if args[3] == "done" { return done(id: id, seq: seq, agent: args[4], paths: paths) }
        // Answered meanwhile (working/done), cleared, or the session closed: nothing to say. Still
        // waiting, but in a later episode (answered, then another dialog opened): that episode's own
        // sender alerts with its kind. A second hook of this same dialog keeps the episode.
        guard let snapshot = ActivityStore(paths: paths).snapshot(id), snapshot.activity == "waiting",
              (snapshot.episode ?? snapshot.seq) == seq,
              let store = try? State(paths).inspect(), let session = store.sessions.first(where: { $0.id == id }) else { return 0 }
        let registry = PushRegistry(paths: paths)
        guard Push.dialogStillShown(session, seq: seq, paths: paths) else {
            // The dialog went without a hook (denied at the Mac, or an approved tool still running):
            // this episode is over, so the next dialog alerts even if only Claude's Notification
            // announces it (helper 0.16.7). Unknown screen counts too: at worst a later hook of the
            // same dialog alerts once, which this sender did not.
            _ = try? registry.update { file in
                file.prune()
                guard !file.devices.isEmpty else { return }
                file.ended = (file.ended ?? [:]).merging([id: PushFile.PushEnded(episode: seq, at: Date().ISO8601Format())]) { $1 }
            }
            return 0
        }
        guard let devices = try? registry.update({ file -> [PushDevice] in
            let now = Date()
            file.prune(now)
            if let last = file.sent[id].flatMap(ActivityRecord.date), now.timeIntervalSince(last) < Push.cooldownSeconds { return [] }
            guard !file.devices.isEmpty else { return [] }
            file.sent[id] = now.ISO8601Format()
            return file.devices
        }), !devices.isEmpty, let relay = Push.relay(paths) else { return 0 }
        let label = Push.givenTitle(session).flatMap(Push.label)
        // 0.19.0: the text this episode's hook left for encrypted alerts (a plan has none: only its title).
        let waitText = BriefStore(paths: paths).take(id, "wait").flatMap { $0["seq"] as? Int == seq ? $0["text"] as? String : nil }
        let title = Push.label(session.title)
        send(devices, relay: relay, registry: registry) { device in
            var body: [String: Any] = ["kind": args[3], "session": id, "mac": store.hostId.lowercased()].merging(relayAgent(args[4])) { $1 }
            if device.showLabels, let label { body["sessionLabel"] = label }
            var plain: [String: Any] = [:]
            if let waitText, args[3] != "plan" { plain["body"] = waitText }
            if !plain.isEmpty || args[3] == "plan", device.showLabels, let title { plain["title"] = title }
            return plain.isEmpty ? body : Brief.withEnc(body, device: device, session: id, plain: plain)
        }
        return 0
    }

    /// The relay refuses an agent it does not know; without one its alert says no agent's name.
    static func relayAgent(_ agent: String) -> [String: Any] { ["claude", "codex"].contains(agent) ? ["agent": agent] : [:] }

    /// A finished turn: still the last thing that happened (no new prompt within the grace), the
    /// session still there; the phones that want it, under the same per-session cooldown.
    static func done(id: String, seq: Int, agent: String, paths: Paths) -> Int32 {
        guard let snapshot = ActivityStore(paths: paths).snapshot(id), snapshot.activity == "done", snapshot.seq == seq,
              let store = try? State(paths).inspect(), let session = store.sessions.first(where: { $0.id == id }) else { return 0 }
        // 0.19.0: this turn's brief first (up to the model's time limit), then the alert.
        HostService().makeBrief(id: id, seq: seq)
        let brief = BriefStore(paths: paths).read(id).flatMap { $0.seq == seq ? $0 : nil }
        guard ActivityStore(paths: paths).snapshot(id)?.seq == seq else { return 0 }   // a new prompt meanwhile
        let registry = PushRegistry(paths: paths)
        guard let devices = try? registry.update({ file -> [PushDevice] in
            let now = Date()
            file.prune(now)
            if let last = file.sent[id].flatMap(ActivityRecord.date), now.timeIntervalSince(last) < Push.cooldownSeconds { return [] }
            let wanted = file.devices.filter { $0.done != false }
            guard !wanted.isEmpty else { return [] }
            file.sent[id] = now.ISO8601Format()
            return wanted
        }), !devices.isEmpty, let relay = Push.relay(paths) else { return 0 }
        let label = Push.givenTitle(session).flatMap(Push.label)
        let title = Push.label(session.title)
        send(devices, relay: relay, registry: registry) { device in
            var body: [String: Any] = ["kind": "done", "session": id, "mac": store.hostId.lowercased()].merging(relayAgent(agent)) { $1 }
            if device.showLabels, let label { body["sessionLabel"] = label }
            guard let brief, brief.progress != nil || brief.needsYou != nil else { return body }
            var plain: [String: Any] = [:]
            if let progress = brief.progress { plain["progress"] = progress }
            if let needs = brief.needsYou { plain["needs_you"] = needs }
            if device.showLabels, let title { plain["title"] = title }
            return Brief.withEnc(body, device: device, session: id, plain: plain)
        }
        return 0
    }

    /// One request per device; a token the relay calls unregistered (410) is dropped. Results by device id.
    @discardableResult
    static func send(_ devices: [PushDevice], relay: URL, registry: PushRegistry, fields: (PushDevice) -> [String: Any]) -> [String: Int] {
        var results: [String: Int] = [:], gone: Set<String> = []
        for device in devices {
            var body = fields(device)
            body["token"] = device.token; body["topic"] = device.topic; body["env"] = device.env
            let status = post(relay, body)
            results[device.deviceId] = status
            if status == 410 { gone.insert(device.token) }
        }
        if !gone.isEmpty {
            _ = try? registry.update { file in
                file.devices.removeAll { gone.contains($0.token) }
                if file.devices.isEmpty { file.prune() }
            }
        }
        return results
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    final class Box: @unchecked Sendable { var status = 0 }
    /// The HTTP status, 0 when the relay could not be reached.
    static func post(_ url: URL, _ body: [String: Any], timeout: TimeInterval = 8) -> Int {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return 0 }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("Kitestring-helper/\(helperVersion)", forHTTPHeaderField: "user-agent")
        request.httpBody = data
        let box = Box(), done = DispatchSemaphore(value: 0)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        session.dataTask(with: request) { _, response, error in
            box.status = error == nil ? (response as? HTTPURLResponse)?.statusCode ?? 0 : 0
            done.signal()
        }.resume()
        // Timed out: the callback may still be writing `box` (invalidating does not wait for it),
        // so it is not read; 0 as for any relay that cannot be reached.
        guard done.wait(timeout: .now() + timeout + 2) == .success else {
            session.invalidateAndCancel()
            return 0
        }
        session.invalidateAndCancel()
        return box.status
    }
}

extension HostService {
    /// `vibeterm push [status | test | off]`.
    func pushCommand(_ args: [String]) throws -> Int32 {
        let l = HostLanguage.current
        let registry = PushRegistry(paths: paths)
        switch args.count == 1 ? "status" : args[1] {
        case "status" where args.count <= 2:
            let file = registry.load()
            if file.devices.isEmpty {
                stdout(l.pick("没有手机开启锁屏提醒（手机：设置 › 需要你时提醒）",
                              "No phone has lock-screen alerts on (on the phone: Settings › Alert me when needed)",
                              "Ningún teléfono tiene activados los avisos en la pantalla bloqueada (en el teléfono: Ajustes › Avisarme cuando me necesiten)"))
                return 0
            }
            for d in file.devices {
                let labels = d.showLabels ? l.pick("显示会话名", "session names shown", "con nombre de sesión")
                                          : l.pick("不显示会话名", "no session names", "sin nombre de sesión")
                stdout("\(d.deviceId.prefix(8))  \(d.topic)  \(d.env)  \(labels)  \(d.registeredAt)")
            }
            stdout(l.pick("中转：", "Relay: ", "Retransmisor: ") + (Push.relay(paths)?.absoluteString ?? "—"))
            return 0
        case "test" where args.count == 2:
            let file = registry.load()
            guard !file.devices.isEmpty, let relay = Push.relay(paths) else {
                throw HostError("not_found", "没有手机开启锁屏提醒", "host")
            }
            let results = PushSender.send(file.devices, relay: relay, registry: registry) { _ in ["kind": "waiting"] }
            for d in file.devices {
                let status = results[d.deviceId] ?? 0
                let word: String
                switch status {
                case 200: word = l.pick("已发出", "sent", "enviado")
                case 410: word = l.pick("这台手机的令牌已失效，已删除", "this phone’s token is no longer valid and was removed", "el token de este teléfono ya no es válido y se eliminó")
                case 0: word = l.pick("连不上中转", "the relay could not be reached", "no se pudo contactar con el retransmisor")
                default: word = l.pick("中转回答 \(status)", "the relay answered \(status)", "el retransmisor respondió \(status)")
                }
                stdout("\(d.deviceId.prefix(8))  \(word)")
            }
            return results.values.allSatisfy { $0 == 200 } ? 0 : 1
        case "off" where args.count == 2:
            try registry.update { file in file = PushFile() }
            stdout(l.pick("已关闭这台 Mac 的锁屏提醒（手机下次连接时如仍开着会重新登记）",
                          "Lock-screen alerts from this Mac are off (a phone that still has them on registers again when it next connects)",
                          "Los avisos de este Mac están desactivados (un teléfono que aún los tenga activados se volverá a registrar al conectarse)"))
            return 0
        default: throw HostError("bad_request", "用法：vibeterm push [status | test | off]")
        }
    }
}

/// For the test executable (no @testable import): the pure rules above.
public enum PushProbe {
    public static func label(_ title: String) -> String? { Push.label(title) }
    public static func kind(reason: String, tool: String?) -> String { Push.kind(reason: reason, tool: tool) }
    /// `prior`: the snapshot's activity before the hook, `age` seconds old; nil = none. `source`:
    /// the hook's; `ended`: its sender found the prior episode (seq 1) over.
    public static func isNewEpisode(prior: String?, age: TimeInterval, source: String = "claude:Notification:permission_prompt",
                                    ended: Bool = false) -> Bool {
        let record = prior.map { ActivityRecord(v: 1, sessionId: uuid(), agent: "claude", activity: $0, reason: "permission",
                                                 source: "claude:PermissionRequest",
                                                 at: Date().addingTimeInterval(-age).ISO8601Format(), seq: 1,
                                                 episode: $0 == "waiting" ? 1 : nil) }
        return Push.isNewEpisode(prior: record, source: source, ended: { ended ? 1 : nil })
    }
    public static func validToken(_ token: String) -> Bool { PushRegistry.validToken(token) }
    public static func validLocale(_ text: String) -> Bool { PushRegistry.validLocale(text) }
    public static func relay(_ text: String) -> String? { Push.validRelay(text)?.absoluteString }
    public static var defaultRelay: String { Push.defaultRelay }
}
