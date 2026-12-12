import Foundation

/// Downloads the start of upcoming videos into the cache, a few at a time and at low priority.
///
/// Uses the same cache entries and loaders as playback, so a video that starts playing while it's
/// being prefetched shares the download instead of starting another.
actor Prefetcher {
    enum Outcome: Equatable, Sendable {
        case completed
        case cancelled
        /// The network policy didn't allow it (e.g. Low Data Mode).
        case skipped
        case failed
    }

    private struct Job {
        var url: URL
        var bytes: Int
    }

    private let store: EntryStore
    private let configuration: Spool.PrefetchConfiguration
    private let networkConditions: @Sendable () -> NetworkConditions

    /// Waiting jobs, oldest first.
    private var pending: [Job] = []
    private var running: [URL: Task<Void, Never>] = [:]
    /// How each URL's most recent prefetch ended.
    private(set) var outcomes: [URL: Outcome] = [:]

    init(
        store: EntryStore,
        configuration: Spool.PrefetchConfiguration,
        networkConditions: @escaping @Sendable () -> NetworkConditions
    ) {
        self.store = store
        self.configuration = configuration
        self.networkConditions = networkConditions
    }

    /// Queues a prefetch, unless one for `url` is already queued or running.
    func enqueue(_ url: URL, bytes: Int) {
        guard running[url] == nil, !pending.contains(where: { $0.url == url }) else { return }
        outcomes[url] = nil
        pending.append(Job(url: url, bytes: bytes))
        startJobs()
    }

    func cancel(_ url: URL) {
        if let index = pending.firstIndex(where: { $0.url == url }) {
            pending.remove(at: index)
            outcomes[url] = .cancelled
        }
        // A running job records its own outcome when it stops.
        running[url]?.cancel()
    }

    private func startJobs() {
        while running.count < configuration.maxConcurrentPrefetches, !pending.isEmpty {
            let job = pending.removeFirst()
            running[job.url] = Task(priority: .utility) {
                let outcome = await run(job)
                store.log(.debug, "Prefetch of \(job.url.logDescription): \(outcome)")
                running[job.url] = nil
                outcomes[job.url] = outcome
                startJobs()
            }
        }
    }

    private func run(_ job: Job) async -> Outcome {
        let conditions = networkConditions()
        if conditions.isConstrained && !configuration.allowsConstrainedNetwork
            || conditions.isExpensive && !configuration.allowsExpensiveNetwork
        {
            return .skipped
        }

        let user = UUID()
        let outcome: Outcome
        do {
            let loader = try await store.loader(for: job.url, user: user)
            let length = loader.metadata.contentLength
            let head = try await read(0..<min(job.bytes, length), from: loader)

            // For a file whose index comes after the media data, the start alone can't begin
            // playback, so fetch the end too if it fits in the same byte budget.
            // Any part of it that the head already covers is read back from the cache.
            if let tailStart = MP4.trailingBoxesOffset(head: head, contentLength: length),
                length - tailStart <= job.bytes
            {
                _ = try await read(tailStart..<length, from: loader)
            }
            outcome = .completed
        } catch {
            outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
        }
        await store.removeUser(user, for: job.url)
        return outcome
    }

    private func read(_ range: Range<Int>, from loader: RangeLoader) async throws -> Data {
        var data = Data()
        for try await chunk in try await loader.reader(for: range, priority: URLSessionTask.lowPriority) {
            data.append(chunk)
        }
        return data
    }
}

/// Properties of the current network path that the prefetch policy depends on.
public struct NetworkConditions: Sendable, Equatable {
    /// Cellular or a personal hotspot.
    public var isExpensive: Bool
    /// Low Data Mode is on.
    public var isConstrained: Bool

    public init(isExpensive: Bool, isConstrained: Bool) {
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}
