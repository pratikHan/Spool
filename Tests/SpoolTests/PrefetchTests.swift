import AVFoundation
import Foundation
import Testing

@testable import Spool

struct PrefetchTests {
    let server = MockServer()
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolPrefetch-\(UUID().uuidString)", isDirectory: true)
    let faststart: Data
    let moovAtEnd: Data

    init() throws {
        faststart = try Data(contentsOf: fixtureURL("faststart"))
        moovAtEnd = try Data(contentsOf: fixtureURL("moov-at-end"))
        server[path: "/faststart.mp4"] = .init(data: faststart)
        server[path: "/moov-at-end.mp4"] = .init(data: moovAtEnd)
    }

    func makeSpool(
        maxConcurrent: Int = 2,
        allowsExpensive: Bool = true,
        conditions: NetworkConditions = NetworkConditions(isExpensive: false, isConstrained: false)
    ) -> Spool {
        Spool(
            configuration: .init(
                directory: directory,
                sessionConfiguration: MockServer.makeConfiguration(),
                prefetch: .init(maxConcurrentPrefetches: maxConcurrent, allowsExpensiveNetwork: allowsExpensive)
            ),
            networkConditions: { conditions }
        )
    }

    func outcome(of url: URL, in spool: Spool) async -> Prefetcher.Outcome? {
        await spool.prefetcher.outcomes[url]
    }

    func cachedRanges(of url: URL, in spool: Spool) async -> ByteRangeSet? {
        try? await CacheEntry(openingAt: spool.store.entryDirectory(for: url)).cachedRanges
    }

    /// Range requests other than the metadata probe.
    var downloads: [MockServer.RecordedRequest] {
        server.requests.filter { $0.header("Range") != "bytes=0-1" }
    }

    // MARK: Prefetching

    @Test func prefetchesTheStartAtLowPriorityAndPlaybackReusesIt() async throws {
        try await withTimeout { () async throws in
            let url = server.url("/faststart.mp4")
            let spool = makeSpool()
            spool.prefetch(url, bytes: 64 * 1024)

            #expect(await eventually { await outcome(of: url, in: spool) == .completed })
            #expect(await eventually { await cachedRanges(of: url, in: spool)?.contains(0..<65536) == true })
            #expect(!downloads.isEmpty)
            #expect(downloads.allSatisfy { $0.priority == URLSessionTask.lowPriority })

            // Starting playback needs nothing from the prefetched part.
            server.clearRequests()
            _ = try await spool.asset(for: url).load(.duration)
            let starts = server.requests.compactMap { $0.header("Range") }.compactMap(rangeStart)
            #expect(starts.allSatisfy { $0 >= 65536 }, "\(starts)")
        }
    }

