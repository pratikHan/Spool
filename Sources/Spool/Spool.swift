import AVFoundation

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

        public init(
            directory: URL = Spool.defaultDirectory,
            sessionConfiguration: URLSessionConfiguration = .default,
            cacheKey: @escaping @Sendable (URL) -> String = { $0.absoluteString }
        ) {
            self.directory = directory
            self.sessionConfiguration = sessionConfiguration
            self.cacheKey = cacheKey
        }
    }

    public static let shared = Spool()

    /// `Library/Caches/Spool`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Spool", isDirectory: true)
    }

    let store: EntryStore

    public init(configuration: Configuration = Configuration()) {
        store = EntryStore(
            directory: configuration.directory,
            session: URLSession(configuration: configuration.sessionConfiguration),
            cacheKey: configuration.cacheKey
        )
    }

    /// An asset that plays `url` through the cache.
    ///
    /// Only `http` and `https` URLs are cached; other URLs (such as local files) get a plain asset.
    /// The returned asset's `url` uses a private scheme (`spool-https://…`), which is how
    /// AVFoundation hands its requests to Spool.
    public func asset(for url: URL) -> AVURLAsset {
        guard let spoolURL = url.spoolURL else { return AVURLAsset(url: url) }
        return SpoolAsset(url: spoolURL, delegate: ResourceLoaderDelegate(url: url, store: store))
    }

    public func playerItem(for url: URL) -> AVPlayerItem {
        AVPlayerItem(asset: asset(for: url))
    }
}

/// Keeps the resource loader delegate alive as long as the asset, since `AVAssetResourceLoader`
/// only holds its delegate weakly.
final class SpoolAsset: AVURLAsset, @unchecked Sendable {
    private let loaderDelegate: ResourceLoaderDelegate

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
