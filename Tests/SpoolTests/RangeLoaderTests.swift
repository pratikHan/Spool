import Foundation
import Testing

@testable import Spool

struct RangeLoaderTests {
    let server = MockServer()
    let session = URLSession(configuration: MockServer.makeConfiguration())
    let video = makeTestBytes(1000)
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolTests-\(UUID().uuidString)", isDirectory: true)

    init() {
        server[path: "/video.mp4"] = .init(data: video)
    }

    var videoURL: URL { server.url("/video.mp4") }

    /// A loader over a fresh cache entry for the mock video, optionally pre-filled with `cached` ranges.
    func makeLoader(cached: [Range<Int>] = [], chunkSize: Int = 256 * 1024) async throws -> RangeLoader {
        let metadata = try await fetchMetadata(for: videoURL, using: session).metadata
        let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
        for range in cached {
            try await entry.write(video[range], at: range.lowerBound)
        }
        server.clearRequests()
        return await RangeLoader(entry: entry, url: videoURL, session: session, chunkSize: chunkSize)
    }

    /// The `Range` headers the server received, in order.
    var requestedRanges: [String?] { server.requests.map { $0.header("Range") } }

    // MARK: Metadata

    @Test func fetchesMetadataWithoutDownloadingTheFile() async throws {
        server[path: "/video.mp4"]?.chunkDelay = 0.05
        let probe = try await fetchMetadata(for: videoURL, using: session)
        let metadata = probe.metadata

        #expect(probe.firstBytes == video[0..<2])
        #expect(metadata.contentLength == 1000)
        #expect(metadata.mimeType == "video/mp4")
        #expect(metadata.eTag == "\"1\"")
        #expect(metadata.lastModified == "Wed, 09 Dec 2026 10:00:00 GMT")
        #expect(requestedRanges == ["bytes=0-1"])
        #expect(await eventually { server.openConnections == 0 })
    }

    @Test func fetchesMetadataFromServerWithoutRangeSupport() async throws {
        server[path: "/video.mp4"]?.supportsRanges = false
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.05

        let probe = try await fetchMetadata(for: videoURL, using: session)
        #expect(probe.metadata.contentLength == 1000)
        #expect(probe.firstBytes.isEmpty)
        // Cut off after the headers rather than downloading the whole file.
        #expect(await eventually { server.openConnections == 0 })
    }