    /// For a file whose index is at the end, AVFoundation reads from the start *and* asks for the
    /// tail. After a prefetch, the tail must come from the cache instead of the network.
    ///
    /// (It can't make such a file start fully offline: AVFoundation's read from the start fails at
    /// the first uncached byte, and it gives up before asking for the tail.)
    @Test func moovAtEndPrefetchServesTheIndexFromTheCache() async throws {
        try await withTimeout { () async throws in
            let url = server.url("/moov-at-end.mp4")
            let spool = makeSpool()
            spool.prefetch(url, bytes: 64 * 1024)
            #expect(await eventually { await outcome(of: url, in: spool) == .completed })

            // The start and the index at the end are both cached.
            let tailStart = try #require(MP4.trailingBoxesOffset(head: moovAtEnd, contentLength: moovAtEnd.count))
            #expect(
                await eventually {
                    await cachedRanges(of: url, in: spool)?.contains(tailStart..<moovAtEnd.count) == true
                }
            )
            #expect(await cachedRanges(of: url, in: spool)?.contains(0..<65536) == true)

            // Slow enough that reading from the start can't reach the tail on its own.
            server[path: "/moov-at-end.mp4"]?.chunkSize = 4096
            server[path: "/moov-at-end.mp4"]?.chunkDelay = 0.02
            server.clearRequests()
            let duration = try await makeSpool().asset(for: url).load(.duration)
            #expect(abs(duration.seconds - 10) < 0.1)

            let ranges = server.requests.compactMap { $0.header("Range") }
            #expect(ranges.allSatisfy { (rangeEnd($0) ?? .max) < tailStart }, "\(ranges), tail at \(tailStart)")
        }
    }

    @Test func alreadyCachedVideoNeedsNoDownload() async throws {
        let url = server.url("/faststart.mp4")
        let spool = makeSpool()
        spool.prefetch(url, bytes: 32 * 1024)
        #expect(await eventually { await outcome(of: url, in: spool) == .completed })

        server.clearRequests()
        spool.prefetch(url, bytes: 32 * 1024)
        #expect(await eventually { await outcome(of: url, in: spool) == .completed })
        #expect(server.requests.isEmpty)
    }

    @Test func repeatedPrefetchWhileRunningStartsOnlyOne() async throws {
        server[path: "/faststart.mp4"]?.chunkSize = 4096
        server[path: "/faststart.mp4"]?.chunkDelay = 0.01
        let url = server.url("/faststart.mp4")
        let spool = makeSpool()
        spool.prefetch(url, bytes: 64 * 1024)
        spool.prefetch(url, bytes: 64 * 1024)
        spool.prefetch(url, bytes: 64 * 1024)

        #expect(await eventually(timeout: 10) { await outcome(of: url, in: spool) == .completed })
        #expect(server.requests.filter { $0.header("Range") == "bytes=0-1" }.count == 1)
        #expect(downloads.count == 1)
    }

    // MARK: Cancellation

    @Test func cancellingARunningPrefetchStopsItsDownload() async throws {
        // About 30 s for the whole file, so the cancel always lands first, even on a starved CI machine.
        server[path: "/faststart.mp4"]?.chunkSize = 1024
        server[path: "/faststart.mp4"]?.chunkDelay = 0.1
        let url = server.url("/faststart.mp4")
        let spool = makeSpool()
        spool.prefetch(url, bytes: faststart.count)
        #expect(await eventually { !downloads.isEmpty })

        spool.cancelPrefetch(url)
        #expect(await eventually { await outcome(of: url, in: spool) == .cancelled })
        #expect(await eventually { server.openConnections == 0 })
        let cached = await cachedRanges(of: url, in: spool)
        #expect((cached?.count ?? 0) < faststart.count)
    }

    @Test func cancellingAQueuedPrefetchMeansItNeverStarts() async throws {
        server[path: "/faststart.mp4"]?.chunkSize = 1024
        server[path: "/faststart.mp4"]?.chunkDelay = 0.01
        let first = server.url("/faststart.mp4")
        let second = server.url("/moov-at-end.mp4")
        let spool = makeSpool(maxConcurrent: 1)

        spool.prefetch(first, bytes: 64 * 1024)
        spool.prefetch(second, bytes: 64 * 1024)
        spool.cancelPrefetch(second)

        #expect(await eventually(timeout: 10) { await outcome(of: first, in: spool) == .completed })
        #expect(await outcome(of: second, in: spool) == .cancelled)
        #expect(!server.requests.contains { $0.url == second })
    }

    /// `prefetch` and `cancelPrefetch` are synchronous; the cancel must still apply to the prefetch
    /// issued just before it.
    @Test func cancelRightAfterPrefetchWins() async throws {
        server[path: "/faststart.mp4"]?.responseDelay = 0.05
        let url = server.url("/faststart.mp4")
        let spool = makeSpool()
        spool.prefetch(url, bytes: faststart.count)
        spool.cancelPrefetch(url)

        #expect(await eventually { await outcome(of: url, in: spool) == .cancelled })
        #expect(await eventually { server.openConnections == 0 })
        #expect(downloads.isEmpty)
    }

    // MARK: Limits and policy

    @Test func respectsTheConcurrencyLimit() async throws {
        let urls = (0..<5).map { server.url("/video\($0).mp4") }
        for url in urls {
            server[path: url.path] = .init(data: makeTestBytes(40_000), chunkSize: 2048, chunkDelay: 0.005)
        }
        let spool = makeSpool(maxConcurrent: 2)
        urls.forEach { spool.prefetch($0, bytes: 40_000) }

        var maxOpen = 0
        let finished = await eventually(timeout: 20) {
            maxOpen = max(maxOpen, server.openConnections)
            for url in urls where await outcome(of: url, in: spool) != .completed {
                return false
            }
            return true
        }
        #expect(finished)
        #expect(maxOpen <= 2, "\(maxOpen) connections at once")
        #expect(maxOpen > 0)
    }

    @Test(arguments: [
        // (expensive network, constrained network, allows expensive, expected)
        (false, false, true, Prefetcher.Outcome.completed),
        (true, false, true, .completed),
        (true, false, false, .skipped),
        (false, true, true, .skipped),  // Low Data Mode: not allowed by default
    ])
    func followsTheNetworkPolicy(
        expensive: Bool,
        constrained: Bool,
        allowsExpensive: Bool,
        expected: Prefetcher.Outcome
    )
        async throws
    {
        let url = server.url("/faststart.mp4")
        let spool = makeSpool(
            allowsExpensive: allowsExpensive,
            conditions: NetworkConditions(isExpensive: expensive, isConstrained: constrained)
        )
        spool.prefetch(url, bytes: 16 * 1024)

        #expect(await eventually { await outcome(of: url, in: spool) == expected })
        #expect(server.requests.isEmpty == (expected == .skipped))
    }

    @Test func nonHTTPURLsAreIgnored() async throws {
        let url = try fixtureURL("faststart")
        let spool = makeSpool()
        spool.prefetch(url)

        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await outcome(of: url, in: spool) == nil)
    }
}

