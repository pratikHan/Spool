import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// Owns the cache directory: finds or creates the entry for a URL, shares one `RangeLoader` per
/// entry, and handles eviction, pins, status, removal and export.
///
/// Two rules keep the files consistent:
/// - At most one `CacheEntry` object writes to a directory. A loader whose assets have all gone may
///   still be finishing work; if its video is requested again meanwhile, that loader is reused.
/// - Before a directory is deleted, the entry writing to it is retired (`CacheEntry.retire()`),
///   and a new entry is only created there once that has happened. Otherwise a late index save
///   from the old entry could land in the new one and claim bytes it doesn't have.
actor EntryStore {
    struct Limits: Sendable {
        /// Most cached bytes to keep. Over it, the least recently used entries are evicted.
        var maxDiskSize: Int?
        /// Entries unused for longer than this are evicted.
        var maxAge: TimeInterval?
        /// How long an entry's metadata is trusted before checking it with the server again.
        var revalidationInterval: TimeInterval?
    }

    let directory: URL
    private let session: URLSession
    private let cacheKey: @Sendable (URL) -> String
    private let limits: Limits
    private let now: @Sendable () -> Date
    private let downloadStats: StatsRecorder?
    let log: Log

    /// The loader for a key, shared by the assets using it.
    private struct Slot {
        let id = UUID()
        var creation: Task<RangeLoader, any Error>
        var users: Set<UUID>
        /// Whether `creation` has finished. The slot is only released after that, so a second
        /// creation can't start for the same directory.
        var isReady = false
    }

    private struct WeakLoader {
        weak var loader: RangeLoader?
    }

    private var slots: [String: Slot] = [:]
    /// Every loader still alive, including ones released by their assets but still finishing work.
    private var liveLoaders: [String: WeakLoader] = [:]
    /// Entries being retired before their directory can be reused.
    private var retirements: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    /// Bumped whenever a key's directory is deleted, so a creation that overlapped it can tell.
    private var generations: [String: Int] = [:]
    /// Names of pinned entry directories, loaded on first use.
    private var pinnedNames: Set<String>?
    private var isDirectoryPrepared = false
    private var isEvictionScheduled = false

    init(
        directory: URL,
        session: URLSession,
        cacheKey: @escaping @Sendable (URL) -> String,
        limits: Limits = Limits(),
        downloadStats: StatsRecorder? = nil,
        log: Log = .off,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.directory = directory
        self.session = session
        self.cacheKey = cacheKey
        self.limits = limits
        self.downloadStats = downloadStats
        self.log = log
        self.now = now
    }

    // MARK: - Loaders

    /// The loader for `url`, opening the cache entry or creating it (which needs a network request).
    func loader(for url: URL, user: UUID) async throws -> RangeLoader {
        let key = cacheKey(url)
        if let creation = slots[key]?.creation {
            slots[key]?.users.insert(user)
            return try await creation.value
        }

        // Stored before the first suspension point, so concurrent callers share this creation.
        let slot = Slot(creation: Task { try await makeLoader(for: url, key: key) }, users: [user])
        slots[key] = slot
        do {
            let loader = try await slot.creation.value
            if slots[key]?.id == slot.id {
                slots[key]?.isReady = true
                if slots[key]?.users.isEmpty == true {
                    release(key)
                }
            }
            return loader
        } catch {
            if slots[key]?.id == slot.id {
                slots[key] = nil  // Let the next request retry.
            }
            throw error
        }
    }

    /// Called when an asset goes away. The loader is released once no asset uses it.
    func removeUser(_ user: UUID, for url: URL) {
        let key = cacheKey(url)
        guard slots[key]?.users.remove(user) != nil else { return }
        if slots[key]?.isReady == true, slots[key]?.users.isEmpty == true {
            release(key)
        }
    }

    private func release(_ key: String) {
        slots[key] = nil
        if let loader = liveLoaders[key]?.loader {
            let now = now()
            let log = log
            // Holds the loader, not just the entry, so eviction sees the entry as busy until it's saved.
            Task {
                do {
                    try await loader.entry.markAccessed(now: now)
                } catch {
                    log(.warning, "Couldn't record the access time of \(loader.url.logDescription): \(error)")
                }
            }
        }
        scheduleEviction()
    }

    /// Whether an asset uses `url`'s entry, or its loader is still finishing work.
    func isInUse(_ url: URL) -> Bool {
        let key = cacheKey(url)
        return slots[key] != nil || liveLoaders[key]?.loader != nil
    }

    private func makeLoader(for url: URL, key: String) async throws -> RangeLoader {
        if let loader = liveLoaders[key]?.loader {
            return loader
        }
        await retirements[key]?.task.value
        let generation = generations[key, default: 0]

        try prepareDirectory()
        let entryDirectory = entryDirectory(forKey: key)
        let entry = try await openOrCreateEntry(for: url, at: entryDirectory)
        let loader = await RangeLoader(
            entry: entry,
            url: url,
            session: session,
            downloadStats: downloadStats,
            log: log
        ) { [weak self] loader in
            Task { await self?.invalidate(loader, key: key) }
        }

        guard generations[key, default: 0] == generation else {
            // Removed while it was being created. Whoever is waiting still gets a working loader.
            deleteDirectory(forKey: key, retiring: entry)
            return loader
        }
        liveLoaders[key] = WeakLoader(loader: loader)
        scheduleEviction()
        return loader
    }

    private func openOrCreateEntry(for url: URL, at entryDirectory: URL) async throws -> CacheEntry {
        let existing: CacheEntry
        do {
            existing = try CacheEntry(openingAt: entryDirectory)
        } catch {
            // Missing or corrupt: start over.
            if FileManager.default.fileExists(atPath: entryDirectory.path) {
                log(.warning, "Replacing the unreadable cache entry for \(url.logDescription): \(error)")
                try? FileManager.default.removeItem(at: entryDirectory)
            }
            return try await createEntry(
                for: url,
                at: entryDirectory,
                from: fetchMetadata(for: url, using: session, now: now())
            )
        }

        let metadata = await existing.metadata
        if let interval = limits.revalidationInterval,
            now().timeIntervalSince(metadata.validatedAt ?? .distantPast) >= interval
        {
            // Only a successful answer with a different version replaces the entry. Offline, or if
            // the server fails, the cached copy keeps playing.
            do {
                let probe = try await fetchMetadata(for: url, using: session, now: now())
                if !probe.metadata.isSameVersion(as: metadata) {
                    log(.info, "\(url.logDescription) changed on the server; downloading it again")
                    try? FileManager.default.removeItem(at: entryDirectory)
                    return try await createEntry(for: url, at: entryDirectory, from: probe)
                }
                log(.debug, "Revalidated \(url.logDescription): unchanged")
                try? await existing.markValidated(now: now())
            } catch {
                log(.warning, "Couldn't revalidate \(url.logDescription), playing the cached copy: \(error)")
            }
        }
        try? await existing.markAccessed(now: now())
        let cached = await existing.cachedRanges.count
        log(.debug, "Opened the cache entry for \(url.logDescription): \(cached) of \(metadata.contentLength) bytes")
        return existing
    }

    private func createEntry(for url: URL, at entryDirectory: URL, from probe: Probe) async throws -> CacheEntry {
        let metadata = probe.metadata
        log(.info, "Caching \(url.logDescription): \(metadata.contentLength) bytes, \(metadata.mimeType ?? "no type")")
        let entry = try CacheEntry(creatingAt: entryDirectory, metadata: probe.metadata)
        // Saves a round trip: AVFoundation's first data request is usually for these bytes.
        try await entry.write(probe.firstBytes, at: 0)
        return entry
    }

    /// The server has a new version of the file: drop the entry so the next asset starts afresh.
    /// Assets already using `loader` keep it, and fail on bytes they haven't loaded yet.
    private func invalidate(_ loader: RangeLoader, key: String) {
        guard liveLoaders[key]?.loader === loader else { return }
        log(.info, "\(loader.url.logDescription) changed on the server; dropped its cache entry")
        removeEntry(forKey: key)
    }

    // MARK: - Management

    /// Deletes `url`'s cached bytes and unpins it. A player using it keeps playing from the open
    /// file, and the next asset for `url` starts a fresh entry.
    func remove(_ url: URL) {
        let key = cacheKey(url)
        log(.info, "Removing \(url.logDescription) from the cache")
        removeEntry(forKey: key)
        let name = entryName(forKey: key)
        if loadPins().contains(name) {
            try? savePins(loadPins().subtracting([name]))
        }
    }

    /// Deletes everything in the cache directory, including pins.
    func removeAll() {
        log(.info, "Removing everything from the cache")
        for key in Set(slots.keys).union(liveLoaders.keys) {
            removeEntry(forKey: key)
        }
        // Nothing else on disk is in use.
        let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
        for child in children ?? [] {
            try? FileManager.default.removeItem(at: child)
        }
        pinnedNames = []
    }

    func pin(_ url: URL) throws {
        try savePins(loadPins().union([entryName(forKey: cacheKey(url))]))
    }

    func unpin(_ url: URL) throws {
        try savePins(loadPins().subtracting([entryName(forKey: cacheKey(url))]))
    }

    func isPinned(_ url: URL) -> Bool {
        loadPins().contains(entryName(forKey: cacheKey(url)))
    }

    func status(for url: URL) async -> CacheStatus {
        let key = cacheKey(url)
        if let loader = liveLoaders[key]?.loader {
            return CacheStatus(cachedBytes: await loader.entry.cachedRanges.count, of: loader.metadata.contentLength)
        }
        guard let index = try? CacheEntry.Index(loadingFrom: entryDirectory(forKey: key)) else { return .notCached }
        return CacheStatus(cachedBytes: index.ranges.count, of: index.metadata.contentLength)
    }

    /// Copies `url`'s cached file to `destination`, or to a new temporary file if it's nil.
    /// Throws `SpoolError.notFullyCached` unless every byte is cached.
    func exportCompleteFile(for url: URL, to destination: URL?) async throws -> URL {
        let key = cacheKey(url)
        let entryDirectory: URL
        let metadata: CacheEntryMetadata
        if let entry = liveLoaders[key]?.loader?.entry {
            guard await entry.isComplete else { throw SpoolError.notFullyCached }
            try await entry.flush(now: now())
            entryDirectory = entry.directory
            metadata = await entry.metadata
        } else {
            entryDirectory = self.entryDirectory(forKey: key)
            guard let index = try? CacheEntry.Index(loadingFrom: entryDirectory),
                index.ranges.count == index.metadata.contentLength
            else { throw SpoolError.notFullyCached }
            metadata = index.metadata
        }

        let destination = try destination ?? Self.temporaryExportURL(for: url, mimeType: metadata.mimeType)
        // A clone on APFS: instant, and no extra space until one of the copies changes.
        try FileManager.default.copyItem(at: CacheEntry.dataURL(in: entryDirectory), to: destination)
        return destination
    }

    private static func temporaryExportURL(for url: URL, mimeType: String?) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Spool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = url.deletingPathExtension().lastPathComponent
        let fileExtension = UTType(contentTypeIdentifier(mimeType: mimeType, url: url))?.preferredFilenameExtension
        return folder.appendingPathComponent(name.isEmpty || name == "/" ? "video" : name)
            .appendingPathExtension(fileExtension ?? "mp4")
    }

    // MARK: - Eviction

    /// Deletes expired entries, then least recently used ones until the cache fits `maxDiskSize`.
    ///
    /// Entries in use (or whose loader is still finishing work) and pinned entries are never
    /// evicted, though they count towards the size. Unreadable leftovers are deleted.
    func evict(now: Date) {
        guard limits.maxDiskSize != nil || limits.maxAge != nil else { return }
        guard
            let children = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey]
            )
        else { return }

        liveLoaders = liveLoaders.filter { $0.value.loader != nil }
        let busy = Set(Set(slots.keys).union(liveLoaders.keys).map(entryName(forKey:)))
        let pinned = loadPins()

        var total = 0
        var candidates: [(directory: URL, size: Int, lastAccessedAt: Date)] = []
        for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let name = child.lastPathComponent
            guard let index = try? CacheEntry.Index(loadingFrom: child) else {
                if !busy.contains(name) {
                    try? FileManager.default.removeItem(at: child)
                }
                continue
            }
            let size = index.ranges.count
            total += size
            if !busy.contains(name), !pinned.contains(name) {
                candidates.append((child, size, index.metadata.lastAccessedAt))
            }
        }

        // Oldest first, so expired entries go first and then least recently used ones.
        var evicted = 0
        var evictedBytes = 0
        for candidate in candidates.sorted(by: { $0.lastAccessedAt < $1.lastAccessedAt }) {
            let isExpired = limits.maxAge.map { now.timeIntervalSince(candidate.lastAccessedAt) > $0 } ?? false
            let isOverSize = limits.maxDiskSize.map { total > $0 } ?? false
            guard isExpired || isOverSize else { break }
            try? FileManager.default.removeItem(at: candidate.directory)
            total -= candidate.size
            evicted += 1
            evictedBytes += candidate.size
        }
        if evicted > 0 {
            log(.info, "Evicted \(evicted) cache entries (\(evictedBytes) bytes); \(total) bytes cached")
        }
    }

    /// Runs `evict` soon, in the background. Calls made before it runs share one pass.
    private func scheduleEviction() {
        guard !isEvictionScheduled else { return }
        isEvictionScheduled = true
        Task(priority: .background) {
            isEvictionScheduled = false
            evict(now: now())
        }
    }

    // MARK: - Directories

    /// The directory holding `url`'s entry.
    func entryDirectory(for url: URL) -> URL {
        entryDirectory(forKey: cacheKey(url))
    }

    private func entryDirectory(forKey key: String) -> URL {
        directory.appendingPathComponent(entryName(forKey: key), isDirectory: true)
    }

    /// A SHA-256 of the cache key, so any key is a safe file name.
    private func entryName(forKey key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Forgets `key`'s loader and deletes its entry. Assets already using the loader keep it.
    private func removeEntry(forKey key: String) {
        // A creation in progress notices the generation change and deletes what it made.
        slots[key] = nil
        let entry = liveLoaders.removeValue(forKey: key)?.loader?.entry
        deleteDirectory(forKey: key, retiring: entry)
    }

    /// Deletes `key`'s directory now. `entry`, if any, is retired before a new entry may use it.
    private func deleteDirectory(forKey key: String, retiring entry: CacheEntry?) {
        generations[key, default: 0] += 1
        try? FileManager.default.removeItem(at: entryDirectory(forKey: key))
        guard let entry else { return }

        let previous = retirements[key]?.task
        let id = UUID()
        let task = Task {
            await previous?.value
            await entry.retire()
            if retirements[key]?.id == id {
                retirements[key] = nil
            }
        }
        retirements[key] = (id, task)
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
        // Catches entries that expired while the app wasn't running.
        scheduleEviction()
    }

    // MARK: - Pins

    private var pinsURL: URL { directory.appendingPathComponent("pins.json") }

    private func loadPins() -> Set<String> {
        if let pinnedNames { return pinnedNames }
        let names = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: pinsURL))) ?? []
        pinnedNames = Set(names)
        return Set(names)
    }

    private func savePins(_ names: Set<String>) throws {
        try prepareDirectory()
        try JSONEncoder().encode(names.sorted()).write(to: pinsURL, options: .atomic)
        pinnedNames = names
    }
}
