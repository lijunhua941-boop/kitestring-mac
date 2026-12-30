import Foundation
import CryptoKit

public struct DictationResult: Sendable, Equatable {
    public let text: String
    public let id: String?
    public init(text: String, id: String?) { self.text = text; self.id = id }
}

public enum DictateError: Error, CustomStringConvertible {
    case http(Int, String)
    case badResponse

    public var description: String {
        switch self {
        case let .http(code, body): return "HTTP \(code) \(body.prefix(200))"
        case .badResponse: return "bad response"
        }
    }
}

/// Client for the local dictation service (~/sample-stack/dictate, port 3005).
public struct DictateClient: Sendable {
    public var base: URL
    public var session: URLSession
    public static let languages = ["zh", "auto", "en", "es"]

    public init(base: URL = URL(string: "http://127.0.0.1:3005")!, session: URLSession = .shared) { self.base = base; self.session = session }

    private func request(_ path: String, query: [URLQueryItem] = [], timeout: TimeInterval) -> URLRequest {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        var req = URLRequest(url: comps.url!, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("1", forHTTPHeaderField: "x-happy-dictate")
        return req
    }

    private func send(_ req: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw DictateError.http(code, String(decoding: data, as: UTF8.self)) }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw DictateError.badResponse }
        return obj
    }

    private static func json(_ obj: [String: Any?]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj.mapValues { $0 ?? NSNull() })) ?? Data()
    }

    /// Text visible where the user dictates; the service pulls names out of it
    /// to bias recognition. Sent percent-encoded and bounded.
    public static func screenHeader(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return percentEncoded(String(text.suffix(800)))
    }

    /// Seconds of 16 kHz mono 16-bit audio in a WAV of `bytes` bytes.
    public static func wavSeconds(bytes: Int) -> Double { Double(max(0, bytes - 44)) / 32000 }

    /// The service aborts a final recognition after `35 + 0.25 × seconds` (capped at 240 s).
    public static func serverRecognitionDeadline(audioSeconds: Double) -> TimeInterval {
        min(240, 35 + 0.25 * max(0, audioSeconds))
    }

    /// Client timeout for a final recognition: always longer than the server deadline, so the
    /// client never gives up first and re-sends work the server is still doing.
    public static func recognitionTimeout(audioSeconds: Double) -> TimeInterval {
        min(300, 45 + 0.3 * max(0, audioSeconds))
    }

    public func dictate(audio: Data, lang: String, app: String?, screen: String? = nil, timeout: TimeInterval? = nil, recordingID: UUID? = nil) async throws -> DictationResult {
        var query = [URLQueryItem(name: "lang", value: lang), URLQueryItem(name: "source", value: "mac")]
        if let app { query.append(URLQueryItem(name: "app", value: app)) }
        var req = request("v1/dictate", query: query, timeout: timeout ?? Self.recognitionTimeout(audioSeconds: Self.wavSeconds(bytes: audio.count)))
        if let h = Self.screenHeader(screen) { req.setValue(h, forHTTPHeaderField: "x-hd-screen") }
        req.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        req.httpBody = audio
        try Self.bindRequestIdentity(&req, recordingID: recordingID)
        let obj = try await send(req)
        guard let text = obj["text"] as? String else { throw DictateError.badResponse }
        let id: String? = (obj["id"] as? String) ?? (obj["id"] as? NSNumber)?.stringValue
        return DictationResult(text: text, id: id)
    }

    /// Explicit discard only: network cancellation leaves recoverable final work running.
    public func cancel(recordingID: UUID) async throws {
        var req = request("v1/dictate/cancel", timeout: 5)
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = Self.json(["recording_id": recordingID.uuidString.lowercased()])
        let obj = try await send(req)
        guard obj["ok"] as? Bool == true else { throw DictateError.badResponse }
    }

    /// A failed request can safely reuse its result only for this exact audio, destination,
    /// language and context. The pending file's UUID survives a manual retry/relaunch.
    private static func bindRequestIdentity(_ request: inout URLRequest, recordingID: UUID?) throws {
        guard let recordingID, let audio = request.httpBody else { return }
        request.setValue(recordingID.uuidString.lowercased(), forHTTPHeaderField: "x-hd-recording-id")
        let semantics: [String: String] = ["recording": recordingID.uuidString.lowercased(),
            "url": request.url?.absoluteString ?? "", "role": "final",
            "screen": request.value(forHTTPHeaderField: "x-hd-screen") ?? "",
            "committed": request.value(forHTTPHeaderField: "x-hd-committed") ?? ""]
        var digest = SHA256()
        digest.update(data: try JSONSerialization.data(withJSONObject: semantics, options: [.sortedKeys]))
        digest.update(data: Data([0])); digest.update(data: audio)
        request.setValue(digest.finalize().map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "x-hd-request-key")
    }

    public struct PartialResult: Sendable, Equatable {
        public let commitText: String
        public let commitEndMs: Int
        public let live: String
    }

    static func percentEncoded(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    /// Live recognition while recording: `audio` holds the recording from
    /// `baseMs` on; `fromMs` is where the committed text ends.
    public func partial(audio: Data, lang: String, baseMs: Int, fromMs: Int, committedTail: String, screen: String? = nil, timeout: TimeInterval = 15) async throws -> PartialResult {
        let query = [URLQueryItem(name: "lang", value: lang), URLQueryItem(name: "from_ms", value: String(fromMs)),
                     URLQueryItem(name: "base_ms", value: String(baseMs)), URLQueryItem(name: "commit", value: "1")]
        var req = request("v1/dictate/partial", query: query, timeout: timeout)
        req.setValue("audio/wav", forHTTPHeaderField: "content-type")
        if !committedTail.isEmpty { req.setValue(Self.percentEncoded(committedTail), forHTTPHeaderField: "x-hd-committed") }
        if let h = Self.screenHeader(screen) { req.setValue(h, forHTTPHeaderField: "x-hd-screen") }
        req.httpBody = audio
        let obj = try await send(req)
        return PartialResult(commitText: obj["commitText"] as? String ?? "",
                             commitEndMs: (obj["commitEndMs"] as? NSNumber)?.intValue ?? fromMs,
                             live: obj["live"] as? String ?? "")
    }

    /// Final recognition of only the tail after `fromMs` (audio from `baseMs`).
    /// Returns just the new text; the caller joins it to its committed text.
    public func dictateTail(audio: Data, lang: String, app: String?, baseMs: Int, fromMs: Int, committedTail: String, screen: String? = nil, timeout: TimeInterval? = nil, recordingID: UUID? = nil) async throws -> DictationResult {
        var query = [URLQueryItem(name: "lang", value: lang), URLQueryItem(name: "source", value: "mac"),
                     URLQueryItem(name: "from_ms", value: String(fromMs)), URLQueryItem(name: "base_ms", value: String(baseMs)),
                     URLQueryItem(name: "tail", value: "1")]
        if let app { query.append(URLQueryItem(name: "app", value: app)) }
        // The service budgets by the audio actually decoded, not its position in the
        // recording. recognitionTimeout retains 10 s + 0.05 x audio seconds of headroom.
        var req = request("v1/dictate", query: query, timeout: timeout ?? Self.recognitionTimeout(audioSeconds: Self.wavSeconds(bytes: audio.count)))
        req.setValue("audio/wav", forHTTPHeaderField: "content-type")
        req.setValue(Self.percentEncoded(committedTail), forHTTPHeaderField: "x-hd-committed")
        if let h = Self.screenHeader(screen) { req.setValue(h, forHTTPHeaderField: "x-hd-screen") }
        req.httpBody = audio
        try Self.bindRequestIdentity(&req, recordingID: recordingID)
        let obj = try await send(req)
        guard let text = obj["text"] as? String, obj["tail"] as? Bool == true else { throw DictateError.badResponse }
        let id: String? = (obj["id"] as? String) ?? (obj["id"] as? NSNumber)?.stringValue
        return DictationResult(text: text, id: id)
    }

    public struct Polished: Sendable, Equatable {
        public let text: String
        /// Letters+digits of the result over the input's.
        public let ratio: Double
        /// The service judged the rewrite to have dropped content.
        public let shrunk: Bool
        /// Start of a source sentence that seems to be missing from `text`.
        public let lost: String?
        /// Long dictations: contradictions the polish kept for User to check ("" when none).
        public let doubts: String

        public init(text: String, ratio: Double, shrunk: Bool, lost: String?, doubts: String = "") {
            self.text = text; self.ratio = ratio; self.shrunk = shrunk; self.lost = lost; self.doubts = doubts
        }

        /// HUD line for a successful polish: the doubts when there are any.
        public static func doneMessage(_ base: String, doubts: String, limit: Int = 140) -> String {
            let d = doubts.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !d.isEmpty else { return base }
            return "\(base)，请核对：" + (d.count > limit ? String(d.prefix(limit)) + "…" : d)
        }
    }

    /// Seconds to wait for a polish of `chars` characters (long dictations
    /// take longer to rewrite). Wait-for-polish mode passes base 12 so the user
    /// is not left staring at "润色中…"; the replace-later mode uses the default.
    public static func polishTimeout(chars: Int, base: TimeInterval = 20) -> TimeInterval {
        max(base, base + Double(chars) * 0.04)
    }

    /// Returns the polished text, or nil when the service wants the raw text kept.
    public func polish(text: String, lang: String, id: String?, app: String?, context: [String: String]? = nil, translate: String? = nil, timeout: TimeInterval = 20) async throws -> Polished? {
        var req = request("v1/dictate/polish", timeout: timeout)
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        var body: [String: Any] = ["text": text, "lang": lang]
        if let id { body["id"] = id }
        if let app { body["app"] = app }
        if let context, !context.isEmpty { body["context"] = context }
        if let translate, !translate.isEmpty { body["translate"] = translate }
        req.httpBody = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        let obj = try await send(req)
        guard let out = (obj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else { return nil }
        return Polished(text: out, ratio: (obj["ratio"] as? NSNumber)?.doubleValue ?? 1, shrunk: obj["shrunk"] as? Bool ?? false,
                        lost: (obj["lost"] as? [String])?.first, doubts: obj["doubts"] as? String ?? "")
    }

    /// Best effort: reports the text the user finally kept. Never throws.
    @discardableResult
    public func feedback(id: String, final: String, shown: String? = nil) async -> Bool {
        var req = request("v1/dictate/feedback", timeout: 10)
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = Self.json(["id": id, "final": final, "shown": shown])
        return (try? await send(req)) != nil
    }

    public func health(timeout: TimeInterval = 3) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("dictate/health"), timeoutInterval: timeout)
        req.httpMethod = "GET"
        guard let (data, response) = try? await session.data(for: req) else { return false }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return Self.serviceUsable(health: data)
    }

    /// The service is usable when the proxy answers ok and Whisper (the required engine) has not
    /// failed. ASR2 and Claude are optional, so their state never marks the service unavailable;
    /// "unknown" (cold start) and older servers without `dependencies` count as usable.
    public static func serviceUsable(health data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["ok"] as? Bool == true else { return false }
        let deps = json["dependencies"] as? [String: Any]
        let whisper = (deps?["whisper"] as? [String: Any])?["status"] as? String
        return whisper != "failed"
    }
}

/// Deterministic joining with the text already before the caret: a space
/// between two Latin words, nothing for CJK.
public enum Continuity {
    public static func leadingSpace(before: String?, text: String) -> String {
        guard let last = before?.last, let first = text.first else { return "" }
        let latin: (Character) -> Bool = { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return latin(first) && (latin(last) || ".,;:!?".contains(last)) ? " " : ""
    }
}