struct MP4Tests {
    @Test func fastStartFileNeedsNoTail() throws {
        let file = try Data(contentsOf: fixtureURL("faststart"))
        #expect(MP4.trailingBoxesOffset(head: file.prefix(64 * 1024), contentLength: file.count) == nil)
    }

    @Test func moovAtEndFilePointsAtTheIndex() throws {
        let file = try Data(contentsOf: fixtureURL("moov-at-end"))
        let offset = try #require(MP4.trailingBoxesOffset(head: file.prefix(64 * 1024), contentLength: file.count))
        #expect(String(decoding: file[(offset + 4)..<(offset + 8)], as: UTF8.self) == "moov")
    }

    @Test func headOnlyNeedsToReachTheMediaHeader() throws {
        // ftyp (16 bytes) + the 8-byte header of a 1000-byte mdat: enough to know where it ends.
        let head = box("ftyp", payload: 8) + boxHeader(size: 1000, type: "mdat")
        #expect(MP4.trailingBoxesOffset(head: head, contentLength: 2000) == 1016)
    }

    @Test func understandsLargeSizes() throws {
        // size == 1 means a 64-bit size follows the type.
        var head = box("ftyp", payload: 8) + boxHeader(size: 1, type: "mdat")
        head.append(contentsOf: withUnsafeBytes(of: UInt64(5_000_000_000).bigEndian, Array.init))
        #expect(MP4.trailingBoxesOffset(head: head, contentLength: 6_000_000_000) == 5_000_000_016)
    }

    /// Heads of 1000-byte files where nothing should be fetched from the end.
    ///
    /// Built with `concat` and an explicit type: an array literal of `+` chains in `@Test(arguments:)`
    /// took Swift 6.3's type checker too long ("unable to type-check this expression in reasonable time").
    static let headsWithNoTail: [Data] = [
        // mdat runs to the end of the file (size 0): nothing follows it
        concat(box("ftyp", payload: 8), boxHeader(size: 0, type: "mdat")),
        // mdat is the last box
        concat(box("ftyp", payload: 8), boxHeader(size: 984, type: "mdat")),
        // moov comes first
        concat(box("ftyp", payload: 8), box("moov", payload: 8), boxHeader(size: 100, type: "mdat")),
        // invalid size
        boxHeader(size: 4, type: "ftyp"),
        // head ends before reaching mdat
        concat(box("ftyp", payload: 8), Data(repeating: 0, count: 4)),
        // 64-bit size, but the head is cut off before it
        concat(box("ftyp", payload: 8), boxHeader(size: 1, type: "mdat")),
    ]

    @Test(arguments: headsWithNoTail)
    func noTailWhenThereIsNothingToFetch(head: Data) {
        #expect(MP4.trailingBoxesOffset(head: head, contentLength: 1000) == nil)
    }
}

private func concat(_ parts: Data...) -> Data {
    parts.reduce(into: Data()) { $0.append($1) }
}

private func boxHeader(size: UInt32, type: String) -> Data {
    Data(withUnsafeBytes(of: size.bigEndian, Array.init)) + Data(type.utf8)
}

private func box(_ type: String, payload: Int) -> Data {
    boxHeader(size: UInt32(8 + payload), type: type) + Data(repeating: 0, count: payload)
}
