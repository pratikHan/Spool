import Foundation

/// How much of a video is in the cache.
public enum CacheStatus: Sendable, Equatable {
    case notCached
    /// Some bytes are cached; the fraction of the file, between 0 and 1.
    case partial(Double)
    case complete

    init(cachedBytes: Int, of contentLength: Int) {
        if cachedBytes >= contentLength {
            self = .complete
        } else if cachedBytes == 0 {
            self = .notCached
        } else {
            self = .partial(Double(cachedBytes) / Double(contentLength))
        }
    }
}

/// Errors from Spool's cache management API.
public enum SpoolError: Error, Equatable {
    /// The video isn't completely cached yet.
    case notFullyCached
}

extension Spool {
    /// How much of `url` is cached. Includes bytes still being written by a player.
    public func cacheStatus(for url: URL) async -> CacheStatus {
        await store.status(for: url)
    }

    /// Exempts `url` from eviction, e.g. for "save for offline". Can be called before the video is
    /// cached, and stays in effect if the entry is rebuilt because the file changed on the server.
    public func pin(_ url: URL) async throws {
        try await store.pin(url)
    }

    /// Makes `url` subject to eviction again.
    public func unpin(_ url: URL) async throws {
        try await store.unpin(url)
    }

    /// Whether `url` is pinned.
    public func isPinned(_ url: URL) async -> Bool {
        await store.isPinned(url)
    }

    /// Deletes `url` from the cache and unpins it.
    ///
    /// A player already playing it carries on from the open file; the next asset for `url`
    /// downloads it again.
    public func remove(_ url: URL) async {
        await store.remove(url)
    }

    /// Deletes every cached video and pin.
    public func removeAll() async {
        await store.removeAll()
    }

    /// Copies a fully cached video to a file that plays (or can be shared) without Spool.
    ///
    /// The copy is a clone on APFS, so it's instant and takes no extra space until either file
    /// changes. It's yours to move or delete; eviction never touches it.
    ///
    /// - Parameters:
    ///   - url: The video's original URL.
    ///   - destination: Where to put the copy. When nil, a new file in the temporary directory,
    ///     named after the URL, which the system may delete eventually.
    /// - Throws: `SpoolError.notFullyCached` if any byte is missing.
    @discardableResult
    public func exportCompleteFile(for url: URL, to destination: URL? = nil) async throws -> URL {
        try await store.exportCompleteFile(for: url, to: destination)
    }
}
