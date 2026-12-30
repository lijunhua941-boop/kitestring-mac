import CryptoKit
import Darwin
import XCTest

/// Build 109 (M2): ParallelDownload against a stand-in server (a URLProtocol on the session):
/// segment planning, ranged requests in parallel, retry after a broken answer, resume after a
/// restart (journal), one stream when the server takes no ranges, and the downloader end to end
/// with its SHA-256 check and progress.
final class ParallelDownloadTests: XCTestCase {
    var root = ""
    override func setUpWithError() throws {
        var template = Array("/tmp/kite-ranged-test.XXXXXX".utf8CString)
        root = String(cString: mkdtemp(&template)!)
        RangeStub.reset()
    }
    override func tearDownWithError() throws {
        if !root.isEmpty { try? FileManager.default.removeItem(atPath: root) }
    }

    /// Serves `RangeStub.body` at https://stub.test/…, honouring `Range` when `ranges` is on.
    final class RangeStub: URLProtocol {
        struct State {
            var body = Data()
            var ranges = true
            /// Astra r2: a proxy that answers segment ranges (not the 0-0 probe) with 416, or with a
            /// shortened 206.
            var segments: SegmentAnswer = .exact
            enum SegmentAnswer { case exact, refused416, shortened }
            /// Answers of this many requests (counted from 1) break off after `breakAfter` bytes.
            var breakRequests: Set<Int> = []
            var breakAfter = 0
            var requests: [String] = []
            var served: Int64 = 0
            var active = 0
            var maxActive = 0
        }
        static let lock = NSLock()
        nonisolated(unsafe) static var state = State()
        static func reset() { lock.withLock { state = State() } }
        static func with<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&state) } }

        private var stopped = false
        private let stopLock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.test" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() { stopLock.withLock { stopped = true }; leave() }
        /// A request stops counting as active once, when it ends or is cancelled (the probe is
        /// cancelled at its headers, before its stub thread notices).
        private var left = false
        private func leave() {
            let first = stopLock.withLock { () -> Bool in defer { left = true }; return !left }
            if first { Self.with { $0.active -= 1 } }
        }

        override func startLoading() {
            let range = request.value(forHTTPHeaderField: "Range")
            let (body, honour, number) = Self.with { s -> (Data, Bool, Int) in
                s.requests.append(range ?? "-"); s.active += 1; s.maxActive = max(s.maxActive, s.active)
                return (s.body, s.ranges, s.requests.count)
            }
            let (breaks, breakAfter, answer) = Self.with { ($0.breakRequests.contains(number), $0.breakAfter, $0.segments) }
            var slice = body
            var status = 200
            var headers = ["Content-Type": "application/octet-stream"]
            if honour, let range, let (first, asked) = Self.parse(range, size: body.count) {
                var last = asked
                let probe = range == "bytes=0-0"
                if !probe && answer == .refused416 {
                    status = 416; slice = Data(); headers["Content-Range"] = "bytes */\(body.count)"
                } else {
                    if !probe && answer == .shortened { last = min(last, first + 999) }
                    slice = body.subdata(in: first..<(last + 1))
                    status = 206
                    headers["Content-Range"] = "bytes \(first)-\(last)/\(body.count)"
                }
            }
            headers["Content-Length"] = String(slice.count)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            let client = self.client
            DispatchQueue.global().async {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                var offset = 0
                let step = 32 * 1024
                while offset < slice.count {
                    if self.stopLock.withLock({ self.stopped }) { break }
                    if breaks && offset >= breakAfter {
                        self.leave()
                        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                        return
                    }
                    let end = min(slice.count, offset + step)
                    client?.urlProtocol(self, didLoad: slice.subdata(in: offset..<end))
                    Self.with { $0.served += Int64(end - offset) }
                    offset = end
                    usleep(500)
                }
                self.leave()
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        static func parse(_ header: String, size: Int) -> (Int, Int)? {
            guard header.hasPrefix("bytes=") else { return nil }
            let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2, let first = Int(parts[0]) else { return nil }
            let last = Int(parts[1]).map { min($0, size - 1) } ?? size - 1
            return first <= last ? (first, last) : nil
        }
    }

    var configuration: URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [RangeStub.self]
        return c
    }
    func payload(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }
    func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    let url = URL(string: "https://stub.test/resolve/0123456789abcdef0123456789abcdef01234567/model.bin")!

    func testSingleStreamCancellationAndSessionRelease() throws {
        let body = Data(repeating: 7, count: 10 * 1024 * 1024)
        RangeStub.with { $0.body = body }
        let l = DictationLayout(runtime: root + "/runtime", home: root + "/support", logs: root + "/logs")
        let item = DictationAsset(id: "m", title: "M", url: url, size: Int64(body.count), sha256: sha(body),
                                  unpack: "none", file: "model.bin", check: "model.bin")
        weak var observed: DictationDownloader?
        try autoreleasepool {
            let loader = DictationDownloader(layout: l, stubbed: configuration)
            observed = loader
            var stoppedAt: Int64?
            XCTAssertThrowsError(try loader.run([item]) { current, total in
                guard stoppedAt == nil, current > 0, current < total else { return }
                stoppedAt = current
                loader.cancel()
            }) { XCTAssertEqual($0 as? DictationError, .cancelled) }
            XCTAssertNotNil(stoppedAt)
            XCTAssertEqual(RangeStub.with { $0.requests }, ["-"])
            XCTAssertFalse(l.installed(item))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: l.downloads), [])
        }
        for _ in 0..<300 where observed != nil { usleep(10_000) }
        XCTAssertNil(observed, "the URL session must release the downloader")
    }

    func testPlanCoversTheFileOnce() {
        XCTAssertEqual(ParallelDownload.plan(size: 0, segmentSize: 10), [])
        let plan = ParallelDownload.plan(size: 25, segmentSize: 10)
        XCTAssertEqual(plan.map { [$0.start, $0.end, $0.next] }, [[0, 10, 0], [10, 20, 10], [20, 25, 20]])
        let big = ParallelDownload.plan(size: 3_800_000_123, segmentSize: 64 << 20)
        XCTAssertEqual(big.first?.start, 0)
        XCTAssertEqual(big.last?.end, 3_800_000_123)
        XCTAssertTrue(zip(big, big.dropFirst()).allSatisfy { $0.end == $1.start })
        XCTAssertEqual(ParallelDownload.contentRange("bytes 0-0/1234")?.2, 1234)
        XCTAssertNil(ParallelDownload.contentRange("bytes */1234"))
        // A journal is only resumed for the same file, with segments that still cover it.
        let j = ParallelDownload.Journal(url: url.absoluteString, size: 25, sha256: "a", segments: plan)
        XCTAssertNotNil(ParallelDownload.resumable(j, url: url, size: 25, sha256: "a", partSize: 25))
        XCTAssertNil(ParallelDownload.resumable(j, url: url, size: 25, sha256: "b", partSize: 25), "another checksum")
        XCTAssertNil(ParallelDownload.resumable(j, url: url, size: 25, sha256: "a", partSize: 24), "the part file was cut")
        XCTAssertNil(ParallelDownload.resumable(j, url: URL(string: "https://stub.test/other")!, size: 25, sha256: "a", partSize: 25))
        var gap = j; gap.segments.remove(at: 1)
        XCTAssertNil(ParallelDownload.resumable(gap, url: url, size: 25, sha256: "a", partSize: 25), "a hole")
        var past = j; past.segments[0].next = 11
        XCTAssertNil(ParallelDownload.resumable(past, url: url, size: 25, sha256: "a", partSize: 25), "past its end")
    }

    func testParallelRangesAndARetry() throws {
        let body = payload(3 * 1024 * 1024 + 4321)
        RangeStub.with { $0.body = body; $0.breakRequests = [3]; $0.breakAfter = 100_000 }
        let part = root + "/model.bin.part"
        let d = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 4,
                                 segmentSize: 256 * 1024, configuration: configuration)
        d.retryDelay = 0.01; d.progressStep = 64 * 1024
        var reports: [Int64] = []
        XCTAssertEqual(try d.run { reports.append($0) }, .complete)
        XCTAssertEqual(FileManager.default.contents(atPath: part), body)
        let state = RangeStub.with { $0 }
        XCTAssertEqual(state.requests.first, "bytes=0-0", "a probe first")
        XCTAssertEqual(state.requests.count, 1 + 13 + 1, "13 segments, one of them again after it broke off: \(state.requests)")
        XCTAssertGreaterThan(state.maxActive, 1, "in parallel")
        XCTAssertLessThanOrEqual(state.maxActive, 4, "at most `connections` at once")
        XCTAssertEqual(reports.last, Int64(body.count))
        XCTAssertEqual(reports, reports.sorted(), "progress never goes back")
        let journal = try JSONDecoder().decode(ParallelDownload.Journal.self, from: Data(contentsOf: URL(fileURLWithPath: part + ".json")))
        XCTAssertTrue(journal.segments.allSatisfy(\.done))
    }

    func testResumesAfterARestart() throws {
        let body = payload(2 * 1024 * 1024)
        RangeStub.with { $0.body = body }
        let part = root + "/model.bin.part"
        func make() -> ParallelDownload {
            let d = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 3,
                                     segmentSize: 128 * 1024, configuration: configuration)
            d.progressStep = 32 * 1024
            return d
        }
        let first = make()
        XCTAssertThrowsError(try first.run { if $0 >= Int64(body.count) / 2 { first.cancel() } }) {
            XCTAssertEqual($0 as? DictationError, .cancelled)
        }
        let saved = try JSONDecoder().decode(ParallelDownload.Journal.self, from: Data(contentsOf: URL(fileURLWithPath: part + ".json")))
        XCTAssertGreaterThanOrEqual(saved.written, Int64(body.count) / 2, "where it got to is kept")
        XCTAssertLessThan(saved.written, Int64(body.count))
        RangeStub.with { $0.requests = []; $0.served = 0 }
        var start: Int64?
        XCTAssertEqual(try make().run { if start == nil { start = $0 } }, .complete)
        XCTAssertEqual(start, saved.written, "progress starts where the last run stopped")
        XCTAssertEqual(FileManager.default.contents(atPath: part), body)
        let again = RangeStub.with { $0 }
        XCTAssertFalse(again.requests.contains("bytes=0-0"), "no probe when resuming: \(again.requests)")
        XCTAssertLessThanOrEqual(again.served, Int64(body.count) - saved.written, "only what was missing is fetched again")
    }

    func testNoRangesMeansOneStream() throws {
        let body = payload(8 * 1024 * 1024)
        RangeStub.with { $0.body = body; $0.ranges = false }
        let part = root + "/model.bin.part"
        let d = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, configuration: configuration)
        XCTAssertEqual(try d.run { _ in }, .noRanges)
        XCTAssertFalse(FileManager.default.fileExists(atPath: part), "nothing written")
        // Astra r1: the probe stops at the headers; the body of a server that ignores ranges is not fetched.
        usleep(200_000)
        XCTAssertLessThan(RangeStub.with { $0.served }, Int64(1024 * 1024), "probe body not downloaded")
    }

    /// Astra r2: a resumed download whose proxy answers 416, or keeps shortening the ranges: after
    /// the retries, part and journal go and the downloader finishes in one stream.
    func testResumeWith416OrShortRangesFallsBackToOneStream() throws {
        for answer in [RangeStub.State.SegmentAnswer.refused416, .shortened] {
            RangeStub.reset()
            let body = payload(1024 * 1024)
            RangeStub.with { $0.body = body }
            try? FileManager.default.removeItem(atPath: root + "/support")
            let l = DictationLayout(runtime: root + "/App.app/Contents/Resources/Dictation", home: root + "/support", logs: root + "/logs")
            try FileManager.default.createDirectory(atPath: l.downloads, withIntermediateDirectories: true)
            let part = l.downloads + "/model.bin.part"
            let first = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 2,
                                         segmentSize: 128 * 1024, configuration: configuration)
            first.progressStep = 32 * 1024
            XCTAssertThrowsError(try first.run { if $0 >= Int64(body.count) / 2 { first.cancel() } })
            XCTAssertTrue(FileManager.default.fileExists(atPath: part + ".json"), "\(answer): a journal to resume")
            RangeStub.with { $0.segments = answer }
            let again = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 2,
                                         segmentSize: 128 * 1024, configuration: configuration)
            again.retryDelay = 0.01
            XCTAssertEqual(try again.run { _ in }, .noRanges, "\(answer)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: part), "\(answer): part discarded")
            XCTAssertFalse(FileManager.default.fileExists(atPath: part + ".json"), "\(answer): journal discarded")
            // End to end: resume once more from a fresh journal, the downloader falls back and finishes.
            RangeStub.with { $0.segments = .exact }
            let third = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 2,
                                         segmentSize: 128 * 1024, configuration: configuration)
            third.progressStep = 32 * 1024
            XCTAssertThrowsError(try third.run { if $0 >= Int64(body.count) / 2 { third.cancel() } })
            RangeStub.with { $0.segments = answer }
            let asset = DictationAsset(id: "m", title: "M", url: url, size: Int64(body.count), sha256: sha(body), unpack: "none", file: "model.bin", check: "model.bin")
            let loader = DictationDownloader(layout: l, stubbed: configuration)
            loader.parallelMinimum = 1; loader.segmentSize = 128 * 1024; loader.connections = 2
            loader.parallelRetryDelay = 0.01
            try loader.run([asset]) { _, _ in }
            XCTAssertEqual(FileManager.default.contents(atPath: l.models + "/model.bin"), body, "\(answer)")
        }
    }

    /// Astra r1: a resumed download whose server (or a proxy) no longer takes ranges does not retry
    /// forever: part and journal go, the caller downloads in one stream, and that completes.
    func testResumeWithoutRangesFallsBackToOneStream() throws {
        let body = payload(2 * 1024 * 1024)
        RangeStub.with { $0.body = body }
        let part = root + "/support/downloads/model.bin.part"
        try FileManager.default.createDirectory(atPath: root + "/support/downloads", withIntermediateDirectories: true)
        let first = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 3,
                                     segmentSize: 128 * 1024, configuration: configuration)
        first.progressStep = 32 * 1024
        XCTAssertThrowsError(try first.run { if $0 >= Int64(body.count) / 2 { first.cancel() } })
        XCTAssertTrue(FileManager.default.fileExists(atPath: part + ".json"))
        RangeStub.with { $0.ranges = false; $0.requests = [] }
        let again = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 3,
                                     segmentSize: 128 * 1024, configuration: configuration)
        again.retryDelay = 0.01
        XCTAssertEqual(try again.run { _ in }, .noRanges)
        XCTAssertFalse(FileManager.default.fileExists(atPath: part), "part discarded")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part + ".json"), "journal discarded")
        // The downloader does exactly that end to end: one stream, checked.
        try FileManager.default.createDirectory(atPath: root + "/support/downloads", withIntermediateDirectories: true)
        let l = DictationLayout(runtime: root + "/App.app/Contents/Resources/Dictation", home: root + "/support", logs: root + "/logs")
        let first2 = ParallelDownload(url: url, size: Int64(body.count), sha256: sha(body), part: part, connections: 3,
                                      segmentSize: 128 * 1024, configuration: configuration)
        RangeStub.with { $0.ranges = true }
        first2.progressStep = 32 * 1024
        XCTAssertThrowsError(try first2.run { if $0 >= Int64(body.count) / 2 { first2.cancel() } })
        RangeStub.with { $0.ranges = false }
        let asset = DictationAsset(id: "m", title: "M", url: url, size: Int64(body.count), sha256: sha(body), unpack: "none", file: "model.bin", check: "model.bin")
        let loader = DictationDownloader(layout: l, stubbed: configuration)
        loader.parallelMinimum = 1; loader.segmentSize = 128 * 1024; loader.connections = 3
        try loader.run([asset]) { _, _ in }
        XCTAssertEqual(FileManager.default.contents(atPath: l.models + "/model.bin"), body)
    }

    /// The downloader end to end: ranged when the server takes ranges, one stream when it does not;
    /// the SHA-256 is checked either way and the progress ends at the total.
    func testDownloaderUsesRangesAndChecks() throws {
        let body = payload(1_500_000)
        RangeStub.with { $0.body = body }
        let l = DictationLayout(runtime: root + "/App.app/Contents/Resources/Dictation", home: root + "/support", logs: root + "/logs")
        let asset = DictationAsset(id: "m", title: "M", url: url, size: Int64(body.count), sha256: sha(body), unpack: "none", file: "model.bin", check: "model.bin")
        func loader() -> DictationDownloader {
            let d = DictationDownloader(layout: l, stubbed: configuration)
            d.parallelMinimum = 1; d.segmentSize = 256 * 1024; d.connections = 4
            return d
        }
        var reports: [(Int64, Int64)] = []
        try loader().run([asset]) { reports.append(($0, $1)) }
        XCTAssertEqual(FileManager.default.contents(atPath: l.models + "/model.bin"), body)
        XCTAssertEqual(reports.last?.0, Int64(body.count))
        XCTAssertEqual(reports.last?.1, Int64(body.count))
        XCTAssertGreaterThan(RangeStub.with { $0.requests.count }, 2, "ranged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: l.downloads), "no part or journal left")
        // A wrong checksum: nothing kept, the error names the model.
        try FileManager.default.removeItem(atPath: l.models)
        RangeStub.reset(); RangeStub.with { $0.body = body }
        let bad = DictationAsset(id: "m", title: "M", url: url, size: Int64(body.count), sha256: String(repeating: "0", count: 64), unpack: "none", file: "model.bin", check: "model.bin")
        XCTAssertThrowsError(try loader().run([bad]) { _, _ in }) { XCTAssertEqual($0 as? DictationError, .checksum("M")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: l.downloads + "/model.bin"))
    }
}
