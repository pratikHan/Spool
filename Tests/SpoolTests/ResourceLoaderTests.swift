import AVFoundation
import Foundation
import Testing

@testable import Spool

/// End-to-end: AVFoundation loads the fixture videos through Spool, from the mock server.
struct ResourceLoaderTests {
    let server = MockServer()
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolTests-\(UUID().uuidString)", isDirectory: true)
    let faststart: Data
    let moovAtEnd: Data

    init() throws {
        faststart = try Data(contentsOf: fixtureURL("faststart"))
        moovAtEnd = try Data(contentsOf: fixtureURL("moov-at-end"))
        server[path: "/faststart.mp4"] = .init(data: faststart)
        server[path: "/moov-at-end.mp4"] = .init(data: moovAtEnd)
    }

    func makeSpool() -> Spool {
        Spool(configuration: .init(directory: directory, sessionConfiguration: MockServer.makeConfiguration()))
    }

    // MARK: Playback through the cache

    @Test func assetLoadsThroughTheCache() async throws {
        try await withTimeout { () async throws in
            let url = server.url("/faststart.mp4")
            let asset = makeSpool().asset(for: url)
            let (isPlayable, duration) = try await asset.load(.isPlayable, .duration)

            #expect(isPlayable)
            #expect(abs(duration.seconds - 10) < 0.1)
            #expect(asset.url.scheme == "spool-https")
            #expect(!server.requests.isEmpty)
        }
    }

    @Test func moovAtEndFileLoadsByFetchingTheTail() async throws {
        try await withTimeout { () async throws in
            // Slow enough that reading the file from the start can't reach the index before
            // AVFoundation asks for the tail directly.
            server[path: "/moov-at-end.mp4"]?.chunkSize = 16 * 1024
            server[path: "/moov-at-end.mp4"]?.chunkDelay = 0.01
            let asset = makeSpool().asset(for: server.url("/moov-at-end.mp4"))
            #expect(abs(try await asset.load(.duration).seconds - 10) < 0.1)

            // The index sits at the end of the file, so AVFoundation must ask for bytes near the end.
            let starts = server.requests.compactMap { $0.header("Range") }.compactMap(rangeStart)
            #expect(starts.contains { $0 > moovAtEnd.count / 2 }, "\(starts)")
        }
    }

    @Test func fullyCachedVideoPlaysOffline() async throws {
        try await withTimeout { () async throws in
            let url = server.url("/faststart.mp4")
            let spool = makeSpool()
            #expect(try await readAllSamples(of: spool.asset(for: url)) > 0)

            // Every byte the reader needed is cached and flushed.
            let entryDirectory = await spool.store.entryDirectory(for: url)
            #expect(await eventually { (try? await CacheEntry(openingAt: entryDirectory).isComplete) == true })

            // The server goes away; a fresh Spool on the same directory still plays the video.
            server[path: "/faststart.mp4"]?.forcedStatusCode = 500
            server.clearRequests()
            let offline = makeSpool().asset(for: url)

            #expect(abs(try await offline.load(.duration).seconds - 10) < 0.1)
            #expect(try await readAllSamples(of: offline) > 0)
            #expect(server.requests.isEmpty)
        }
    }

    @Test func assetsForTheSameURLShareOneEntry() async throws {
        try await withTimeout { () async throws in
            let url = server.url("/faststart.mp4")
            let spool = makeSpool()
            let first = spool.asset(for: url)
            let second = spool.asset(for: url)

            async let firstDuration = first.load(.duration)
            async let secondDuration = second.load(.duration)
            _ = try await (firstDuration, secondDuration)

            // One probe; its bytes also answer both assets' first data request.
            let probes = server.requests.filter { $0.header("Range") == "bytes=0-1" }
            #expect(probes.count == 1)
        }
    }

    @Test func firstPlayDoesNotRefetchTheProbedBytes() async throws {
        try await withTimeout { () async throws in
            _ = try await makeSpool().asset(for: server.url("/faststart.mp4")).load(.duration)

            let ranges = server.requests.compactMap { $0.header("Range") }
            #expect(ranges.first == "bytes=0-1")
            #expect(ranges.filter { $0 == "bytes=0-1" }.count == 1, "\(ranges)")
        }
    }

