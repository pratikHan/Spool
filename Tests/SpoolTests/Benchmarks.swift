import AVFoundation
import Foundation
import Testing

@testable import Spool

/// Startup time with and without Spool, against a real server (NFR-5).
///
/// Off by default, since it needs the network and takes a while:
///
/// ```sh
/// SPOOL_BENCHMARK=1 swift test --filter Benchmarks
/// SPOOL_BENCHMARK=1 SPOOL_BENCHMARK_URL=https://… SPOOL_BENCHMARK_RUNS=15 swift test --filter Benchmarks
/// ```
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SPOOL_BENCHMARK"] != nil))
struct Benchmarks {
    let environment = ProcessInfo.processInfo.environment

    var urls: [URL] {
        let defaults = [
            "https://test-videos.co.uk/vids/jellyfish/mp4/h264/720/Jellyfish_720_10s_5MB.mp4",
            "https://media.w3.org/2010/05/sintel/trailer.mp4",
        ]
        return (environment["SPOOL_BENCHMARK_URL"].map { [$0] } ?? defaults).compactMap(URL.init(string:))
    }

    var runs: Int { environment["SPOOL_BENCHMARK_RUNS"].flatMap(Int.init) ?? 9 }

    /// Each run asks for a new URL (an ignored query parameter), so AVFoundation can't reuse data it
    /// loaded in an earlier run. The uncached runs share one `Spool`, like an app would, so they reuse
    /// connections just as plain `AVPlayer` does. The cached runs use a cache key that ignores the
    /// query, so every run hits the copy on disk.
    @Test func timeToFirstFrame() async throws {
        var report = [
            "| Video | Plain AVPlayer | Spool, not cached | Spool, cached |",
            "|---|---|---|---|",
        ]
        for url in urls {
            let uncachedSpool = Spool(configuration: .init(directory: temporaryDirectory()))
            let cachedSpool = Spool(configuration: .init(directory: temporaryDirectory(), cacheKey: withoutQuery))
            cachedSpool.prefetch(url, bytes: .max)
            #expect(await eventually(timeout: 120) { await cachedSpool.cacheStatus(for: url) == .complete })

            var plain: [TimeInterval] = []
            var uncached: [TimeInterval] = []
            var cached: [TimeInterval] = []
            // Interleaved, so server and network conditions affect each the same way.
            for _ in 0..<runs {
                plain.append(try await timeToFirstFrame(AVPlayerItem(url: uniqueURL(url))))
                uncached.append(try await timeToFirstFrame(uncachedSpool.playerItem(for: uniqueURL(url))))
                cached.append(try await timeToFirstFrame(cachedSpool.playerItem(for: uniqueURL(url))))
            }
            let columns = [url.lastPathComponent, summary(plain), summary(uncached), summary(cached)]
            report.append("| " + columns.joined(separator: " | ") + " |")
        }
        print(
            """

            Time to first frame, median (min–max) of \(runs) runs:
            \(report.joined(separator: "\n"))

            """
        )
    }

    private func uniqueURL(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "run", value: UUID().uuidString)]
        return components?.url ?? url
    }

    /// Seconds from creating a player to its playhead moving.
    @MainActor
    private func timeToFirstFrame(_ item: AVPlayerItem) async throws -> TimeInterval {
        let start = Date.now
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        defer { player.replaceCurrentItem(with: nil) }

        while player.currentTime().seconds <= 0 {
            try #require(item.status != .failed, "\(String(describing: item.error))")
            try #require(Date.now.timeIntervalSince(start) < 60, "didn't start within a minute")
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return Date.now.timeIntervalSince(start)
    }

    private let withoutQuery: @Sendable (URL) -> String = { url in
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        return components?.string ?? url.absoluteString
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SpoolBenchmark-\(UUID().uuidString)")
    }

    private func summary(_ times: [TimeInterval]) -> String {
        let sorted = times.sorted()
        func ms(_ time: TimeInterval) -> String { "\(Int((time * 1000).rounded())) ms" }
        guard let first = sorted.first, let last = sorted.last else { return "–" }
        return "\(ms(sorted[sorted.count / 2])) (\(ms(first))–\(ms(last)))"
    }
}
