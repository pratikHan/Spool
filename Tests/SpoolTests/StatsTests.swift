import AVFoundation
import Foundation
import Testing

@testable import Spool

struct StatsTests {
    let server = MockServer()
    let session = URLSession(configuration: MockServer.makeConfiguration())
    let video = makeTestBytes(1000)
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolStats-\(UUID().uuidString)", isDirectory: true)
    let start = Date(timeIntervalSince1970: 1_000_000)

    init() {
        server[path: "/video.mp4"] = .init(data: video)
    }

    var videoURL: URL { server.url("/video.mp4") }

    func makeLoader(cached: [Range<Int>] = [], downloadStats: StatsRecorder? = nil) async throws -> RangeLoader {
        let metadata = try await fetchMetadata(for: videoURL, using: session).metadata
        let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
        for range in cached {
            try await entry.write(video[range], at: range.lowerBound)
        }
        return await RangeLoader(entry: entry, url: videoURL, session: session, downloadStats: downloadStats)
    }

    // MARK: Counting

    @Test func hitRatio() {
        #expect(CacheStats().hitRatio == nil)
        #expect(CacheStats(bytesFromCache: 300, bytesFromNetwork: 100).hitRatio == 0.75)
        #expect(CacheStats(bytesFromCache: 300, bytesFromNetwork: 100).bytesServed == 400)
    }

    @Test func splitsServedBytesBetweenCacheAndNetwork() async throws {
        let loader = try await makeLoader(cached: [0..<400])
        let stats = StatsRecorder(speedSource: .served)

        #expect(try await readAll(loader.reader(for: 0..<1000, stats: stats)) == video)
        #expect(stats.snapshot.bytesFromCache == 400)
        #expect(stats.snapshot.bytesFromNetwork == 600)

        // Read again: all of it is cached now.
        let again = StatsRecorder(speedSource: .served)
        _ = try await readAll(loader.reader(for: 0..<1000, stats: again))
        #expect(again.snapshot.bytesFromCache == 1000)
        #expect(again.snapshot.bytesFromNetwork == 0)
    }

    /// A download usually runs ahead of the player, so bytes are often on disk by the time they're
    /// read. They still came from the network for this reader, and must count that way.
    @Test func bytesDownloadedWhileReadingCountAsNetwork() async throws {
        server[path: "/video.mp4"]?.chunkSize = 100
        let loader = try await makeLoader()
        let stats = StatsRecorder(speedSource: .served)
        let reader = try await loader.reader(for: 0..<1000, stats: stats)

        // Let the download finish before reading anything.
        let other = try await loader.reader(for: 0..<1000)
        _ = try await readAll(other)
        _ = try await readAll(reader)

        #expect(stats.snapshot.bytesFromNetwork == 1000)
        #expect(stats.snapshot.bytesFromCache == 0)
    }

    @Test func itemCountsAddUpInTheParent() {
        let overall = StatsRecorder(speedSource: .downloads)
        let first = StatsRecorder(parent: overall, speedSource: .served)
        let second = StatsRecorder(parent: overall, speedSource: .served)

        first.recordServed(fromCache: 100, fromNetwork: 50)
        second.recordServed(fromCache: 0, fromNetwork: 25)

        #expect(overall.snapshot.bytesFromCache == 100)
        #expect(overall.snapshot.bytesFromNetwork == 75)
        // The overall speed measures downloads, not what items were served.
        #expect(overall.snapshot.downloadSpeed == 0)
    }

    // MARK: Speed

    @Test func speedCoversTheLastFewSeconds() {
        let clock = LockedValue(start)
        let stats = StatsRecorder(speedSource: .downloads) { clock.withLock { $0 } }

        stats.recordDownloaded(3000)
        #expect(stats.snapshot.downloadSpeed == 1000)

        clock.withLock { $0 = start + 2 }
        stats.recordDownloaded(6000)
        #expect(stats.snapshot.downloadSpeed == 3000)

        clock.withLock { $0 = start + 4 }
        #expect(stats.snapshot.downloadSpeed == 2000, "the first sample left the window")

        clock.withLock { $0 = start + 10 }
        #expect(stats.snapshot.downloadSpeed == 0)
    }

    @Test func itemSpeedCountsOnlyNetworkBytes() {
        let clock = LockedValue(start)
        let stats = StatsRecorder(speedSource: .served) { clock.withLock { $0 } }
        stats.recordServed(fromCache: 9000, fromNetwork: 300)
        stats.recordDownloaded(5000)  // Ignored: an item measures what it was served.
        #expect(stats.snapshot.downloadSpeed == 100)
    }

    @Test func loaderReportsDownloadedBytes() async throws {
        let clock = LockedValue(start)
        let downloads = StatsRecorder(speedSource: .downloads) { clock.withLock { $0 } }
        let loader = try await makeLoader(cached: [0..<400], downloadStats: downloads)

        _ = try await readAll(loader.reader(for: 0..<1000))
        #expect(downloads.snapshot.downloadSpeed == 600 / StatsRecorder.speedWindow)
    }

