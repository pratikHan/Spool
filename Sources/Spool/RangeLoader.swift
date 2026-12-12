import Foundation

/// Serves byte ranges of one video, from the cache entry where possible and the network otherwise.
///
/// The cache entry is the meeting point between downloads and readers: network chunks are
/// written to the entry, and readers always read from the entry. So one download feeds every
/// reader waiting on those bytes, and bytes reach readers as soon as they're written.
///
/// The loader must be the only writer to its entry, which lets it keep `available` in sync and
/// make every "cached or already downloading?" decision without an `await`, so actor reentrancy
/// can't start two downloads for the same bytes.
actor RangeLoader {
    let entry: CacheEntry
    let url: URL
    private let session: URLSession
    let metadata: CacheEntryMetadata
    private let chunkSize: Int
    private let flushThreshold: Int
    private let onResourceChanged: @Sendable (RangeLoader) -> Void
    private let downloadStats: StatsRecorder?
    private let log: Log

    /// Mirror of `entry.cachedRanges`, updated after each write.
    private var available: ByteRangeSet
    private var readers: [UUID: ReaderState] = [:]
    private var fetches: [UUID: Fetch] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private struct ReaderState {
        /// The bytes this reader hasn't returned yet.
        var remaining: Range<Int>
        /// The download this reader is waiting on, if any.
        var waitingOn: UUID?
        /// Set when that download fails; thrown by the reader's next read.
        var error: (any Error)?
        /// `URLSessionTask.priority` for downloads this reader starts.
        var priority: Float
        /// The bytes that weren't cached when the reader started: served, they count as network bytes.
        var missingAtStart: ByteRangeSet
        var stats: StatsRecorder?
    }

    private struct Fetch {
        var range: Range<Int>
        var task: Task<Void, Never>
    }

    /// - Parameters:
    ///   - chunkSize: Maximum bytes returned by one read, bounding memory use per reader.
    ///   - flushThreshold: Downloaded bytes between flushes of the cache entry.
    ///   - onResourceChanged: Called when the server turns out to have a different version of the
    ///     file, so the entry can be thrown away. Readers waiting on the download get
    ///     `DownloadError.resourceChanged`.
    ///   - downloadStats: Told about every byte downloaded.
    init(
        entry: CacheEntry,
        url: URL,
        session: URLSession,
        chunkSize: Int = 256 * 1024,
        flushThreshold: Int = 1024 * 1024,
        downloadStats: StatsRecorder? = nil,
        log: Log = .off,
        onResourceChanged: @escaping @Sendable (RangeLoader) -> Void = { _ in }
    ) async {
        self.entry = entry
        self.url = url
        self.session = session
        self.chunkSize = chunkSize
        self.flushThreshold = flushThreshold
        self.onResourceChanged = onResourceChanged
        self.downloadStats = downloadStats
        self.log = log
        metadata = await entry.metadata
        available = await entry.cachedRanges
    }

    /// Starts reading `range`. Bytes come back in order, in chunks of at most `chunkSize`.
    ///
    /// `priority` applies to downloads this reader starts. A download already in flight keeps its
    /// own priority, even if a reader with a higher one starts waiting on it.
    /// `stats` is told how many of the bytes returned came from the cache and how many from the network.
    func reader(
        for range: Range<Int>,
        priority: Float = URLSessionTask.defaultPriority,
        stats: StatsRecorder? = nil
    ) throws -> RangeReader {
        guard range.lowerBound >= 0, range.upperBound <= metadata.contentLength else {
            throw CacheEntryError.outOfBounds(range, contentLength: metadata.contentLength)
        }
        let id = UUID()
        var missing = ByteRangeSet()
        for gap in available.missing(in: range) {
            missing.insert(gap)
        }
        readers[id] = ReaderState(remaining: range, priority: priority, missingAtStart: missing, stats: stats)
        return RangeReader(loader: self, id: id)
    }

    // MARK: - Reading

    /// The next chunk for reader `id`, or nil when its range is done.
    func read(_ id: UUID) async throws -> Data? {
        while true {
            try Task.checkCancellation()
            guard let state = readers[id] else { throw CancellationError() }
            if let error = state.error {
                finishReader(id)
                throw error
            }
            let remaining = state.remaining
            guard !remaining.isEmpty else {
                finishReader(id)
                return nil
            }

            let offset = remaining.lowerBound
            if let cached = available.present(in: remaining).first, cached.lowerBound == offset {
                let chunk = offset..<min(cached.upperBound, offset + chunkSize)
                let data = try await entry.read(chunk)
                // The reader may have been cancelled while reading.
                guard readers[id] != nil else { throw CancellationError() }
                readers[id]?.remaining = chunk.upperBound..<remaining.upperBound
                readers[id]?.waitingOn = nil
                if let stats = state.stats {
                    let fromNetwork = state.missingAtStart.present(in: chunk).reduce(0) { $0 + $1.count }
                    stats.recordServed(fromCache: chunk.count - fromNetwork, fromNetwork: fromNetwork)
                }
                return data
            }

            readers[id]?.waitingOn = fetchCovering(offset, within: remaining, priority: state.priority)
            await waitForChange()
        }
    }

    func cancelReader(_ id: UUID) {
        finishReader(id)
        broadcast()
    }

    private func finishReader(_ id: UUID) {
        guard readers.removeValue(forKey: id) != nil else { return }
        cancelUnneededFetches()
    }

    // MARK: - Downloading

    /// The in-flight download that will deliver `offset`, starting one if there isn't any.
    private func fetchCovering(_ offset: Int, within remaining: Range<Int>, priority: Float) -> UUID {
        if let (id, _) = fetches.first(where: { $0.value.range.contains(offset) }) {
            return id
        }

        // Download the gap at `offset`, but stop where another download already begins.
        let gap = available.missing(in: offset..<remaining.upperBound)[0]
        let nextFetchStart = fetches.values.map(\.range.lowerBound).filter { $0 > offset }.min() ?? .max
        let range = offset..<min(gap.upperBound, nextFetchStart)

        let id = UUID()
        // Registered before any suspension point, so concurrent readers see it.
        fetches[id] = Fetch(range: range, task: Task { await runFetch(id, range: range, priority: priority) })
        return id
    }

    private func runFetch(_ id: UUID, range: Range<Int>, priority: Float) async {
        log(.debug, "Downloading bytes \(range.logDescription) of \(url.logDescription)")
        var failure: (any Error)?
        do {
            try await download(range, priority: priority)
            log(.debug, "Downloaded bytes \(range.logDescription) of \(url.logDescription)")
        } catch {
            failure = error
            if error is CancellationError || Task.isCancelled {
                log(.debug, "Cancelled download of bytes \(range.logDescription) of \(url.logDescription)")
            } else {
                log(.warning, "Download of bytes \(range.logDescription) of \(url.logDescription) failed: \(error)")
            }
        }

        fetches[id] = nil
        do {
            try await entry.flush()
        } catch {
            log(.error, "Couldn't save the cache index for \(url.logDescription): \(error)")
        }

        if case DownloadError.resourceChanged? = failure {
            onResourceChanged(self)
        }
        if let failure, !(failure is CancellationError) {
            for (readerID, state) in readers where state.waitingOn == id {
                readers[readerID]?.error = failure
            }
        }
        broadcast()
    }

    private func download(_ range: Range<Int>, priority: Float) async throws {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        // If the file changed, the server ignores the range and sends the new file with 200,
        // which `startOffset(for:requested:)` rejects instead of mixing two versions.
        if let validator = metadata.eTag ?? metadata.lastModified {
            request.setValue(validator, forHTTPHeaderField: "If-Range")
        }

        var offset: Int?
        var unflushed = 0
        for try await event in httpEvents(for: request, using: session, priority: priority) {
            switch event {
            case .response(let response):
                offset = try startOffset(for: response, requested: range)
            case .data(let data):
                guard let start = offset else { throw DownloadError.invalidResponse("Data before response") }
                // A server that ignores Range sends bytes past the requested end; keep only what's needed.
                let count = min(data.count, range.upperBound - start)
                if count > 0 {
                    try await entry.write(data.prefix(count), at: start)
                    available.insert(start..<(start + count))
                    downloadStats?.recordDownloaded(count)
                    offset = start + count
                    unflushed += count
                    broadcast()
                }
                if unflushed >= flushThreshold {
                    try await entry.flush()
                    unflushed = 0
                }
            }
            if offset == range.upperBound {
                return  // Ends the iteration, which cancels the request.
            }
        }

        try Task.checkCancellation()
        throw DownloadError.invalidResponse("Response ended at \(offset ?? 0), expected \(range.upperBound)")
    }

    /// Where the response body starts in the file, after checking it's the same version of the file.
    private func startOffset(for response: HTTPURLResponse, requested: Range<Int>) throws -> Int {
        // The ETag is the stronger validator; Last-Modified is only compared when there's no ETag,
        // as `If-Range` does.
        if let expected = metadata.eTag {
            if let eTag = response.value(forHTTPHeaderField: "ETag"), eTag != expected {
                throw DownloadError.resourceChanged
            }
        } else if let expected = metadata.lastModified,
            let lastModified = response.value(forHTTPHeaderField: "Last-Modified"), lastModified != expected
        {
            throw DownloadError.resourceChanged
        }

        switch response.statusCode {
        case 206:
            guard let header = response.value(forHTTPHeaderField: "Content-Range"),
                let contentRange = ContentRange(header)
            else { throw DownloadError.invalidResponse("Missing or invalid Content-Range") }
            guard contentRange.total == metadata.contentLength else { throw DownloadError.resourceChanged }
            guard contentRange.range.lowerBound == requested.lowerBound else {
                throw DownloadError.invalidResponse("Got \(header) for \(requested)")
            }
            return requested.lowerBound
        case 200:
            // The server ignored Range: the whole file follows, from byte 0.
            let length = response.expectedContentLength
            guard length < 0 || length == metadata.contentLength else { throw DownloadError.resourceChanged }
            return 0
        default:
            throw DownloadError.httpStatus(response.statusCode)
        }
    }

    /// Cancels downloads that no reader still needs, e.g. after a seek.
    private func cancelUnneededFetches() {
        for (id, fetch) in fetches where !readers.values.contains(where: { $0.remaining.overlaps(fetch.range) }) {
            fetch.task.cancel()
            // Removed now, so a new reader starts a fresh download instead of waiting on this one.
            fetches[id] = nil
        }
    }

    // MARK: - Waiting

    /// Suspends until a download writes bytes or ends, or a reader is cancelled.
    private func waitForChange() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.resumeWaiter(id) }
        }
    }

    private func resumeWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func broadcast() {
        let current = waiters
        waiters = [:]
        for continuation in current.values {
            continuation.resume()
        }
    }
}

/// Reads one byte range from a `RangeLoader`.
///
/// Iterate with `for try await chunk in reader`, or call `next()`. Call `cancel()` when the bytes
/// are no longer wanted (e.g. AVPlayer cancelled the request); releasing the reader does the same.
final class RangeReader: AsyncSequence, Sendable {
    typealias Element = Data

    private let loader: RangeLoader
    private let id: UUID

    fileprivate init(loader: RangeLoader, id: UUID) {
        self.loader = loader
        self.id = id
    }

    deinit {
        cancel()
    }

    func next() async throws -> Data? {
        try await loader.read(id)
    }

    func cancel() {
        Task { [loader, id] in await loader.cancelReader(id) }
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(reader: self)
    }

    struct Iterator: AsyncIteratorProtocol {
        let reader: RangeReader

        func next() async throws -> Data? {
            try await reader.next()
        }
    }
}
