import Foundation
import Testing
@testable import DictationMenuCore

private final class IdentityProtocol: URLProtocol {
    static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "identity.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = request.url?.path == "/v1/dictate/cancel" ? "{\"ok\":true}" : "{\"text\":\"Ready.\",\"id\":\"fixture\",\"tail\":true}"
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct DictationIdentityTests {
    @Test func explicitCancelUsesRecordingIdentityAndExistingGate() async throws {
        IdentityProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [IdentityProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let client = DictateClient(base: URL(string: "http://identity.invalid")!, session: session)
        let id = UUID()
        try await client.cancel(recordingID: id)
        let request = try #require(IdentityProtocol.requests.last)
        #expect(request.url?.path == "/v1/dictate/cancel")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 5)
        #expect(request.value(forHTTPHeaderField: "x-happy-dictate") == "1")
        #expect(request.value(forHTTPHeaderField: "content-type") == "application/json")
        let data: Data
        if let body = request.httpBody { data = body }
        else {
            let stream = try #require(request.httpBodyStream); stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 1024), body = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                guard count > 0 else { break }
                body.append(contentsOf: bytes.prefix(count))
            }
            data = body
        }
        let body = try JSONSerialization.jsonObject(with: data) as? [String: String]
        #expect(body == ["recording_id": id.uuidString.lowercased()])
    }

    @Test func actualRequestsBindAudioLanguageContextAndRecording() async throws {
        IdentityProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [IdentityProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let client = DictateClient(base: URL(string: "http://identity.invalid")!, session: session)
        let id = UUID(), audio = Data(repeating: 3, count: 32044)
        func key(_ audio: Data, _ lang: String, _ app: String?, _ screen: String?, _ id: UUID?) async throws -> String? {
            _ = try await client.dictate(audio: audio, lang: lang, app: app, screen: screen, recordingID: id)
            return IdentityProtocol.requests.last?.value(forHTTPHeaderField: "x-hd-request-key")
        }
        for lang in ["zh", "en", "es", "auto"] {
            let first = try await key(audio, lang, "fixture.app", "English 中文 español", id)
            #expect(first?.count == 64)
            #expect(IdentityProtocol.requests.last?.value(forHTTPHeaderField: "x-hd-recording-id") == id.uuidString.lowercased())
            #expect(try await key(audio, lang, "fixture.app", "English 中文 español", id) == first)
            #expect(try await key(audio, lang, "fixture.app", "changed context", id) != first)
            #expect(try await key(Data(repeating: 4, count: 32044), lang, "fixture.app", "English 中文 español", id) != first)
            #expect(try await key(audio, lang, "other.app", "English 中文 español", id) != first)
            #expect(try await key(audio, lang, "fixture.app", "English 中文 español", UUID()) != first)
        }
        let en = try await key(audio, "en", nil, nil, id)
        #expect(try await key(audio, "es", nil, nil, id) != en)
        #expect(try await key(audio, "en", nil, nil, nil) == nil, "old callers keep their original request contract")
    }

    @Test func tailIdentityAndDeadlineUseActualUploadedTail() async throws {
        IdentityProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [IdentityProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let client = DictateClient(base: URL(string: "http://identity.invalid")!, session: session)
        let id = UUID(), audio = Data(repeating: 0, count: 44 + 10 * 32000)
        func tail(_ from: Int, _ text: String) async throws -> URLRequest {
            _ = try await client.dictateTail(audio: audio, lang: "es", app: nil, baseMs: 590_000, fromMs: from,
                                           committedTail: text, recordingID: id)
            return IdentityProtocol.requests.last!
        }
        let first = try await tail(592_500, "Confirmado.")
        #expect(first.timeoutInterval == 48)
        #expect(first.timeoutInterval > DictateClient.serverRecognitionDeadline(audioSeconds: 10))
        let same = try await tail(592_500, "Confirmado.")
        #expect(first.value(forHTTPHeaderField: "x-hd-request-key") == same.value(forHTTPHeaderField: "x-hd-request-key"))
        let changed = try await tail(593_000, "Confirmado.")
        #expect(first.value(forHTTPHeaderField: "x-hd-request-key") != changed.value(forHTTPHeaderField: "x-hd-request-key"))
        let differentText = try await tail(592_500, "Otro texto.")
        #expect(first.value(forHTTPHeaderField: "x-hd-request-key") != differentText.value(forHTTPHeaderField: "x-hd-request-key"))
    }
}
