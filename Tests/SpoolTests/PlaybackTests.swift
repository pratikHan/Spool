import AVFoundation
import Foundation
import Testing

@testable import Spool

/// Real `AVPlayer` playback through Spool, from the mock server.
struct PlaybackTests {
    let server = MockServer()
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolPlayback-\(UUID().uuidString)", isDirectory: true)
    let video: Data

    init() throws {
        video = try Data(contentsOf: fixtureURL("faststart"))
        // About 50 KB/s, 1.5 times the video's bitrate: playback keeps up, but reading the file
        // from the start can't reach the 8-second mark before the test seeks there.
        server[path: "/video.mp4"] = .init(data: video, chunkSize: 1024, chunkDelay: 0.02)
    }

    func makeSpool() -> Spool {
        Spool(configuration: .init(directory: directory, sessionConfiguration: MockServer.makeConfiguration()))
    }

    @Test func playsSeeksIntoUncachedBytesAndReplaysThemOffline() async throws {
        try await withTimeout(90) { () async throws in
            let url = server.url("/video.mp4")

            // First session: play a second, then seek far ahead and play to the end.
            try await play(makeSpool().playerItem(for: url), from: 0, for: 1, thenSeekTo: 8)

            // The seek must have started a download far into the file, not waited for the one from the start.
            let starts = server.requests.compactMap { $0.header("Range") }.compactMap(rangeStart)
            let seekOffset = try #require(starts.filter { $0 > video.count / 2 }.min(), "no far download: \(starts)")
            #expect(await eventually { server.openConnections == 0 })

            // Second session, offline: everything from the 8-second mark on plays from the cache.
            server[path: "/video.mp4"]?.forcedStatusCode = 500
            server.clearRequests()
            try await play(makeSpool().playerItem(for: url), from: 8, for: nil, thenSeekTo: nil)

            // AVPlayer may still speculatively ask for unwatched bytes (from before the seek), which
            // fail harmlessly. Spool only requests missing bytes, so no request may reach the watched part.
            let offlineRanges = server.requests.compactMap { $0.header("Range") }
            let offlineEnds = offlineRanges.map { rangeEnd($0) ?? .max }
            #expect(offlineEnds.allSatisfy { $0 < seekOffset }, "\(offlineRanges), seek offset \(seekOffset)")
        }
    }

    /// AVFoundation doesn't cancel loading requests when an item is released, so Spool must:
    /// otherwise every video swiped past in a feed would keep downloading.
    @Test func releasingAPlayingItemStopsItsDownloads() async throws {
        try await withTimeout { () async throws in
            // 10 KB/s: finishing the file on its own would take over 30 seconds.
            server[path: "/video.mp4"]?.chunkDelay = 0.1
            let spool = makeSpool()
            do {
                let item = spool.playerItem(for: server.url("/video.mp4"))
                let player = AVPlayer(playerItem: item)
                player.isMuted = true
                player.play()
                try #require(await eventually { server.openConnections > 0 })
                player.replaceCurrentItem(with: nil)
            }

            #expect(await eventually { server.openConnections == 0 }, "downloads kept running")
            let entry = try CacheEntry(openingAt: await spool.store.entryDirectory(for: server.url("/video.mp4")))
            #expect(await entry.cachedRanges.count < video.count)
        }
    }

    /// Plays `item` from `start`, either for `duration` seconds and then from `seekTarget` to the
    /// end, or straight to the end.
    private func play(_ item: AVPlayerItem, from start: Double, for duration: Double?, thenSeekTo seekTarget: Double?)
        async throws
    {
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause() }

        try #require(await eventually(timeout: 20) { item.status != .unknown })
        try #require(item.status == .readyToPlay, "\(String(describing: item.error))")

        if start > 0 {
            #expect(await player.seek(to: time(start), toleranceBefore: .zero, toleranceAfter: .zero))
        }
        player.play()

        if let duration, let seekTarget {
            try #require(await eventually(timeout: 20) { player.currentTime().seconds >= start + duration })
            #expect(await player.seek(to: time(seekTarget), toleranceBefore: .zero, toleranceAfter: .zero))
        }

        let reachedEnd = await eventually(timeout: 30) { player.currentTime().seconds >= 9.9 }
        #expect(reachedEnd, "stopped at \(player.currentTime().seconds) s, error: \(String(describing: item.error))")
        #expect(item.error == nil)
    }

    private func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 600)
    }
}

/// The first byte offset of a `bytes=a-b` header.
func rangeStart(_ header: String) -> Int? {
    guard header.hasPrefix("bytes=") else { return nil }
    return Int(header.dropFirst("bytes=".count).prefix { $0 != "-" })
}

/// The last byte offset of a `bytes=a-b` header, or nil if it's open-ended.
func rangeEnd(_ header: String) -> Int? {
    guard header.hasPrefix("bytes="), let dash = header.firstIndex(of: "-") else { return nil }
    return Int(header[header.index(after: dash)...])
}
