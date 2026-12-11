import CryptoKit
import Foundation

/// Finds or creates the cache entry for a URL and shares one `RangeLoader` per entry,
/// so two players on the same video use the same downloads and the same file.
///
/// Loaders are kept while at least one asset uses them, then released so their files close.
actor EntryStore {
    let directory: URL
    private let session: URLSession
    private let cacheKey: @Sendable (URL) -> String

    private var loaders: [String: Task<RangeLoader, any Error>] = [:]
    /// The assets (by delegate ID) using each key's loader.
    private var users: [String: Set<UUID>] = [:]
    private var isDirectoryPrepared = false

    init(directory: URL, session: URLSession, cacheKey: @escaping @Sendable (URL) -> String) {
        self.directory = directory
        self.session = session
        self.cacheKey = cacheKey
    }

    /// The loader for `url`, opening the cache entry or creating it (which needs a network request).
    func loader(for url: URL, user: UUID) async throws -> RangeLoader {
        let key = cacheKey(url)
        users[key, default: []].insert(user)

        if let existing = loaders[key] {
            return try await existing.value
        }
        // Stored before the first suspension point, so concurrent callers share this task.
        let task = Task { try await makeLoader(for: url, key: key) }
        loaders[key] = task
        do {
            return try await task.value
        } catch {
            loaders[key] = nil  // Let the next request retry.
            throw error
        }
    }

    /// Called when an asset goes away. The loader is released once no asset uses it.
    func removeUser(_ user: UUID, for url: URL) {
        let key = cacheKey(url)
        users[key]?.remove(user)
        if users[key]?.isEmpty == true {
            users[key] = nil
            loaders[key] = nil
        }
    }

    /// The directory holding `url`'s entry: a SHA-256 of its cache key, so any key is a safe file name.
    func entryDirectory(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(cacheKey(url).utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name, isDirectory: true)
    }

    private func makeLoader(for url: URL, key: String) async throws -> RangeLoader {
        try prepareDirectory()
        let entryDirectory = entryDirectory(for: url)

        let entry: CacheEntry
        if let existing = try? CacheEntry(openingAt: entryDirectory) {
            entry = existing
        } else {
            // Missing or corrupt: start over.
            try? FileManager.default.removeItem(at: entryDirectory)
            let probe = try await fetchMetadata(for: url, using: session)
            entry = try CacheEntry(creatingAt: entryDirectory, metadata: probe.metadata)
            // Saves a round trip: AVFoundation's first data request is usually for these bytes.
            try await entry.write(probe.firstBytes, at: 0)
        }
        return await RangeLoader(entry: entry, url: url, session: session)
    }

    private func prepareDirectory() throws {
        guard !isDirectoryPrepared else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Caches aren't backed up by default on iOS, but the directory is configurable.
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        isDirectoryPrepared = true
    }
}
