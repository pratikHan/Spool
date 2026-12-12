import Foundation
import Testing

@testable import Spool

struct CacheManagementTests {
    let server = MockServer()
    let session = URLSession(configuration: MockServer.makeConfiguration())
    let video = makeTestBytes(1000)
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolManagement-\(UUID().uuidString)", isDirectory: true)
    let start = Date(timeIntervalSince1970: 1_000_000)

    init() {
        for name in ["a", "b", "c"] {
            server[path: "/\(name).mp4"] = .init(data: video)
        }
    }

    func url(_ name: String) -> URL { server.url("/\(name).mp4") }

    func makeStore(
        limits: EntryStore.Limits = EntryStore.Limits(),
        now: @escaping @Sendable () -> Date = { .now }
    ) -> EntryStore {
        EntryStore(
            directory: directory,
            session: session,
            cacheKey: { $0.absoluteString },
            limits: limits,
            now: now
        )
    }

    /// Writes an entry straight to disk, as if `cached` bytes had been played at `lastAccessedAt`.
    func makeEntry(_ name: String, in store: EntryStore, cached: Int, lastAccessedAt: Date) async throws {
        let metadata = CacheEntryMetadata(
            contentLength: video.count,
            mimeType: "video/mp4",
            eTag: "\"1\"",
            lastModified: "Wed, 09 Dec 2026 10:00:00 GMT",
            lastAccessedAt: lastAccessedAt
        )
        let entry = try CacheEntry(creatingAt: await store.entryDirectory(for: url(name)), metadata: metadata)
        try await entry.write(video.prefix(cached), at: 0)
        try await entry.flush()
    }

    func exists(_ name: String, in store: EntryStore) async -> Bool {
        FileManager.default.fileExists(atPath: await store.entryDirectory(for: url(name)).path)
    }

    /// Reads `range` of `name` through `store`, as a player would, and waits until it's saved.
    func play(_ name: String, _ range: Range<Int>? = nil, in store: EntryStore, release: Bool = true) async throws {
        let user = UUID()
        let loader = try await store.loader(for: url(name), user: user)
        _ = try await readAll(loader.reader(for: range ?? 0..<video.count))
        try await loader.entry.flush()
        if release {
            await store.removeUser(user, for: url(name))
        }
    }

    // MARK: Eviction

    @Test func evictsLeastRecentlyUsedUntilUnderTheSizeLimit() async throws {
        let store = makeStore(limits: .init(maxDiskSize: 700))
        try await makeEntry("a", in: store, cached: 300, lastAccessedAt: start)
        try await makeEntry("b", in: store, cached: 300, lastAccessedAt: start + 2)
        try await makeEntry("c", in: store, cached: 300, lastAccessedAt: start + 1)

        await store.evict(now: start + 10)

        #expect(await !exists("a", in: store))
        #expect(await exists("b", in: store))
        #expect(await exists("c", in: store))
    }

    @Test func evictsEntriesUnusedForLongerThanMaxAge() async throws {
        let store = makeStore(limits: .init(maxAge: 100))
        try await makeEntry("a", in: store, cached: 10, lastAccessedAt: start)
        try await makeEntry("b", in: store, cached: 10, lastAccessedAt: start + 150)

        await store.evict(now: start + 200)

        #expect(await !exists("a", in: store))
        #expect(await exists("b", in: store))
    }

    @Test func neverEvictsPinnedOrInUseEntries() async throws {
        let store = makeStore(limits: .init(maxDiskSize: 0, maxAge: 1))
        try await makeEntry("a", in: store, cached: 500, lastAccessedAt: start)
        try await makeEntry("b", in: store, cached: 500, lastAccessedAt: start)
        try await makeEntry("c", in: store, cached: 500, lastAccessedAt: start)
        try await store.pin(url("a"))
        _ = try await store.loader(for: url("b"), user: UUID())

        await store.evict(now: start + 1000)

        #expect(await exists("a", in: store))
        #expect(await exists("b", in: store))
        #expect(await !exists("c", in: store))
    }

    @Test func deletesUnreadableLeftovers() async throws {
        let store = makeStore(limits: .init(maxAge: 100))
        try await store.pin(url("a"))  // Creates the directory and pins.json.
        let leftover = directory.appendingPathComponent("leftover", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)

        await store.evict(now: start)

        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(await store.isPinned(url("a")))
    }