    @Test func metadataReportsHTTPErrors() async {
        server[path: "/video.mp4"]?.forcedStatusCode = 404
        await #expect(throws: DownloadError.httpStatus(404)) {
            try await fetchMetadata(for: videoURL, using: session)
        }
    }

    @Test(arguments: [
        ("bytes 0-1/1000", ContentRange(range: 0..<2, total: 1000)),
        ("bytes 100-199/1000", ContentRange(range: 100..<200, total: 1000)),
        ("bytes 999-999/1000", ContentRange(range: 999..<1000, total: 1000)),
        ("bytes */1000", nil),
        ("bytes 0-99/*", nil),
        ("bytes 100-99/1000", nil),
        ("bytes 0-1000/1000", nil),
        ("items 0-1/1000", nil),
    ])
    func parsesContentRange(header: String, expected: ContentRange?) {
        #expect(ContentRange(header) == expected)
    }

    // MARK: Serving bytes

    @Test func coldReadDownloadsOnceAndCaches() async throws {
        let loader = try await makeLoader()

        #expect(try await readAll(loader.reader(for: 0..<1000)) == video)
        #expect(requestedRanges == ["bytes=0-999"])
        #expect(await loader.entry.cachedRanges == [0..<1000])

        // Second read is served from disk.
        #expect(try await readAll(loader.reader(for: 200..<700)) == video[200..<700])
        #expect(server.requests.count == 1)
    }

    @Test func partiallyCachedReadFetchesOnlyGaps() async throws {
        let loader = try await makeLoader(cached: [200..<400, 600..<700])

        #expect(try await readAll(loader.reader(for: 0..<1000)) == video)
        #expect(requestedRanges == ["bytes=0-199", "bytes=400-599", "bytes=700-999"])
    }

    @Test func sendsIfRangeWithTheCachedETag() async throws {
        let loader = try await makeLoader()
        _ = try await readAll(loader.reader(for: 0..<10))

        #expect(server.requests.first?.header("If-Range") == "\"1\"")
    }

    @Test func readsAreLimitedToChunkSize() async throws {
        let loader = try await makeLoader(cached: [0..<1000], chunkSize: 300)

        var sizes: [Int] = []
        for try await chunk in try await loader.reader(for: 0..<1000) {
            sizes.append(chunk.count)
        }
        #expect(sizes == [300, 300, 300, 100])
    }

    @Test func rejectsRangesOutsideTheFile() async throws {
        let loader = try await makeLoader()
        await #expect(throws: CacheEntryError.outOfBounds(900..<1100, contentLength: 1000)) {
            try await loader.reader(for: 900..<1100)
        }
    }

    // MARK: Sharing downloads

    @Test func concurrentReadersShareOneDownload() async throws {
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.005
        let loader = try await makeLoader()

        async let first = readAll(loader.reader(for: 0..<1000))
        async let second = readAll(loader.reader(for: 0..<1000))
        #expect(try await first == video)
        #expect(try await second == video)
        #expect(requestedRanges == ["bytes=0-999"])
    }

    @Test func overlappingReaderFetchesOnlyWhatIsNotInFlight() async throws {
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.01
        let loader = try await makeLoader()

        let first = try await loader.reader(for: 0..<600)
        async let firstBytes = readAll(first)
        #expect(await eventually { server.requests.count == 1 })

        // 300..<600 is already being downloaded for the first reader.
        #expect(try await readAll(loader.reader(for: 300..<1000)) == video[300..<1000])
        #expect(try await firstBytes == video[0..<600])
        #expect(requestedRanges == ["bytes=0-599", "bytes=600-999"])
    }

    @Test func readerBeforeAnInFlightDownloadStopsWhereItBegins() async throws {
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.01
        let loader = try await makeLoader()
        // Slow first byte, so the in-flight download hasn't written anything when the second reader starts.
        server[path: "/video.mp4"]?.responseDelay = 0.1

        let later = try await loader.reader(for: 500..<1000)
        async let laterBytes = readAll(later)
        #expect(await eventually { server.requests.count == 1 })

        // 500..<1000 is already being downloaded, so only 0..<500 is fetched for this reader.
        #expect(try await readAll(loader.reader(for: 0..<1000)) == video)
        #expect(try await laterBytes == video[500..<1000])
        #expect(requestedRanges == ["bytes=500-999", "bytes=0-499"])
    }

    // MARK: Cancellation

    @Test func cancellingTheOnlyReaderStopsTheDownload() async throws {
        // 100 slow chunks (10 s in all): even a starved CI simulator, where the cancel can take
        // seconds to land, can't receive the whole file first. The cancel cuts it short, so it's fast.
        server[path: "/video.mp4"]?.chunkSize = 10
        server[path: "/video.mp4"]?.chunkDelay = 0.1
        let loader = try await makeLoader()

        let reader = try await loader.reader(for: 0..<1000)
        let firstChunk = try #require(try await reader.next())
        #expect(firstChunk == video[0..<firstChunk.count])
        reader.cancel()

        #expect(await eventually { server.openConnections == 0 })
        let cached = await loader.entry.cachedRanges
        #expect(cached.count < 1000)
        #expect(cached.contains(0..<firstChunk.count))
        await #expect(throws: CancellationError.self) { try await reader.next() }
    }

    @Test func cancellingOneReaderKeepsTheDownloadForAnother() async throws {
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.01
        let loader = try await makeLoader()

        let leaving = try await loader.reader(for: 0..<1000)
        let staying = try await loader.reader(for: 0..<1000)
        _ = try await leaving.next()
        leaving.cancel()

        #expect(try await readAll(staying) == video)
        #expect(requestedRanges == ["bytes=0-999"])
    }

    @Test func cancelledBytesAreFlushed() async throws {
        // 100 slow chunks (10 s in all): even a starved CI simulator, where the cancel can take
        // seconds to land, can't receive the whole file first. The cancel cuts it short, so it's fast.
        server[path: "/video.mp4"]?.chunkSize = 10
        server[path: "/video.mp4"]?.chunkDelay = 0.1
        let loader = try await makeLoader()

        let reader = try await loader.reader(for: 0..<1000)
        _ = try await reader.next()
        reader.cancel()
        #expect(await eventually { server.openConnections == 0 })

        // What was downloaded before the cancel survives reopening the entry.
        let written = await loader.entry.cachedRanges
        #expect(!written.isEmpty)
        #expect(
            await eventually { (try? await CacheEntry(openingAt: directory).cachedRanges) == written },
            "\(written)"
        )
    }

    // MARK: Server behaviour and errors

    @Test func serverIgnoringRangesStillServesTheRightBytes() async throws {
        server[path: "/video.mp4"]?.supportsRanges = false
        let loader = try await makeLoader()

        #expect(try await readAll(loader.reader(for: 500..<800)) == video[500..<800])
        // Bytes before the requested range arrived first and were cached too.
        #expect(await loader.entry.cachedRanges == [0..<800])
    }

    @Test func droppedConnectionFailsTheReaderAndRetryResumes() async throws {
        server[path: "/video.mp4"]?.chunkSize = 100
        server[path: "/video.mp4"]?.chunkDelay = 0.01
        server[path: "/video.mp4"]?.failAfterBytes = 400
        let loader = try await makeLoader()

        await #expect(throws: URLError.self) {
            try await readAll(loader.reader(for: 0..<1000))
        }
        let cached = await loader.entry.cachedRanges
        #expect(cached.ranges.count <= 1 && cached.count <= 400)

        // The connection recovers; a new read fetches only what's still missing.
        server[path: "/video.mp4"]?.failAfterBytes = nil
        server.clearRequests()
        #expect(try await readAll(loader.reader(for: 0..<1000)) == video)
        #expect(requestedRanges == ["bytes=\(cached.count)-999"])
    }

    @Test func changedFileIsRejectedInsteadOfMixed() async throws {
        let loader = try await makeLoader(cached: [0..<100])
        server[path: "/video.mp4"]?.data = Data(makeTestBytes(1000).map { $0 ^ 0xFF })
        server[path: "/video.mp4"]?.eTag = "\"2\""

        await #expect(throws: DownloadError.resourceChanged) {
            try await readAll(loader.reader(for: 0..<1000))
        }
        #expect(await loader.entry.cachedRanges == [0..<100])
    }

    /// Without an ETag, `If-Range` uses the date. A changed file of the same length comes back
    /// with `200`, and only the new `Last-Modified` shows it's a different version.
    @Test func changedLastModifiedIsDetectedWithoutAnETag() async throws {
        server[path: "/video.mp4"]?.eTag = nil
        let loader = try await makeLoader(cached: [0..<100])
        server[path: "/video.mp4"]?.data = Data(makeTestBytes(1000).map { $0 ^ 0xFF })
        server[path: "/video.mp4"]?.lastModified = "Thu, 10 Dec 2026 10:00:00 GMT"

        await #expect(throws: DownloadError.resourceChanged) {
            try await readAll(loader.reader(for: 0..<1000))
        }
        #expect(await loader.entry.cachedRanges == [0..<100])
    }

    @Test func httpErrorFailsTheReader() async throws {
        let loader = try await makeLoader()
        server[path: "/video.mp4"]?.forcedStatusCode = 403

        await #expect(throws: DownloadError.httpStatus(403)) {
            try await readAll(loader.reader(for: 0..<1000))
        }
    }

    // MARK: Concurrency

    /// Several readers with random ranges over a randomly pre-cached entry, all at once.
    @Test(arguments: 0..<20)
    func concurrentRandomReadersGetExactBytes(seed: UInt64) async throws {
        var random = SplitMix64(seed: seed)
        server[path: "/video.mp4"]?.chunkSize = 50 + Int(random.next() % 200)
        server[path: "/video.mp4"]?.chunkDelay = 0.001
        let cached = (0..<3).map { _ in random.range(in: 1000) }
        let ranges = (0..<6).map { _ in random.range(in: 1000) }
        let loader = try await makeLoader(cached: cached, chunkSize: 64)

        try await withThrowingTaskGroup(of: (Range<Int>, Data).self) { group in
            for range in ranges {
                group.addTask { (range, try await readAll(loader.reader(for: range))) }
            }
            for try await (range, data) in group {
                #expect(data == video[range], "seed \(seed), range \(range)")
            }
        }
        // Every requested byte is now cached.
        let all = await loader.entry.cachedRanges
        #expect(ranges.allSatisfy { all.contains($0) }, "seed \(seed)")
    }
}

func readAll(_ reader: RangeReader) async throws -> Data {
    var data = Data()
    for try await chunk in reader {
        data.append(chunk)
    }
    return data
}
