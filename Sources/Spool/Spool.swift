import AVFoundation
import Network

/// Caches progressive HTTP video to disk while it plays with `AVPlayer`.
///
/// ```swift
/// let item = Spool.shared.playerItem(for: videoURL)
/// player.replaceCurrentItem(with: item)
/// ```
///
/// The first play streams from the network and writes the bytes to disk as they arrive.
/// Later plays read from disk, and only missing byte ranges are downloaded, so seeking works
/// anywhere even when a video is only partly cached.
public final class Spool: Sendable {
    /// How a ``Spool`` stores, limits, validates and logs its cache.
    public struct Configuration {
        /// Where cached videos are stored. Excluded from backups.
        public var directory: URL
        /// Used for every network request Spool makes.
        public var sessionConfiguration: URLSessionConfiguration
        /// Identifies a video in the cache. Two URLs with the same key share one cache entry.
        ///
        /// Defaults to the full URL. For signed CDN URLs whose token changes but whose video doesn't,
        /// return something stable, such as the URL without its query string.
        public var cacheKey: @Sendable (URL) -> String
        /// Most bytes of video to keep. Over it, the least recently used videos are evicted,
        /// except pinned ones and ones in use. Nil means no limit.
        public var maxDiskSize: Int?
        /// Videos unused for longer than this are evicted, except pinned ones. Nil means no limit.
        public var maxAge: TimeInterval?
        /// How long to trust a cached video before checking with the server that it hasn't changed
        /// (one tiny request when it's next played). Nil means only check when bytes are downloaded.
        ///
        /// A video that changed is downloaded again. If the check fails, e.g. offline, the cached
        /// copy plays.
        public var revalidationInterval: TimeInterval?
        /// Limits for ``Spool/prefetch(_:bytes:)``.
        public var prefetch: PrefetchConfiguration
        /// The lowest level of messages to log, or nil (the default) for no logging.
        public var logLevel: LogLevel?
        /// Receives log messages at `logLevel` and above. Defaults to the unified logging system.
        public var logHandler: @Sendable (LogLevel, String) -> Void

        public init(
            directory: URL = Spool.defaultDirectory,
            sessionConfiguration: URLSessionConfiguration = .default,
            cacheKey: @escaping @Sendable (URL) -> String = { $0.absoluteString },
            maxDiskSize: Int? = 500 * 1024 * 1024,
            maxAge: TimeInterval? = 7 * 24 * 60 * 60,
            revalidationInterval: TimeInterval? = nil,
            prefetch: PrefetchConfiguration = PrefetchConfiguration(),
            logLevel: LogLevel? = nil,
            logHandler: @escaping @Sendable (LogLevel, String) -> Void = Spool.systemLogHandler
        ) {
            self.directory = directory
            self.sessionConfiguration = sessionConfiguration
            self.cacheKey = cacheKey
            self.maxDiskSize = maxDiskSize
            self.maxAge = maxAge
            self.revalidationInterval = revalidationInterval
            self.prefetch = prefetch
            self.logLevel = logLevel
            self.logHandler = logHandler
        }
    }

    /// Limits for `prefetch(_:bytes:)`. Playback itself always uses whatever network is available.
    public struct PrefetchConfiguration: Sendable {
        /// Prefetches running at once; others wait their turn.
        public var maxConcurrentPrefetches: Int
        /// Whether to prefetch on cellular or a personal hotspot.
        public var allowsExpensiveNetwork: Bool
        /// Whether to prefetch when the user has turned on Low Data Mode.
        public var allowsConstrainedNetwork: Bool

        public init(
            maxConcurrentPrefetches: Int = 2,
            allowsExpensiveNetwork: Bool = true,
            allowsConstrainedNetwork: Bool = false
        ) {
            precondition(maxConcurrentPrefetches > 0, "at least one prefetch must be able to run")
            self.maxConcurrentPrefetches = maxConcurrentPrefetches
            self.allowsExpensiveNetwork = allowsExpensiveNetwork
            self.allowsConstrainedNetwork = allowsConstrainedNetwork
        }
    }

    /// A cache with the default configuration.
    public static let shared = Spool()

