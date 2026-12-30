import Foundation
import Darwin

/// `vibe-host dictate` (SSH gate): one recording from the phone's draft editor, recognised by the
/// Mac's own dictation service (DictationMenu's, ~/sample-stack/dictate on 127.0.0.1:3005), optionally
/// polished by it. Stdin: a JSON header line {"v":1,"lang","polish","size","seconds"}, then `size`
/// bytes of audio in any container the service decodes (the phone sends AAC in .m4a).
/// The audio is held in memory only and never written to disk or logged; neither is the text.
/// Off unless configured (helper 0.10.11): `vibeterm dictation local` (run by DictationMenu's installer;
/// Kitestring for Mac's 本机听写 writes the same file, DECISIONS 5.19) or `use <url>`. Off or no service → `dictation_unavailable`, and the phone recognises on device.
enum Dictation {
    /// Ten minutes of 16 kHz PCM (the App) is 19.2 MB; the service itself takes up to 25 MB.
    static let maxBytes = 24 * 1024 * 1024
    static let uriComponent = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
    static let languages: Set<String> = ["zh", "auto", "en", "es"]
    static let localBase = "http://127.0.0.1:3005"
    /// Where recognition runs: this Mac's own service, or (`vibeterm dictation use <url>`, helper
    /// 0.10.4) the dictation service of the user's other Mac through its tailnet entrance (tailscale
    /// serve → https://<mac>.ts.net:10000), which itself requires the user's Tailscale login. Only
    /// loopback http or https on a *.ts.net name; anything else in the file is ignored.
    /// nil: dictation is off on this Mac. Nothing is sent to a port no one configured, which on
    /// another user's Mac may belong to an unrelated program.
    static var base: String? {
        // The override (tests, hand setups) is held to the file's rule (0.16.1, D-9): a bad
        // value means "off", never a crash on building the URL.
        if let env = ProcessInfo.processInfo.environment["VIBETERM_DICTATE_URL"] { return validEndpoint(env) }
        return configured(Paths())
    }
    /// Reading the phone's upload (D-5): no byte for this long, or the whole transfer past
    /// `transferDeadline`, ends it as `incomplete` (the phone retries) instead of holding the
    /// process and its buffer until sshd notices the peer is gone. `VIBETERM_TEST_DICTATE_IDLE_MS`
    /// shortens the idle time (tests).
    static var idleMs: Int32 { ProcessInfo.processInfo.environment["VIBETERM_TEST_DICTATE_IDLE_MS"].flatMap(Int32.init) ?? 30_000 }
    /// 60 s plus a second per 32 KiB (an upload of 24 MiB gets about 13 minutes), on the uptime clock.
    static func transferDeadline(size: Int) -> TimeInterval { ProcessInfo.processInfo.systemUptime + 60 + Double(size) / (32 * 1024) }
    static func endpointFile(_ paths: Paths) -> String { paths.state + "/dictation.json" }
    static func configured(_ paths: Paths) -> String? {
        guard let data = FileManager.default.contents(atPath: endpointFile(paths)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = object["url"] as? String else { return nil }
        return validEndpoint(url)
    }
    /// Build 109 (hello `dictation`, feature `dictation_status`): where this Mac's dictation is
    /// configured, from dictation.json only (and, for this Mac's own service, the state file of
    /// Kitestring for Mac's 本机听写) — no network request, hello stays fast.
    /// `{"configured": Bool, "where": "local"|"remote"|"none", "ready"?: Bool}`; `ready` only when
    /// the App runs the local service: false while it was turned on but has not answered yet.
    static func helloStatus(_ paths: Paths) -> [String: Any] {
        guard let base = base else { return ["configured": false, "where": "none"] }
        guard remoteHost(of: base) == nil else { return ["configured": true, "where": "remote"] }
        var status: [String: Any] = ["configured": true, "where": "local"]
        if base == localBase, let ready = appServiceReady(paths) { status["ready"] = ready }
        return status
    }
    /// Kitestring for Mac's 本机听写 state (`~/Library/Application Support/Kitestring/Dictation/state.json`,
    /// `{"enabled", "runtime", "phone"?}`): nil when the App has not turned it on (the service on
    /// 3005 is then someone else's), else whether it has answered since (`phone` no longer pending).
    static func appServiceReady(_ paths: Paths) -> Bool? {
        let file = paths.home + "/Library/Application Support/Kitestring/Dictation/state.json"
        var st = stat()
        guard lstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size < 4096,
              let data = FileManager.default.contents(atPath: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              jsonBool(object["enabled"]) == true else { return nil }
        guard let pending = object["phone"] else { return true }
        return jsonBool(pending).map { !$0 }
    }
    /// The endpoint in canonical form (scheme://host[:port]), or nil when it is not allowed.
    /// Names only; where a `*.ts.net` name leads is checked when it is configured (`use`).
    static func validEndpoint(_ raw: String) -> String? {
        guard raw.count <= 200, let c = URLComponents(string: raw), let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil, c.path.isEmpty || c.path == "/" else { return nil }
        let loopback = scheme == "http" && (host == "127.0.0.1" || host == "localhost")
        let tailnet = scheme == "https" && host.range(of: #"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.ts\.net$"#, options: .regularExpression) != nil
        guard loopback || tailnet else { return nil }
        return "\(scheme)://\(host)" + (c.port.map { ":\($0)" } ?? "")
    }
    /// Where a configured name really leads (S-6): `*.ts.net` is also the suffix of Tailscale
    /// Funnel, which is reachable from the internet, so `dictation use` keeps an address only when
    /// every address it resolves to is this Mac (127.0.0.1 / ::1) or in the tailnet (100.64.0.0/10,
    /// fd7a:115c:a1e0::/48).
    static func resolvedPrivately(_ host: String, resolve: (String) -> [String] = resolveAddresses) -> Bool {
        let addresses = resolve(host)
        return !addresses.isEmpty && addresses.allSatisfy(privateAddress)
    }
    public static func privateAddress(_ address: String) -> Bool {
        if address == "127.0.0.1" || address == "::1" { return true }
        let v4 = address.split(separator: ".").compactMap { UInt8($0) }
        if v4.count == 4, !address.contains(":") { return v4[0] == 100 && (64...127).contains(v4[1]) }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        return Array(bytes.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
    }
    /// getaddrinfo's numeric answers for `host` (empty when it does not resolve).
    static func resolveAddresses(_ host: String) -> [String] {
        if let forced = ProcessInfo.processInfo.environment["VIBETERM_TEST_RESOLVE"] {
            // Tests: "name=addr,addr;name2=addr" instead of the real resolver.
            for entry in forced.split(separator: ";") {
                let parts = entry.split(separator: "=", maxSplits: 1)
                if parts.count == 2, parts[0] == host { return parts[1].split(separator: ",").map(String.init) }
            }
            return []
        }
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var out: [String] = [], item: UnsafeMutablePointer<addrinfo>? = first
        while let current = item {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
            item = current.pointee.ai_next
        }
        return out
    }
    /// Redirects are never followed (S-6): a recording goes only to the configured address.
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]   // never a system proxy
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }
    static func remoteHost(of base: String) -> String? {
        guard let host = URLComponents(string: base)?.host, host != "127.0.0.1", host != "localhost" else { return nil }
        return host
    }
    static var remoteHost: String? { base.flatMap(remoteHost(of:)) }

    /// The service's own limits (DictationMenu DictateClient): it gives up on a recognition after
    /// 35 + 0.25 s per audio second, so wait a little longer than that, and polish by length.
    static func recognitionTimeout(seconds: Double) -> TimeInterval { min(300, 45 + 0.3 * max(0, seconds)) }
    /// Build 54: longer than the service's own polish deadline (at least 45 s, 20 s + 40 ms per
    /// character, a 1.5 s wait for the second engine, retries inside it; capped by its 280 s request
    /// limit), so the service's answer, refused or timed out, always arrives instead of the helper
    /// giving up first and calling it unavailable. UTF-16 units as the service counts.
    static func polishTimeout(chars: Int) -> TimeInterval { min(300, max(45, 20 + Double(chars) * 0.04) + 15) }
    /// The polish payload: the text, or for 再润色 the last polish and the original (build 54: long
    /// English and Spanish dictations, which the service now takes, did not fit in 64 KiB).
    static let maxPolishBytes = 256 * 1024

    final class Box: @unchecked Sendable { var data: Data?; var status = 0; var error: Error? }
    static func post(_ path: String, query: [URLQueryItem] = [], body: Data, type: String, timeout: TimeInterval, headers: [String: String] = [:]) throws -> (Int, Data) {
        guard let base, var comps = URLComponents(string: base + path) else { throw HostError("dictation_unavailable", "这台 Mac 没有开启听写服务") }
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw HostError("dictation_unavailable", "这台 Mac 没有开启听写服务") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "x-happy-dictate")
        request.setValue(type, forHTTPHeaderField: "content-type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        let box = Box(), done = DispatchSemaphore(value: 0)
        let session = makeSession()
        let task = session.dataTask(with: request) { data, response, error in
            box.data = data; box.status = (response as? HTTPURLResponse)?.statusCode ?? 0; box.error = error
            done.signal()
        }
        task.resume()
        // The service starts its deadline after the upload. Allow this
        // hop the same 32 KiB/s as SSH. URLRequest still bounds inactivity.
        let budget = timeout + Double(body.count) / (32 * 1024)
        if done.wait(timeout: .now() + budget) == .timedOut {
            session.invalidateAndCancel()
            throw HostError("dictation_timeout", "听写服务没有及时回应")
        }
        session.finishTasksAndInvalidate()
        if let error = box.error as? URLError {
            if [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed].contains(error.code) {
                throw HostError("dictation_unavailable", remoteHost.map { "连不上负责听写的 Mac（\($0)）" } ?? "这台 Mac 上没有运行听写服务")
            }
            if error.code == .timedOut { throw HostError("dictation_timeout", "听写服务没有及时回应") }
            throw HostError("dictation_failed", "听写服务出错")
        }
        if box.error != nil { throw HostError("dictation_failed", "听写服务出错") }
        // A redirect is answered as is (not followed): never a recognition result.
        if (300..<400).contains(box.status) { throw HostError("dictation_failed", "听写服务要求转到别的地址，已拒绝") }
        // The other Mac's tailnet entrance refused this Mac (not the same Tailscale login).
        if box.status == 403, let host = remoteHost { throw HostError("dictation_failed", "负责听写的 Mac（\(host)）拒绝了请求：两台 Mac 的 Tailscale 需登录同一账号") }
        return (box.status, box.data ?? Data())
    }

    /// GET /dictate/health: a live proxy is not proof of engine readiness.
    static func health(_ base: String, timeout: TimeInterval = 8) -> Bool {
        guard let url = URL(string: base + "/dictate/health") else { return false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("1", forHTTPHeaderField: "x-happy-dictate")
        let box = Box(), done = DispatchSemaphore(value: 0)
        let session = makeSession()
        session.dataTask(with: request) { data, response, error in
            box.data = data; box.status = (response as? HTTPURLResponse)?.statusCode ?? 0; box.error = error
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            session.invalidateAndCancel()
            return false
        }
        session.finishTasksAndInvalidate()
        guard box.error == nil, box.status == 200, let data = box.data, data.count <= 65536,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              jsonBool(object["ok"]) == true else { return false }
        // Legacy services have no ready field. An explicit negative or
        // malformed value must never be treated as a legacy response.
        guard let ready = object["ready"] else { return true }
        return jsonBool(ready) == true
    }
    /// Milliseconds from the header (absent → nil), clamped to 20 minutes.
    static func millis(_ value: Any?) -> Int? { jsonInteger(value).map { max(0, min(20 * 60 * 1000, $0)) } }

    /// What the draft's session shows, sent as the service's `x-hd-screen` (DictationMenu on the Mac
    /// sends the text around the cursor there): the service puts the dictionary words found in it,
    /// and Latin proper nouns, at the end of Whisper's prompt, so a name the conversation just used
    /// is recognised. It only reaches recognition (local), not the cloud polish. The newest 800
    /// characters, whitespace runs collapsed (the service keeps 800 too).
    static let contextChars = 800
    static func screenContext(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return String(flat.suffix(contextChars))
    }

    /// Modes (header "mode", helper ≥ 0.6.0; absent = "once", what older Apps send):
    ///   once     the whole recording → {text, raw, polished} (recognised, then polished if asked)
    ///   partial  the recording so far (or its tail) → {commitText, commitEndMs, live}: the closed
    ///            segments after `from_ms` and the still-open one, for the live view
    ///   final    the tail after the committed point (`from_ms`, `committed`) → {text, tail, id};
    ///            text is only the new part when tail is true (the App joins it)
    ///   polish   the payload is UTF-8 text → {text, polished, lost}; a polish that changes a
    ///            path, flag, code name or number is not used (DictationText.guardPolish).
    ///            With "again": true (helper ≥ 0.6.1) the payload is JSON {text, raw}: another pass
    ///            over the last polish `text`, with the recognised `raw` as the original.
    ///   feedback the payload is JSON {id, final, shown, revised, channel?}: what the user sent of a dictation
    ///            → {ok} (App build 64, `dictate_feedback`). Final also passes on the service's `audio`.
    /// `context`: session id → what that session shows (nil: nothing to add).
    /// `language`: set from the header's `ui` (the App's language; `lang` is the spoken one), which
    /// the stream's error is worded in (helper 0.14.0; Chinese without it, as before).
    static func run(_ input: inout InboxInput, language: inout HostLanguage, context: (String) -> String? = { _ in nil }) throws -> [String: Any] {
        let header = try input.header()
        language = HostLanguage.rpc(header["ui"] as? String)
        guard jsonInteger(header["v"]) == 1 else { throw HostError("unsupported_version", "不支持的协议版本") }
        let mode = header["mode"] as? String ?? "once"
        if mode == "cancel" {
            guard let raw = header["recording_id"] as? String, let id = UUID(uuidString: raw),
                  jsonInteger(header["size"]) == 0, try input.read(1).isEmpty else {
                throw HostError("bad_request", "无效的听写请求标识")
            }
            let body = try JSONSerialization.data(withJSONObject: ["recording_id": id.uuidString.lowercased()])
            let (status, _) = try post("/v1/dictate/cancel", body: body, type: "application/json", timeout: 5)
            guard status == 200 else { throw HostError("dictation_failed", "听写服务出错（HTTP \(status)）") }
            return ["ok": true]
        }
        if mode == "feedback" { return try feedback(&input, header: header) }
        guard ["once", "partial", "final", "polish"].contains(mode) else { throw HostError("bad_request", "未知的听写模式") }
        guard let lang = header["lang"] as? String, languages.contains(lang), let size = jsonInteger(header["size"]) else {
            throw HostError("bad_request", "缺少语言或大小")
        }
        // Older Apps (mode once) always say whether to polish.
        if mode == "once", !(header["polish"] is Bool) { throw HostError("bad_request", "缺少润色设置") }
        let limit = mode == "polish" ? maxPolishBytes : maxBytes
        guard (1...limit).contains(size) else { throw HostError("too_large", mode == "polish" ? "文字太长" : "录音超过 \(maxBytes / 1024 / 1024) MB") }
        input.deadline = transferDeadline(size: size)   // D-5: the whole upload, by its size
        let seconds = min(900, max(0, (header["seconds"] as? NSNumber)?.doubleValue ?? 0))
        // "session" (App build 30, helper 0.10.6): the session the draft belongs to. Best effort:
        // an unknown or ended session adds nothing. Read before the audio, which keeps arriving
        // meanwhile (a long transcript takes ~0.1 s).
        // "screen" (helper 0.16.3, Kite Voice): the text around the cursor the phone's keyboard sees,
        // for a dictation that belongs to no session here.
        let screen = mode == "polish" ? nil : ((header["session"] as? String).flatMap(context) ?? (header["screen"] as? String)).map(screenContext)
        var payload = Data(capacity: size)
        while payload.count < size {
            let chunk = try input.read(min(256 * 1024, size - payload.count))
            if chunk.isEmpty { break }
            payload.append(chunk)
        }
        guard payload.count == size else { throw HostError("incomplete", "传输中断（收到 \(payload.count) / \(size) 字节）") }
        guard try input.read(1).isEmpty else { throw HostError("bad_request", "大小与文件头不符") }
        let id = (header["id"] as? String).map { String($0.prefix(64)) }
        let committed = String(((header["committed"] as? String) ?? "").suffix(400))
        var query = [URLQueryItem(name: "lang", value: lang)]
        var extra: [String: String] = [:]
        // As encodeURIComponent: the header stays ASCII; the service decodes it.
        if !committed.isEmpty { extra["x-hd-committed"] = committed.addingPercentEncoding(withAllowedCharacters: uriComponent) }
        if let screen, !screen.isEmpty { extra["x-hd-screen"] = screen.addingPercentEncoding(withAllowedCharacters: uriComponent) }
        // 0.16.4 (Kite Voice build 8): how the audio was captured, for the Mac's log only — "vp"
        // (iPhone voice processing on), "input" (builtIn, bluetoothHFP…), "mic_mode" (Control Center).
        // Passed on when they are short plain words; recognition ignores them.
        if let vp = header["vp"] as? Bool { extra["x-hd-vp"] = vp ? "1" : "0" }
        if let port = captureWord(header["input"]) { extra["x-hd-input"] = port }
        if let micMode = captureWord(header["mic_mode"]) { extra["x-hd-mic-mode"] = micMode }
        if mode == "final" {
            if let key = header["request_key"] as? String {
                guard key.count == 64, key.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { throw HostError("bad_request", "无效的听写请求标识") }
                // Service freezes the first derived screen for this immutable client request.
                extra["x-hd-request-key"] = key.lowercased()
            }
            if let raw = header["recording_id"] as? String {
                guard let id = UUID(uuidString: raw) else { throw HostError("bad_request", "无效的听写请求标识") }
                extra["x-hd-recording-id"] = id.uuidString.lowercased()
            }
            if header["review"] as? Bool == true { extra["x-hd-review"] = "1" }
            if let session = header["session"] as? String { extra["x-hd-session"] = String(session.prefix(64)) }
        }
        let from = millis(header["from_ms"]) ?? 0
        if let base = millis(header["base_ms"]) { query.append(URLQueryItem(name: "base_ms", value: String(base))) }
        if let expect = millis(header["expect_ms"]) { query.append(URLQueryItem(name: "expect_ms", value: String(expect))) }

        switch mode {
        case "partial":
            query += [URLQueryItem(name: "commit", value: "1"), URLQueryItem(name: "from_ms", value: String(from))]
            let (status, body) = try post("/v1/dictate/partial", query: query, body: payload, type: "application/octet-stream", timeout: 25, headers: extra)
            if status == 504 { throw HostError("dictation_timeout", "听写服务没有及时回应") }
            if status == 503 { throw HostError("dictation_busy", "听写服务正忙") }
            guard status == 200, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                throw HostError("dictation_failed", "听写服务出错（HTTP \(status)）")
            }
            if object["error"] as? String == "undecodable" { throw HostError("undecodable", "这段录音无法单独识别") }
            return ["commitText": (object["commitText"] as? String) ?? "", "commitEndMs": jsonInteger(object["commitEndMs"]) ?? from, "live": (object["live"] as? String) ?? ""]
        case "polish":
            // again (helper ≥ 0.6.1): the payload is JSON {text: the last polish, raw: the recognised
            // original}; the service tidies the polish once more, the guard still holds the original's tokens.
            if header["again"] as? Bool == true {
                guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                      let text = (object["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                      let raw = (object["raw"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                    throw HostError("bad_request", "再润色需要上一次的结果和原文")
                }
                return polishResult(text, lang: lang, id: id, raw: raw, reuse: header["reuse"] as? Bool == true)
            }
            guard let text = String(data: payload, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw HostError("bad_request", "没有文字")
            }
            return polishResult(text, lang: lang, id: id, reuse: header["reuse"] as? Bool == true)
        default:
            // "client" (Kite Voice build 8): "murmur" keeps its dictations apart from Kitestring's in the
            // service's records; anything else is Kitestring, as before.
            query += [URLQueryItem(name: "source", value: header["client"] as? String == "murmur" ? "murmur" : "kitestring")]
            if mode == "final", from > 0, !committed.isEmpty {
                query += [URLQueryItem(name: "from_ms", value: String(from)), URLQueryItem(name: "tail", value: "1")]
            } else {
                extra.removeValue(forKey: "x-hd-committed")
                query.removeAll { $0.name == "base_ms" || $0.name == "expect_ms" }
            }
            let (status, body) = try post("/v1/dictate", query: query, body: payload, type: "application/octet-stream",
                                          timeout: recognitionTimeout(seconds: seconds), headers: extra)
            if status == 409 { throw HostError("dictation_conflict", "听写请求内容已改变，请重新识别") }
            if status == 422 { throw HostError("undecodable", "这段录音无法单独识别") }
            if status == 504 { throw HostError("dictation_timeout", "听写服务没有及时回应") }
            if status == 503 { throw HostError("dictation_busy", "听写服务正忙") }
            guard status == 200, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let raw = object["text"] as? String else {
                throw HostError("dictation_failed", "听写服务出错（HTTP \(status)）")
            }
            let id = (object["id"] as? String) ?? (object["id"] as? NSNumber)?.stringValue
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if mode == "final" {
                var out: [String: Any] = ["text": trimmed, "tail": (object["tail"] as? Bool) ?? false]
                if let id { out["id"] = id }
                if let audio = audioLevel(object["audio"]) { out["audio"] = audio }
                return out
            }
            // once: as before (older Apps), now with the same guard on the polish.
            guard header["polish"] as? Bool == true, !trimmed.isEmpty else { return ["text": trimmed, "raw": trimmed, "polished": false] }
            let p = polishResult(trimmed, lang: lang, id: id)
            return ["text": p["text"] ?? trimmed, "raw": trimmed, "polished": p["polished"] ?? false]
        }
    }

    /// The service's level of the recording (`audio: {db, quiet}`, newer services): passed on as
    /// numbers and a flag only, nothing else of the object.
    static func audioLevel(_ value: Any?) -> [String: Any]? {
        guard let object = value as? [String: Any] else { return nil }
        var out: [String: Any] = [:]
        if let db = object["db"] as? NSNumber, CFGetTypeID(db) != CFBooleanGetTypeID(), db.doubleValue.isFinite { out["db"] = JSONDouble(db.doubleValue) }
        if let quiet = jsonBool(object["quiet"]) { out["quiet"] = quiet }
        return out.isEmpty ? nil : out
    }

    /// A capture field (`input`, `mic_mode`) as it may go into a header: 1–32 ASCII letters or digits.
    static func captureWord(_ value: Any?) -> String? {
        guard let word = value as? String, (1...32).contains(word.count),
              word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return word
    }

    static let maxFeedbackBytes = 64 * 1024
    /// feedback: the payload is JSON {id, final, shown?, revised?, channel?}: what the user sent of dictation
    /// `id` (App build 64), passed to the service's `/v1/dictate/feedback`, which learns from it
    /// and takes each dictation once → {ok}.
    static func feedback(_ input: inout InboxInput, header: [String: Any]) throws -> [String: Any] {
        guard let size = jsonInteger(header["size"]), size > 0 else { throw HostError("bad_request", "缺少语言或大小") }
        guard size <= maxFeedbackBytes else { throw HostError("too_large", "文字太长") }
        input.deadline = transferDeadline(size: size)
        var payload = Data(capacity: size)
        while payload.count < size {
            let chunk = try input.read(size - payload.count)
            if chunk.isEmpty { break }
            payload.append(chunk)
        }
        guard payload.count == size else { throw HostError("incomplete", "传输中断（收到 \(payload.count) / \(size) 字节）") }
        guard try input.read(1).isEmpty else { throw HostError("bad_request", "大小与文件头不符") }
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty, id.count <= 64, let final = object["final"] as? String else {
            throw HostError("bad_request", "无效的听写请求标识")
        }
        var body: [String: Any] = ["id": id, "final": final, "revised": jsonBool(object["revised"]) == true]
        if let shown = object["shown"] as? String { body["shown"] = shown }
        // 0.16.4 (App build 68): where the dictation was used ("app": the App's composer), passed
        // on when it is a short lowercase word; anything else is left out.
        if let channel = object["channel"] as? String, (1...16).contains(channel.count),
           channel.allSatisfy({ $0.isASCII && ($0.isLowercase || $0 == "_") }) { body["channel"] = channel }
        // Kite Voice build 8: "unknown" when the field was emptied after the insertion (sent, or cleared?).
        if let outcome = object["outcome"] as? String, outcome == "kept" || outcome == "unknown" { body["outcome"] = outcome }
        let data = try JSONSerialization.data(withJSONObject: body)
        let (status, reply) = try post("/v1/dictate/feedback", body: data, type: "application/json", timeout: 10)
        guard status == 200 else { throw HostError("dictation_failed", "听写服务出错（HTTP \(status)）") }
        let answer = try? JSONSerialization.jsonObject(with: reply) as? [String: Any]
        return ["ok": answer?["ok"] as? Bool == true]
    }

    /// Best effort: a failed, refused, shrunk or token-changing polish keeps the original text.
    /// `note` says why (build 54; before, every failure was "unavailable"): unavailable (no
    /// service), timeout, busy, rejected (the service refused the model's answer), too_long,
    /// shrunk, guarded (a path, flag, name or number would change), failed (anything else).
    /// `reuse`: a retry after a failure; the service may answer with a polish it already finished.
    static func polishResult(_ text: String, lang: String, id: String?, raw: String? = nil, reuse: Bool = false) -> [String: Any] {
        var request: [String: Any] = ["text": text, "lang": lang, "app": "Kitestring"]
        if let id { request["id"] = id }
        if let raw { request["raw"] = raw; request["again"] = true }
        if reuse { request["reuse"] = true }
        func kept(_ note: String) -> [String: Any] { ["text": text, "polished": false, "note": note] }
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return kept("failed") }
        let code: Int, reply: Data
        do { (code, reply) = try post("/v1/dictate/polish", body: data, type: "application/json", timeout: polishTimeout(chars: text.utf16.count)) }
        catch let error as HostError {
            return kept(["dictation_timeout": "timeout", "dictation_unavailable": "unavailable"][error.code] ?? "failed")
        } catch { return kept("failed") }
        // 413: too long for the service; an older service answered 400 to a text over 6000 characters.
        if code == 413 || (code == 400 && max(text.utf16.count, raw?.utf16.count ?? 0) > 6000) { return kept("too_long") }
        guard code == 200, let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return kept("failed") }
        if object["busy"] as? Bool == true { return kept("busy") }
        if object["shrunk"] as? Bool == true { return kept("shrunk") }
        guard let out = (object["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else {
            let failed = object["failed"] as? String
            return kept(["rejected", "timeout", "too_long"].contains(failed ?? "") ? failed! : "unavailable")
        }
        // The recognised original's paths, flags, names and numbers must survive, and on a second
        // pass the last polish's too (it may not change a number the first pass wrote).
        // 0.16.5: except the tokens the service accounted for (`explained`, a recognition fix it
        // can show: 8个 → bug, OPS5.5 → Opus5.5, 2 点 → 两点; never a path, URL or flag).
        let guarded = DictationText.guardPolish(original: text, polished: out)
        let againstRaw = raw.map { DictationText.guardPolish(original: $0, polished: out) }
        let explained = Set((object["explained"] as? [String] ?? []).filter { !$0.hasPrefix("/") && !$0.hasPrefix("-") && !$0.hasPrefix("`") && !$0.hasPrefix("~") && !$0.hasPrefix(".") && !$0.lowercased().hasPrefix("http") })
        let lost = (guarded.lost + (againstRaw?.lost ?? [])).filter { !explained.contains($0) }
        if (!guarded.kept || againstRaw?.kept == false) && !lost.isEmpty { return ["text": text, "polished": false, "note": "guarded", "lost": Array(lost.prefix(3))] }
        return ["text": out, "polished": out != text]
    }
}

extension HostService {
    /// `vibeterm dictation [show | use <url> | local]`: which Mac recognises this Mac's dictation.
    func dictationCommand(_ args: [String]) throws -> Int32 {
        let file = Dictation.endpointFile(paths)
        let l = HostLanguage.current
        switch args.count == 1 ? "show" : args[1] {
        case "show" where args.count <= 2:
            guard let base = Dictation.base else {
                stdout(l.pick("听写服务：未开启（手机用自己的语音识别）；本机有听写服务时运行 vibeterm dictation local",
                              "Dictation: off (the phone uses its own speech recognition); if this Mac has a dictation service, run vibeterm dictation local",
                              "Dictado: desactivado (el teléfono usa su propio reconocimiento de voz); si este Mac tiene un servicio de dictado, ejecuta vibeterm dictation local"))
                return 0
            }
            let local = Dictation.remoteHost == nil
            stdout(l.pick("听写服务：\(base)\(local ? "（本机）" : "（另一台 Mac）")",
                          "Dictation service: \(base)\(local ? " (this Mac)" : " (another Mac)")",
                          "Servicio de dictado: \(base)\(local ? " (este Mac)" : " (otro Mac)")"))
            stdout(Dictation.health(base) ? l.pick("状态：可用", "Status: available", "Estado: disponible")
                                          : l.pick("状态：连不上或未就绪", "Status: unreachable or not ready", "Estado: inaccesible o no está listo"))
            return 0
        case "use" where args.count == 3:
            guard let base = Dictation.validEndpoint(args[2]) else {
                throw HostError("bad_request", "只接受本机 http://127.0.0.1:<端口> 或另一台 Mac 的 Tailscale 入口 https://<名字>.ts.net[:端口]")
            }
            if let host = Dictation.remoteHost(of: base), !Dictation.resolvedPrivately(host) {
                throw HostError("bad_request", "\(host) 没有解析到 Tailscale 内网地址（100.64.0.0/10）；可能是公网（Funnel）入口或 Tailscale 未连接，没有保存")
            }
            guard Dictation.health(base) else { throw HostError("dictation_unavailable", "\(base) 的听写服务连不上或未就绪，没有保存") }
            try saveDictationEndpoint(base, to: file)
            stdout(l.pick("手机在这台 Mac 上的语音输入改由 \(base) 识别", "The phone’s voice input on this Mac is now recognized by \(base)",
                          "La entrada de voz del teléfono en este Mac ahora la reconoce \(base)"))
            return 0
        case "local" where args.count <= 3:
            // This Mac's own service. Not health-checked: installers run this before the service is up.
            guard let base = Dictation.validEndpoint(args.count == 3 ? "http://127.0.0.1:\(args[2])" : Dictation.localBase),
                  Dictation.remoteHost(of: base) == nil else { throw HostError("bad_request", "端口无效") }
            try saveDictationEndpoint(base, to: file)
            stdout(l.pick("语音输入由本机的听写服务（\(base)）识别", "Voice input is recognized by this Mac’s dictation service (\(base))",
                          "La entrada de voz la reconoce el servicio de dictado de este Mac (\(base))"))
            return 0
        case "off" where args.count == 2:
            try clearDictationEndpoint()
            stdout(l.pick("已关闭这台 Mac 的听写；手机改用自己的语音识别", "Dictation on this Mac is off; the phone uses its own speech recognition",
                          "El dictado de este Mac está desactivado; el teléfono usa su propio reconocimiento de voz"))
            return 0
        default: throw HostError("bad_request", "用法：vibeterm dictation [show | use <网址> | local [端口] | off]")
        }
    }
    func clearDictationEndpoint() throws {
        if unlink(Dictation.endpointFile(paths)) != 0 && errno != ENOENT { throw HostError("internal", "无法删除设置") }
        // The dictation context caches go with the setting (0.12.0).
        let transcripts = paths.state + "/transcripts"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: transcripts)) ?? [] where name.hasSuffix(".context.json") {
            try? FileManager.default.removeItem(atPath: transcripts + "/" + name)
        }
    }
    func saveDictationEndpoint(_ base: String, to file: String) throws {
        try makeDir(paths.state)
        let data = try JSONSerialization.data(withJSONObject: ["url": base], options: [.sortedKeys])
        let tmp = file + ".tmp-\(getpid())"
        guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else { throw HostError("internal", "无法写入设置") }
        guard rename(tmp, file) == 0 else { unlink(tmp); throw HostError("internal", "无法保存设置") }
    }
    /// The newest conversation text of an agent session, else the terminal's visible screen.
    func dictationContext(_ id: String) -> String? {
        // Dictation off: no context (and no cache file) for a request that is about to be refused.
        guard FileManager.default.fileExists(atPath: Dictation.endpointFile(paths)) else { return nil }
        guard let s = try? sessionRecord(id), let panes = try? tmux.panes(), let pane = tmux.livePane(s, panes) else { return nil }
        if Agents.converses(s.agent), let pid = Int32(exactly: pane.pid),
           let location = try? transcriptLocation(s, pid: pid, exited: pane.dead) {
            // 0.12.0: the context of an unchanged transcript is kept beside the location cache
            // (state/transcripts/<id>.context.json, 0600, at most a few KB of the newest
            // conversation text), so a dictation of several minutes into a long, tool-heavy
            // session does not read and parse up to 5 MB again every few seconds.
            let cache = paths.state + "/transcripts/" + s.id + ".context.json"
            let stamp = TranscriptStamp.read(location.path)?.tag
            if let stamp, let data = FileManager.default.contents(atPath: cache),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["v"] as? Int == 1, object["path"] as? String == location.path, object["stamp"] as? String == stamp,
               let text = object["text"] as? String, !text.isEmpty { return text }
            if let text = Transcript.recentText(location.path, agent: location.agent), !text.isEmpty {
                if let stamp, let data = try? JSONSerialization.data(withJSONObject:
                    ["v": 1, "path": location.path, "stamp": stamp, "text": String(text.suffix(4 * Dictation.contextChars))] as [String: Any]) {
                    try? makeDir(paths.state + "/transcripts")
                    try? atomicWrite(data, to: cache)
                    // `dictation off` deletes the endpoint file first, then the caches: a request that
                    // was already past the check above re-checks after writing and removes its own cache,
                    // so no interleaving leaves a cache behind once dictation is off.
                    if !FileManager.default.fileExists(atPath: Dictation.endpointFile(paths)) { unlink(cache) }
                }
                return text
            }
        }
        return try? tmux.screen(pane)
    }
    func dictate() -> Int32 {
        var language = HostLanguage.zh
        do {
            var input = InboxInput(fd: STDIN_FILENO)
            input.idle = Dictation.idleMs   // D-5: the header and every chunk within this
            emitJSON(["v": 1, "ok": true, "result": try Dictation.run(&input, language: &language) { self.dictationContext($0) }])
        } catch {
            let e = error as? HostError ?? HostError("dictation_failed", "听写失败")
            emitJSON(["v": 1, "ok": false, "error": ["code": e.code, "message": HostText.error(e, language), "layer": e.layer]])
        }
        return 0
    }
}