    // MARK: Through Spool

    @Test func spoolReportsPerItemAndOverallStats() async throws {
        try await withTimeout { () async throws in
            let spool = Spool(
                configuration: .init(directory: directory, sessionConfiguration: MockServer.makeConfiguration()),
                networkConditions: { NetworkConditions(isExpensive: false, isConstrained: false) }
            )
            let fixture = try Data(contentsOf: fixtureURL("faststart"))
            server[path: "/clip.mp4"] = .init(data: fixture)
            let url = server.url("/clip.mp4")

            let first = spool.asset(for: url)
            _ = try await first.load(.duration)
            let firstStats = try #require(spool.stats(for: first))
            #expect(firstStats.bytesFromNetwork > 0)

            let second = spool.asset(for: url)
            _ = try await second.load(.duration)
            let secondStats = try #require(spool.stats(for: second))
            #expect(secondStats.bytesFromCache > 0, "the second asset reads what the first cached")

            let overall = spool.stats
            #expect(overall.bytesFromCache >= firstStats.bytesFromCache + secondStats.bytesFromCache)
            #expect(overall.bytesFromNetwork >= firstStats.bytesFromNetwork + secondStats.bytesFromNetwork)
            #expect(spool.stats(for: AVURLAsset(url: try fixtureURL("faststart"))) == nil)
        }
    }
}

struct LoggingTests {
    let server = MockServer()
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolLogging-\(UUID().uuidString)", isDirectory: true)

    init() {
        server[path: "/video.mp4"] = .init(data: makeTestBytes(1000))
    }

    func makeSpool(level: LogLevel?, messages: LockedValue<[(LogLevel, String)]>) -> Spool {
        Spool(
            configuration: .init(
                directory: directory,
                sessionConfiguration: MockServer.makeConfiguration(),
                logLevel: level,
                logHandler: { level, message in messages.withLock { $0.append((level, message)) } }
            ),
            networkConditions: { NetworkConditions(isExpensive: false, isConstrained: false) }
        )
    }

    /// Prefetches the whole video, so it's created, downloaded and logged.
    func prefetch(with spool: Spool, query: String = "") async throws -> URL {
        let url = try #require(URL(string: server.url("/video.mp4").absoluteString + query))
        spool.prefetch(url, bytes: 1000)
        #expect(await eventually { await spool.prefetcher.outcomes[url] == .completed })
        return url
    }

    @Test func isOffByDefault() async throws {
        let messages = LockedValue<[(LogLevel, String)]>([])
        _ = try await prefetch(with: makeSpool(level: nil, messages: messages))
        #expect(messages.withLock { $0.isEmpty })
    }

    @Test func logsAtAndAboveTheChosenLevel() async throws {
        let messages = LockedValue<[(LogLevel, String)]>([])
        _ = try await prefetch(with: makeSpool(level: .info, messages: messages))

        let logged = messages.withLock { $0 }
        #expect(logged.contains { $0.0 == .info && $0.1.hasPrefix("Caching https://") })
        #expect(logged.allSatisfy { $0.0 >= .info })
    }

    @Test func debugIncludesDownloads() async throws {
        let messages = LockedValue<[(LogLevel, String)]>([])
        _ = try await prefetch(with: makeSpool(level: .debug, messages: messages))
        #expect(
            await eventually {
                messages.withLock { $0.contains { $0.0 == .debug && $0.1.hasPrefix("Downloaded bytes 2-999 of") } }
            }
        )
    }

    /// Signed URLs carry tokens in the query, which mustn't end up in logs.
    @Test func neverLogsQueryStrings() async throws {
        let messages = LockedValue<[(LogLevel, String)]>([])
        let spool = makeSpool(level: .debug, messages: messages)
        let url = try await prefetch(with: spool, query: "?token=secret")
        await spool.remove(url)

        let logged = messages.withLock { $0 }
        #expect(!logged.isEmpty)
        #expect(logged.allSatisfy { !$0.1.contains("secret") })
    }

    @Test func messagesAreOnlyBuiltWhenLogged() {
        let built = LockedValue(0)
        func message() -> String {
            built.withLock { $0 += 1 }
            return "message"
        }
        let log = Log(level: .warning, handler: { _, _ in })

        log(.debug, message())
        Log.off(.error, message())
        #expect(built.withLock { $0 } == 0)
        log(.error, message())
        #expect(built.withLock { $0 } == 1)
    }

    @Test(arguments: [
        ("https://cdn.test/a/video.mp4?token=abc&expires=1#t=10", "https://cdn.test/a/video.mp4"),
        ("https://user:pass@cdn.test/video.mp4", "https://cdn.test/video.mp4"),
        ("http://cdn.test:8080/video.mp4", "http://cdn.test:8080/video.mp4"),
    ])
    func urlLogDescription(url: String, expected: String) throws {
        #expect(try #require(URL(string: url)).logDescription == expected)
    }
}