    @Test func missingVideoFailsToLoad() async throws {
        try await withTimeout { () async throws in
            let asset = makeSpool().asset(for: server.url("/missing.mp4"))
            await #expect(throws: (any Error).self) {
                try await asset.load(.duration)
            }
        }
    }

    @Test func nonHTTPURLsAreNotCached() async throws {
        try await withTimeout { () async throws in
            let fileURL = try fixtureURL("faststart")
            let asset = makeSpool().asset(for: fileURL)

            #expect(!(asset is SpoolAsset))
            #expect(asset.url == fileURL)
            #expect(try await asset.load(.isPlayable))
        }
    }

    // MARK: Building blocks

    @Test(arguments: [
        (
            "https://cdn.example.com/a/video.mp4?token=abc#t=5",
            "spool-https://cdn.example.com/a/video.mp4?token=abc#t=5"
        ),
        ("http://example.com:8080/v.mov", "spool-http://example.com:8080/v.mov"),
        ("HTTPS://example.com/v.mp4", "spool-https://example.com/v.mp4"),
    ])
    func rewritesSchemeBothWays(original: String, rewritten: String) throws {
        let url = try #require(URL(string: original))
        let spoolURL = try #require(url.spoolURL)

        #expect(spoolURL.absoluteString == rewritten)
        #expect(spoolURL.originalURL?.absoluteString == rewritten.replacingOccurrences(of: "spool-", with: ""))
    }

    @Test(arguments: ["file:///tmp/v.mp4", "ftp://example.com/v.mp4", "data:video/mp4;base64,AAAA"])
    func onlyHTTPIsRewritten(string: String) throws {
        let url = try #require(URL(string: string))
        #expect(url.spoolURL == nil)
        #expect(url.originalURL == nil)
    }

    @Test(arguments: [
        // (currentOffset, requestedOffset, requestedLength, toEnd, expected) for a 1000-byte file
        (0, 0, 2, false, 0..<2),  // the usual first request
        (100, 100, 500, false, 100..<600),
        (300, 100, 500, false, 300..<600),  // partly delivered already
        (900, 900, 500, false, 900..<1000),  // clamped to the file
        (400, 400, 10, true, 400..<1000),  // to end of resource
        (1000, 1000, 10, false, 1000..<1000),  // nothing left
    ])
    func dataRequestRange(current: Int, offset: Int, length: Int, toEnd: Bool, expected: Range<Int>) {
        let request = DataRequest(
            currentOffset: current,
            requestedOffset: offset,
            requestedLength: length,
            toEndOfResource: toEnd
        )
        #expect(request.range(contentLength: 1000) == expected)
    }

    @Test(
        arguments: [
            ("video/mp4", "https://x/v", "public.mpeg-4"),
            ("video/quicktime", "https://x/v", "com.apple.quicktime-movie"),
            ("application/octet-stream", "https://x/v.mov", "com.apple.quicktime-movie"),
            (nil, "https://x/v.mp4", "public.mpeg-4"),
            ("application/octet-stream", "https://x/v", "public.mpeg-4"),
        ] as [(String?, String, String)]
    )
    func contentType(mimeType: String?, url: String, expected: String) throws {
        #expect(contentTypeIdentifier(mimeType: mimeType, url: try #require(URL(string: url))) == expected)
    }
}

// MARK: - Helpers

/// The first byte offset of a `bytes=a-b` header.
private func rangeStart(_ header: String) -> Int? {
    guard header.hasPrefix("bytes=") else { return nil }
    return Int(header.dropFirst("bytes=".count).prefix { $0 != "-" })
}

/// Decodes nothing but reads every sample of every track, which makes AVFoundation request the
/// whole file. Returns the number of samples.
///
/// `AVAssetReader` blocks, so it runs on a dispatch queue rather than a Swift concurrency
/// thread, which the loader needs free to make progress.
private func readAllSamples(of asset: AVAsset) async throws -> Int {
    let tracks = try await asset.load(.tracks)
    let reader = try AVAssetReader(asset: asset)
    let outputs = tracks.map { AVAssetReaderTrackOutput(track: $0, outputSettings: nil) }
    outputs.forEach(reader.add)

    let box = UncheckedBox((reader, outputs))
    return try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            let (reader, outputs) = box.value
            reader.startReading()
            var count = 0
            var active = outputs
            // Round-robin so no track's output is left unread while another is drained.
            while !active.isEmpty {
                active = active.filter { output in
                    guard output.copyNextSampleBuffer() != nil else { return false }
                    count += 1
                    return true
                }
            }
            if reader.status == .completed {
                continuation.resume(returning: count)
            } else {
                continuation.resume(throwing: reader.error ?? CocoaError(.fileReadUnknown))
            }
        }
    }
}

/// Moves non-Sendable AVFoundation objects to a queue that is then their only user.
private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
