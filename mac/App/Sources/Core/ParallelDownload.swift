import Darwin
import Foundation

/// Build 109 (M2): one large file over several HTTP range requests at once, resumable across
/// restarts. On some networks one connection to Hugging Face's CDN ran at about 0.2 MB/s (the
/// 3.8 GB of models took five hours) while eight ranged connections reached about 11 MB/s.
///
/// The file is written in place into `<part>` (sized up front, sparse) at each segment's offset;
/// `<part>.json` (the journal) records the URL, size and SHA-256 it is for and how far each
/// segment got, written every 16 MB (after an fsync of the part) and when the run ends however it
/// ends. A later run with the same URL, size and SHA-256 continues from there; anything else
/// starts over. The caller checks the SHA-256 of the whole file afterwards: the journal is only
/// ever trusted for where to continue, never for the content.
///
/// The server must answer a probe `Range: bytes=0-0` with 206 and `Content-Range: bytes 0-0/<size>`
/// of the expected size; otherwise `run` returns `.noRanges` at once and the caller downloads in
/// one stream as before. Each request goes to the original (fixed) URL: Hugging Face redirects it
/// to its CDN each time, so a signed CDN address that expires during a slow download does no harm.
final class ParallelDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Segment: Codable, Equatable {
        var start: Int64
        /// Exclusive.
        var end: Int64
        /// The first byte not yet written.
        var next: Int64
        var done: Bool { next >= end }
        var remaining: Int64 { max(0, end - next) }
    }
    struct Journal: Codable, Equatable {
        var url: String
        var size: Int64
        var sha256: String
        var segments: [Segment]
        var written: Int64 { segments.reduce(0) { $0 + ($1.next - $1.start) } }
    }
    enum Outcome: Equatable { case complete, noRanges }

    /// Segments of at most `segmentSize` bytes covering [0, size) in order, none empty.
    static func plan(size: Int64, segmentSize: Int64) -> [Segment] {
        guard size > 0 else { return [] }
        let step = max(1, segmentSize)
        return stride(from: Int64(0), to: size, by: Int(step)).map { Segment(start: $0, end: min(size, $0 + step), next: $0) }
    }

    /// The journal for this file, when it is for the same URL, size and SHA-256, its segments
    /// cover [0, size) in order and the part file has the full size; else nil (start over).
    static func resumable(_ journal: Journal?, url: URL, size: Int64, sha256: String, partSize: Int64?) -> Journal? {
        guard let j = journal, j.url == url.absoluteString, j.size == size, j.sha256 == sha256, partSize == size else { return nil }
        var expected: Int64 = 0
        for s in j.segments {
            guard s.start == expected, s.end > s.start, s.next >= s.start, s.next <= s.end else { return nil }
            expected = s.end
        }
        return expected == size ? j : nil
    }

    let url: URL
    let size: Int64
    let sha256: String
    let part: String
    var journalPath: String { part + ".json" }
    let connections: Int
    let segmentSize: Int64
    /// Tries per segment before the whole download fails (network errors, a short answer).
    var attempts = 5
    var retryDelay: TimeInterval = 1
    /// Progress goes out every this many bytes (and at the start and end).
    var progressStep: Int64 = 4 * 1024 * 1024

    private let configuration: URLSessionConfiguration
    private var session: URLSession!
    private let lock = NSLock()
    private var journal: Journal!
    private var fd: Int32 = -1
    /// task id → segment index.
    private var running: [Int: Int] = [:]
    private var tasks: [Int: URLSessionDataTask] = [:]
    private var failures: [Int: Int] = [:]
    private var waiting: [Int] = []
    private var failure: Error?
    private var cancelled = false
    private var finished = DispatchSemaphore(value: 0)
    private var sinceSync: Int64 = 0
    private var reported: Int64 = 0
    private var onProgress: ((Int64) -> Void)?

    init(url: URL, size: Int64, sha256: String, part: String, connections: Int = 8, segmentSize: Int64 = 64 * 1024 * 1024,
         configuration: URLSessionConfiguration = ParallelDownload.defaultConfiguration()) {
        self.url = url; self.size = size; self.sha256 = sha256; self.part = part
        self.connections = max(1, connections); self.segmentSize = max(1, segmentSize)
        self.configuration = configuration
        super.init()
    }

    static func defaultConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 16
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return config
    }

    func cancel() {
        lock.lock(); cancelled = true; let all = Array(tasks.values); lock.unlock()
        all.forEach { $0.cancel() }
        finished.signal()
    }

    /// Blocks until the file is complete in `part`, or the server takes no ranges (`.noRanges`:
    /// nothing written). `progress(bytes of this file in place)`, every 4 MB and at the end.
    /// Throws DictationError.cancelled, or the network's error once a segment ran out of tries.
    func run(progress: @escaping (Int64) -> Void) throws -> Outcome {
        lock.lock(); let stop = cancelled; lock.unlock()
        if stop { throw DictationError.cancelled }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.invalidateAndCancel() }

        let fm = FileManager.default
        let saved = (fm.contents(atPath: journalPath)).flatMap { try? JSONDecoder().decode(Journal.self, from: $0) }
        let partSize = (try? fm.attributesOfItem(atPath: part)[.size] as? NSNumber)?.int64Value
        if let resume = Self.resumable(saved, url: url, size: size, sha256: sha256, partSize: partSize) {
            journal = resume
        } else {
            guard try probe() else { return .noRanges }
            try? fm.removeItem(atPath: part)
            try? fm.removeItem(atPath: journalPath)
            journal = Journal(url: url.absoluteString, size: size, sha256: sha256, segments: Self.plan(size: size, segmentSize: segmentSize))
        }
        fd = open(part, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        // Closed under the lock: a late callback never writes to a reused descriptor.
        defer { lock.lock(); close(fd); fd = -1; lock.unlock() }
        guard ftruncate(fd, off_t(size)) == 0 else { throw CocoaError(.fileWriteOutOfSpace) }
        try saveJournal()

        lock.lock()
        onProgress = progress
        reported = journal.written
        waiting = journal.segments.indices.filter { !journal.segments[$0].done }
        let startWith = journal.written
        lock.unlock()
        progress(startWith)
        lock.lock(); startMore(); let idle = running.isEmpty; lock.unlock()
        if !idle { finished.wait() }

        lock.lock()
        let error = failure, stopNow = cancelled, done = journal.segments.allSatisfy(\.done), written = journal.written
        let refused = rangesRefused
        lock.unlock()
        if refused && !stopNow {
            lock.lock(); close(fd); fd = -1; lock.unlock()
            try? fm.removeItem(atPath: part)
            try? fm.removeItem(atPath: journalPath)
            return .noRanges
        }
        lock.lock(); _ = fsync(fd); try? saveJournal(); lock.unlock()
        if stopNow { throw DictationError.cancelled }
        if let error { throw error }
        guard done else { throw URLError(.networkConnectionLost) }
        progress(written)
        return .complete
    }

    /// `Range: bytes=0-0` → 206 with `Content-Range: bytes 0-0/<size>` of the expected size. On the
    /// run's own session (Astra r1: the same redirect handling as the segments), and cancelled at
    /// the response headers: a server that ignores the range never sends its body here.
    private func probe() throws -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        let done = DispatchSemaphore(value: 0)
        lock.lock()
        if cancelled { lock.unlock(); throw DictationError.cancelled }
        probeTask = task.taskIdentifier; probeDone = done; probeAnswer = nil; probeError = nil
        tasks[-1] = task
        lock.unlock()
        task.resume()
        done.wait()
        lock.lock()
        tasks[-1] = nil; probeTask = nil; probeDone = nil
        let stopNow = cancelled, response = probeAnswer, error = probeError
        lock.unlock()
        if stopNow { throw DictationError.cancelled }
        guard let response else { throw error ?? URLError(.badServerResponse) }
        guard response.statusCode == 206, let range = response.value(forHTTPHeaderField: "Content-Range"),
              let r = Self.contentRange(range) else { return false }
        return r.0 == 0 && r.1 == 0 && r.2 == size
    }
    private var probeTask: Int?
    private var probeDone: DispatchSemaphore?
    private var probeAnswer: HTTPURLResponse?
    private var probeError: Error?
    /// A segment's answer was not the range it asked for (a proxy or CDN that now ignores ranges):
    /// the run discards its part file and journal and says `.noRanges`, so the caller downloads in
    /// one stream instead of retrying ranges forever.
    private var rangesRefused = false
    /// Segments whose last answer was not their range (416, another or a shorter range).
    private var badRange = Set<Int>()

    /// `bytes <first>-<last>/<total>` → (first, last, total).
    static func contentRange(_ header: String) -> (Int64, Int64, Int64)? {
        let text = header.trimmingCharacters(in: .whitespaces)
        guard text.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = text.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]) else { return nil }
        let range = parts[0].split(separator: "-")
        guard range.count == 2, let first = Int64(range[0]), let last = Int64(range[1]) else { return nil }
        return (first, last, total)
    }

    /// Starts segments until `connections` run (lock held).
    private func startMore() {
        while running.count < connections, failure == nil, !cancelled, !waiting.isEmpty {
            let index = waiting.removeFirst()
            let s = journal.segments[index]
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            request.setValue("bytes=\(s.next)-\(s.end - 1)", forHTTPHeaderField: "Range")
            let task = session.dataTask(with: request)
            running[task.taskIdentifier] = index
            tasks[task.taskIdentifier] = task
            task.resume()
        }
        if running.isEmpty && (waiting.isEmpty || failure != nil || cancelled) { finished.signal() }
    }

    private func saveJournal() throws {
        let data = try JSONEncoder().encode(journal)
        try data.write(to: URL(fileURLWithPath: journalPath), options: .atomic)
    }

    // MARK: URLSessionDataDelegate (one at a time: the delegate queue is serial)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        if dataTask.taskIdentifier == probeTask {
            // The headers are all the probe needs.
            probeAnswer = response as? HTTPURLResponse
            let done = probeDone; probeDone = nil
            lock.unlock()
            completionHandler(.cancel); done?.signal(); return
        }
        guard let index = running[dataTask.taskIdentifier] else { lock.unlock(); completionHandler(.cancel); return }
        let s = journal.segments[index]
        lock.unlock()
        guard let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        // Not a range answer at all, or one of another file: ranges are off the table for this run.
        if http.statusCode != 206 && (200..<300).contains(http.statusCode)
            || http.statusCode == 206 && (http.value(forHTTPHeaderField: "Content-Range").flatMap(Self.contentRange)?.2 ?? -1) != size {
            lock.lock(); rangesRefused = true; failure = failure ?? URLError(.badServerResponse); lock.unlock()
            completionHandler(.cancel); cancelAllAfterFailure(); return
        }
        // Exactly the bytes asked for, or this answer is not used (and the segment is tried again).
        guard http.statusCode == 206, let header = http.value(forHTTPHeaderField: "Content-Range"), let range = Self.contentRange(header),
              range.0 == s.next, range.1 == s.end - 1 else {
            // 416, a shortened or shifted range: if that is still the answer when the retries run
            // out, ranges are off (Astra r2), not just this run.
            lock.lock(); badRange.insert(index); lock.unlock()
            completionHandler(.cancel); return
        }
        lock.lock(); badRange.remove(index); lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let index = running[dataTask.taskIdentifier], !cancelled, fd >= 0 else { lock.unlock(); return }
        var s = journal.segments[index]
        let count = min(Int64(data.count), s.remaining)
        guard count > 0 else { lock.unlock(); dataTask.cancel(); return }
        let wrote = data.withUnsafeBytes { raw in pwrite(fd, raw.baseAddress, Int(count), off_t(s.next)) }
        guard wrote == Int(count) else {
            failure = failure ?? CocoaError(.fileWriteOutOfSpace)
            lock.unlock(); cancelAllAfterFailure(); return
        }
        s.next += count
        journal.segments[index] = s
        sinceSync += count
        let written = journal.written
        var report: ((Int64) -> Void)?
        if written - reported >= progressStep { reported = written; report = onProgress }
        if sinceSync >= 16 * 1024 * 1024 {
            sinceSync = 0
            _ = fsync(fd)
            try? saveJournal()
        }
        lock.unlock()
        report?(written)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // The CDN gets the same range (URLSession usually keeps it; this makes sure).
        var next = request
        if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") { next.setValue(range, forHTTPHeaderField: "Range") }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if task.taskIdentifier == probeTask {
            probeError = error
            let done = probeDone; probeDone = nil
            lock.unlock(); done?.signal(); return
        }
        guard let index = running.removeValue(forKey: task.taskIdentifier) else { lock.unlock(); return }
        tasks[task.taskIdentifier] = nil
        if cancelled || failure != nil { startMore(); lock.unlock(); return }
        if journal.segments[index].done {
            failures[index] = nil
            startMore(); lock.unlock(); return
        }
        // Short, refused or broken: again from where it got to, a few times, a little later each time.
        let tries = (failures[index] ?? 0) + 1
        failures[index] = tries
        // The range was answered but its body ended early without an error: a shortened range too.
        if error == nil { badRange.insert(index) }
        if tries >= attempts {
            // Astra r2: still not the range asked for: part and journal go, one stream instead
            // (as for a server without ranges), so a later attempt cannot repeat this forever.
            if badRange.contains(index) { rangesRefused = true }
            failure = failure ?? error ?? URLError(.badServerResponse)
            lock.unlock(); cancelAllAfterFailure(); return
        }
        let delay = retryDelay * pow(2, Double(tries - 1))
        // Counted as running while it waits, so the run does not end in between.
        running[-1000 - index] = index
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.running[-1000 - index] = nil
            if !self.cancelled && self.failure == nil { self.waiting.insert(index, at: 0) }
            self.startMore()
            self.lock.unlock()
        }
    }

    private func cancelAllAfterFailure() {
        lock.lock(); let all = Array(tasks.values); let idle = running.isEmpty; lock.unlock()
        all.forEach { $0.cancel() }
        if idle { finished.signal() }
    }
}