    @Test func evictsInTheBackgroundOnceAPlayerIsDone() async throws {
        try await withTimeout { () async throws in
            let store = makeStore(limits: .init(maxDiskSize: 1500))
            try await play("a", in: store)
            #expect(await eventually { await !store.isInUse(url("a")) })
            try await play("b", in: store)

            #expect(await eventually { await !exists("a", in: store) })
            #expect(await exists("b", in: store))
        }
    }

    // MARK: Status

    @Test func reportsHowMuchIsCached() async throws {
        let store = makeStore()
        #expect(await store.status(for: url("a")) == .notCached)

        try await play("a", 0..<500, in: store, release: false)
        #expect(await store.status(for: url("a")) == .partial(0.5))

        try await play("a", 500..<1000, in: store)
        #expect(await store.status(for: url("a")) == .complete)
        // Also once nothing holds the entry open, from the index on disk.
        #expect(await makeStore().status(for: url("a")) == .complete)
    }

    @Test func statusCounting() {
        #expect(CacheStatus(cachedBytes: 0, of: 10) == .notCached)
        #expect(CacheStatus(cachedBytes: 4, of: 10) == .partial(0.4))
        #expect(CacheStatus(cachedBytes: 10, of: 10) == .complete)
        #expect(CacheStatus(cachedBytes: 0, of: 0) == .complete)
    }

    // MARK: Removal

    @Test func removeDeletesTheEntryAndItsPin() async throws {
        let store = makeStore()
        try await play("a", in: store)
        try await store.pin(url("a"))

        await store.remove(url("a"))

        #expect(await store.status(for: url("a")) == .notCached)
        #expect(await !store.isPinned(url("a")))
        #expect(await !exists("a", in: store))

        server.clearRequests()
        try await play("a", in: store)
        #expect(server.requests.first?.header("Range") == "bytes=0-1", "downloads it again from scratch")
    }

    /// A player using a removed entry carries on from the open file, and nothing it writes later
    /// leaks into the fresh entry that replaces it.
    @Test func removingAnEntryInUseKeepsItsReaderWorking() async throws {
        try await withTimeout { () async throws in
            server[path: "/a.mp4"]?.chunkSize = 100
            server[path: "/a.mp4"]?.chunkDelay = 0.02
            let store = makeStore()
            let old = try await store.loader(for: url("a"), user: UUID())
            let reader = try await old.reader(for: 0..<1000)
            var data = try #require(try await reader.next())

            await store.remove(url("a"))
            let new = try await store.loader(for: url("a"), user: UUID())
            #expect(new !== old)

            while let chunk = try await reader.next() {
                data.append(chunk)
            }
            #expect(data == video)
            // A late save from the old entry (e.g. its access time, when released) would overwrite the
            // new index with ranges the new data file doesn't have, if it still could.
            try await new.entry.flush()
            try await old.entry.markAccessed()

            // The new entry's index only has what the new loader fetched: the probe's two bytes.
            let index = try CacheEntry.Index(loadingFrom: await store.entryDirectory(for: url("a")))
            #expect(index.ranges == [0..<2])
        }
    }

