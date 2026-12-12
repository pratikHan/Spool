import Foundation

/// Where the bytes players received came from, and how fast they're arriving.
public struct CacheStats: Sendable, Equatable {
    /// Bytes handed to players that were already cached when asked for.
    public var bytesFromCache = 0
    /// Bytes handed to players that had to be downloaded first.
    public var bytesFromNetwork = 0
    /// Bytes per second over the last few seconds.
    ///
    /// For one item: network bytes delivered to it. Overall: every byte downloaded, prefetches
    /// included.
    public var downloadSpeed: Double = 0

    public var bytesServed: Int { bytesFromCache + bytesFromNetwork }

    /// The fraction of served bytes that came from the cache, or nil before any were served.
    public var hitRatio: Double? {
        bytesServed == 0 ? nil : Double(bytesFromCache) / Double(bytesServed)
    }

    public init(bytesFromCache: Int = 0, bytesFromNetwork: Int = 0, downloadSpeed: Double = 0) {
        self.bytesFromCache = bytesFromCache
        self.bytesFromNetwork = bytesFromNetwork
        self.downloadSpeed = downloadSpeed
    }
}

/// Collects `CacheStats` from any thread. An item's recorder also adds its counts to the overall one.
final class StatsRecorder: Sendable {
    /// How far back `downloadSpeed` looks.
    static let speedWindow: TimeInterval = 3

    /// What `downloadSpeed` measures.
    enum SpeedSource {
        /// Network bytes delivered to a player (an item's recorder).
        case served
        /// Bytes downloaded (the overall recorder).
        case downloads
    }

    private struct State {
        var stats = CacheStats()
        var samples: [(time: Date, bytes: Int)] = []

        mutating func prune(now: Date) {
            samples.removeAll { now.timeIntervalSince($0.time) > StatsRecorder.speedWindow }
        }
    }

    private let state = LockedValue(State())
    private let parent: StatsRecorder?
    private let speedSource: SpeedSource
    private let now: @Sendable () -> Date

    init(parent: StatsRecorder? = nil, speedSource: SpeedSource, now: @escaping @Sendable () -> Date = { .now }) {
        self.parent = parent
        self.speedSource = speedSource
        self.now = now
    }

    var snapshot: CacheStats {
        let now = now()
        return state.withLock { state in
            state.prune(now: now)
            var stats = state.stats
            stats.downloadSpeed = Double(state.samples.reduce(0) { $0 + $1.bytes }) / Self.speedWindow
            return stats
        }
    }

    func recordServed(fromCache: Int, fromNetwork: Int) {
        let now = now()
        state.withLock { state in
            state.stats.bytesFromCache += fromCache
            state.stats.bytesFromNetwork += fromNetwork
            if speedSource == .served, fromNetwork > 0 {
                state.samples.append((now, fromNetwork))
                state.prune(now: now)
            }
        }
        parent?.recordServed(fromCache: fromCache, fromNetwork: fromNetwork)
    }

    func recordDownloaded(_ bytes: Int) {
        guard speedSource == .downloads else { return }
        let now = now()
        state.withLock { state in
            state.samples.append((now, bytes))
            state.prune(now: now)
        }
    }
}