    /// `Library/Caches/Spool`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Spool", isDirectory: true)
    }

    let store: EntryStore
    let prefetcher: Prefetcher
    /// Every item's counts, plus the speed of all downloads.
    let overallStats = StatsRecorder(speedSource: .downloads)
    /// Prefetch commands, consumed in order by one task, so a `cancelPrefetch` can't overtake the
    /// `prefetch` it's meant to cancel.
    private let prefetchCommands: AsyncStream<PrefetchCommand>.Continuation
    private let pathMonitor: NWPathMonitor?

    private enum PrefetchCommand {
        case start(URL, bytes: Int)
        case cancel(URL)
    }

    /// Creates a cache. Keep it for as long as its videos play, typically the life of the app, and
    /// use one instance per cache directory.
    public convenience init(configuration: Configuration = Configuration()) {
        self.init(configuration: configuration, networkConditions: nil)
    }

    /// - Parameter networkConditions: Overrides the live network path, for tests.
    init(configuration: Configuration, networkConditions: (@Sendable () -> NetworkConditions)?) {
        store = EntryStore(
            directory: configuration.directory,
            session: URLSession(configuration: configuration.sessionConfiguration),
            cacheKey: configuration.cacheKey,
            limits: EntryStore.Limits(
                maxDiskSize: configuration.maxDiskSize,
                maxAge: configuration.maxAge,
                revalidationInterval: configuration.revalidationInterval
            ),
            downloadStats: overallStats,
            log: Log(level: configuration.logLevel, handler: configuration.logHandler)
        )

        if let networkConditions {
            pathMonitor = nil
            prefetcher = Prefetcher(
                store: store,
                configuration: configuration.prefetch,
                networkConditions: networkConditions
            )
        } else {
            let monitor = NWPathMonitor()
            let current = LockedValue(NetworkConditions(isExpensive: false, isConstrained: false))
            monitor.pathUpdateHandler = { path in
                current.withLock {
                    $0 = NetworkConditions(isExpensive: path.isExpensive, isConstrained: path.isConstrained)
                }
            }
            monitor.start(queue: DispatchQueue(label: "Spool.NWPathMonitor"))
            pathMonitor = monitor
            prefetcher = Prefetcher(store: store, configuration: configuration.prefetch) {
                current.withLock { $0 }
            }
        }

        let (commands, continuation) = AsyncStream.makeStream(of: PrefetchCommand.self)
        prefetchCommands = continuation
        Task { [prefetcher] in
            for await command in commands {
                switch command {
                case .start(let url, let bytes): await prefetcher.enqueue(url, bytes: bytes)
                case .cancel(let url): await prefetcher.cancel(url)
                }
            }
        }
    }

    deinit {
        prefetchCommands.finish()
        pathMonitor?.cancel()
    }

    /// An asset that plays `url` through the cache.
    ///
    /// Only `http` and `https` URLs are cached; other URLs (such as local files) get a plain asset.
    /// The returned asset's `url` uses a private scheme (`spool-https://…`), which is how
    /// AVFoundation hands its requests to Spool.
    public func asset(for url: URL) -> AVURLAsset {
        guard let spoolURL = url.spoolURL else { return AVURLAsset(url: url) }
        return SpoolAsset(
            url: spoolURL,
            delegate: ResourceLoaderDelegate(url: url, store: store, overallStats: overallStats)
        )
    }

    /// A player item that plays `url` through the cache. See ``asset(for:)``.
    public func playerItem(for url: URL) -> AVPlayerItem {
        AVPlayerItem(asset: asset(for: url))
    }

    /// Totals for every item played through this `Spool` since it was created.
    /// `downloadSpeed` covers all downloads, prefetches included.
    public var stats: CacheStats { overallStats.snapshot }

    /// What `item` has received so far, or nil if it doesn't play through Spool.
    @MainActor
    public func stats(for item: AVPlayerItem) -> CacheStats? {
        stats(for: item.asset)
    }

    /// What `asset` has received so far, or nil if it doesn't play through Spool.
    public func stats(for asset: AVAsset) -> CacheStats? {
        (asset as? SpoolAsset)?.stats
    }

    /// Downloads the start of `url` into the cache, so it starts instantly when played.
    ///
    /// Runs in the background at low priority, a few at a time (see `PrefetchConfiguration`).
    /// Does nothing if a prefetch of `url` is already queued or running, or if it isn't http(s).
    /// For MP4 files whose index is at the end, the end of the file is fetched too when it fits
    /// within `bytes`, since playback can't start without it.
    public func prefetch(_ url: URL, bytes: Int = 1024 * 1024) {
        guard url.spoolURL != nil, bytes > 0 else { return }
        prefetchCommands.yield(.start(url, bytes: bytes))
    }

    /// Stops a queued or running prefetch, e.g. when the user scrolls past the video.
    /// Bytes already downloaded stay cached.
    public func cancelPrefetch(_ url: URL) {
        prefetchCommands.yield(.cancel(url))
    }
}

/// Keeps the resource loader delegate alive as long as the asset, since `AVAssetResourceLoader`
/// only holds its delegate weakly.
final class SpoolAsset: AVURLAsset, @unchecked Sendable {
    private let loaderDelegate: ResourceLoaderDelegate

    var stats: CacheStats { loaderDelegate.stats.snapshot }

    init(url: URL, delegate: ResourceLoaderDelegate) {
        loaderDelegate = delegate
        super.init(url: url, options: nil)
        resourceLoader.setDelegate(delegate, queue: delegate.queue)
    }
}

extension URL {
    private static let schemePrefix = "spool-"

    /// This URL with its scheme prefixed (`https` → `spool-https`), or nil if it isn't http(s).
    ///
    /// AVFoundation only asks a resource loader delegate about URLs it can't load itself, so the
    /// real scheme is hidden from it.
    var spoolURL: URL? {
        guard let scheme = scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return replacingScheme(with: Self.schemePrefix + scheme)
    }

    /// The original URL for a `spoolURL`, or nil if this isn't one.
    var originalURL: URL? {
        guard let scheme = scheme?.lowercased(), scheme.hasPrefix(Self.schemePrefix) else { return nil }
        return replacingScheme(with: String(scheme.dropFirst(Self.schemePrefix.count)))
    }

    private func replacingScheme(with scheme: String) -> URL? {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: false)
        components?.scheme = scheme
        return components?.url
    }
}