    @Test func removeAllDeletesEverything() async throws {
        let store = makeStore()
        try await play("a", in: store)
        try await play("b", 0..<100, in: store, release: false)
        try await store.pin(url("a"))

        await store.removeAll()

        #expect(await store.status(for: url("a")) == .notCached)
        #expect(await store.status(for: url("b")) == .notCached)
        #expect(await !store.isPinned(url("a")))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    // MARK: Pins

    @Test func pinsArePersisted() async throws {
        try await makeStore().pin(url("a"))
        try await makeStore().pin(url("b"))
        try await makeStore().unpin(url("b"))

        let store = makeStore()
        #expect(await store.isPinned(url("a")))
        #expect(await !store.isPinned(url("b")))
    }

    // MARK: Export

    @Test func exportsOnlyCompleteFiles() async throws {
        let store = makeStore()
        try await play("a", 0..<999, in: store, release: false)
        await #expect(throws: SpoolError.notFullyCached) {
            try await store.exportCompleteFile(for: url("a"), to: nil)
        }

        try await play("a", 999..<1000, in: store, release: false)
        let exported = try await store.exportCompleteFile(for: url("a"), to: nil)
        #expect(exported.lastPathComponent == "a.mp4")
        #expect(try Data(contentsOf: exported) == video)

        // From a store with nothing open, using the index on disk.
        let destination = directory.deletingLastPathComponent()
            .appendingPathComponent("export-\(UUID().uuidString).mp4")
        #expect(try await makeStore().exportCompleteFile(for: url("a"), to: destination) == destination)
        #expect(try Data(contentsOf: destination) == video)
        await #expect(throws: SpoolError.notFullyCached) {
            try await makeStore().exportCompleteFile(for: url("b"), to: nil)
        }
    }

    // MARK: Validation

    /// FR-23: a range response for a different version of the file fails the reader waiting on it,
    /// and the entry is rebuilt for whoever asks next.
    @Test func changedFileInvalidatesTheEntry() async throws {
        try await withTimeout { () async throws in
            let store = makeStore()
            try await play("a", 0..<500, in: store, release: false)
            let old = try await store.loader(for: url("a"), user: UUID())

            let changed = Data(video.reversed())
            server[path: "/a.mp4"]?.data = changed
            server[path: "/a.mp4"]?.eTag = "\"2\""
            await #expect(throws: DownloadError.resourceChanged) {
                try await readAll(old.reader(for: 500..<1000))
            }

            #expect(await eventually { (try? await store.loader(for: url("a"), user: UUID())) !== old })
            let new = try await store.loader(for: url("a"), user: UUID())
            #expect(try await readAll(new.reader(for: 0..<1000)) == changed)
        }
    }

    /// FR-24: past the revalidation interval, opening an entry checks the server first.
    @Test func revalidatesOldEntriesWithTheServer() async throws {
        let clock = LockedValue(start)
        let limits = EntryStore.Limits(revalidationInterval: 60)
        try await play("a", in: makeStore(limits: limits, now: { clock.withLock { $0 } }), release: false)

        // Within the interval: no request.
        clock.withLock { $0 = start + 30 }
        server.clearRequests()
        _ = try await makeStore(limits: limits, now: { clock.withLock { $0 } }).loader(for: url("a"), user: UUID())
        #expect(server.requests.isEmpty)

        // Past it, unchanged: one probe, and the cached bytes are kept.
        clock.withLock { $0 = start + 120 }
        let store = makeStore(limits: limits, now: { clock.withLock { $0 } })
        let loader = try await store.loader(for: url("a"), user: UUID())
        #expect(server.requests.map { $0.header("Range") } == ["bytes=0-1"])
        #expect(await loader.entry.isComplete)
        #expect(await loader.entry.metadata.validatedAt == start + 120)

        // Past it again, changed: a fresh entry with the new bytes.
        let changed = Data(video.reversed())
        server[path: "/a.mp4"]?.data = changed
        server[path: "/a.mp4"]?.eTag = "\"2\""
        clock.withLock { $0 = start + 300 }
        let newLoader = try await makeStore(limits: limits, now: { clock.withLock { $0 } })
            .loader(for: url("a"), user: UUID())
        #expect(try await readAll(newLoader.reader(for: 0..<1000)) == changed)
    }

    @Test func failedRevalidationKeepsPlayingTheCachedCopy() async throws {
        let clock = LockedValue(start)
        let limits = EntryStore.Limits(revalidationInterval: 60)
        try await play("a", in: makeStore(limits: limits, now: { clock.withLock { $0 } }), release: false)

        clock.withLock { $0 = start + 120 }
        server[path: "/a.mp4"]?.forcedStatusCode = 503
        let loader = try await makeStore(limits: limits, now: { clock.withLock { $0 } })
            .loader(for: url("a"), user: UUID())
        #expect(try await readAll(loader.reader(for: 0..<1000)) == video)
        #expect(await loader.entry.metadata.validatedAt == start)
    }

    // MARK: Public API

    @Test func managesTheCacheThroughSpool() async throws {
        try await withTimeout { () async throws in
            let spool = Spool(
                configuration: .init(directory: directory, sessionConfiguration: MockServer.makeConfiguration()),
                networkConditions: { NetworkConditions(isExpensive: false, isConstrained: false) }
            )
            #expect(await spool.cacheStatus(for: url("a")) == .notCached)

            spool.prefetch(url("a"), bytes: 1000)
            #expect(await eventually { await spool.cacheStatus(for: url("a")) == .complete })
            let exported = try await spool.exportCompleteFile(for: url("a"))
            #expect(try Data(contentsOf: exported) == video)

            try await spool.pin(url("a"))
            #expect(await spool.isPinned(url("a")))
            await spool.remove(url("a"))
            #expect(await spool.cacheStatus(for: url("a")) == .notCached)
            #expect(await !spool.isPinned(url("a")))
        }
    }
}
