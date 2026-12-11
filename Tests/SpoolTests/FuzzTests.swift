import Foundation
import Testing

@testable import Spool

/// Random servers, random cache states and concurrent random readers, checked byte for byte.
///
/// Each seed is reproducible: a failure message names its seed, and running only that seed
/// (`swift test --filter FuzzTests`, with the seed added to `seeds`) replays the same scenario.
/// Set `SPOOL_FUZZ_SEEDS` to run more seeds, e.g. `SPOOL_FUZZ_SEEDS=2000 swift test --filter FuzzTests`.
/// Seeds run one at a time: in parallel, 100 seeds (each with its own server, session and readers)
/// saturated small CI machines and starved unrelated timing-sensitive tests.
@Suite(.serialized)
struct FuzzTests {
    static let seeds: [UInt64] = {
        let count = ProcessInfo.processInfo.environment["SPOOL_FUZZ_SEEDS"].flatMap(UInt64.init) ?? 100
        return Array(0..<count)
    }()

    @Test(arguments: seeds)
    func readersGetExactBytesAndTheIndexNeverLies(seed: UInt64) async throws {
        var random = SplitMix64(seed: seed)
        let scenario = Scenario(random: &random)
        let server = MockServer()
        server[path: "/video.mp4"] = scenario.resource
        let session = URLSession(configuration: MockServer.makeConfiguration())
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpoolFuzz-\(seed)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let entry = try CacheEntry(
            creatingAt: directory,
            metadata: CacheEntryMetadata(contentLength: scenario.source.count, eTag: "\"1\"", lastAccessedAt: .now)
        )
        for range in scenario.precached {
            try await entry.write(scenario.source[range], at: range.lowerBound)
        }
        try await entry.flush()
        let loader = await RangeLoader(
            entry: entry,
            url: server.url("/video.mp4"),
            session: session,
            chunkSize: scenario.chunkSize,
            flushThreshold: scenario.flushThreshold
        )

        let context = "seed \(seed): \(scenario)"
        try await withThrowingTaskGroup(of: Void.self) { group in
            for plan in scenario.readers {
                group.addTask {
                    try await run(
                        plan,
                        loader: loader,
                        source: scenario.source,
                        mayFail: scenario.dropsConnections,
                        context: context
                    )
                }
            }
            // A relaunch after a crash, while downloads are still writing.
            group.addTask {
                try await Task.sleep(nanoseconds: scenario.midFlightCheckDelay)
                try verifyDisk(directory, source: scenario.source, context: "\(context) (mid-flight)")
            }
            try await group.waitForAll()
        }

        #expect(await eventually { server.openConnections == 0 }, "\(context): downloads left running")

        // What the loader says is cached really is, both in memory and after reopening.
        let cached = await entry.cachedRanges
        for range in cached.ranges {
            #expect(try await entry.read(range) == scenario.source[range], "\(context): cached \(range)")
        }
        try verifyDisk(directory, source: scenario.source, context: "\(context) (end)")
    }
}

// MARK: - Scenario

private struct Scenario: CustomStringConvertible {
    struct ReaderPlan {
        var range: Range<Int>
        /// Cancel after this many chunks, or read to the end.
        var cancelAfterChunks: Int?
        var startDelay: UInt64
    }

    var source: Data
    var resource: MockServer.Resource
    var precached: [Range<Int>]
    var chunkSize: Int
    var flushThreshold: Int
    var readers: [ReaderPlan]
    var midFlightCheckDelay: UInt64

    var dropsConnections: Bool { resource.failAfterBytes != nil }

    init(random: inout SplitMix64) {
        let size = Int.random(in: 1...20_000, using: &random)
        source = makeTestBytes(size)

        resource = MockServer.Resource(data: source)
        resource.supportsRanges = Int.random(in: 0..<10, using: &random) != 0  // 10% ignore Range
        resource.chunkSize = Int.random(in: 1...4096, using: &random)
        resource.chunkDelay = Bool.random(using: &random) ? 0 : 0.001
        resource.responseDelay = Bool.random(using: &random) ? 0 : 0.003
        if Int.random(in: 0..<5, using: &random) == 0 {  // 20% drop every connection
            resource.failAfterBytes = Int.random(in: 0...size, using: &random)
        }

        precached = (0..<Int.random(in: 0...4, using: &random)).map { _ in random.range(in: size) }
        chunkSize = Int.random(in: 1...2048, using: &random)
        flushThreshold = Int.random(in: 1...8192, using: &random)
        readers = (0..<Int.random(in: 1...8, using: &random)).map { _ in
            ReaderPlan(
                range: random.range(in: size),
                cancelAfterChunks: Bool.random(using: &random) ? Int.random(in: 1...5, using: &random) : nil,
                startDelay: Bool.random(using: &random) ? 0 : UInt64.random(in: 0...5_000_000, using: &random)
            )
        }
        midFlightCheckDelay = UInt64.random(in: 0...10_000_000, using: &random)
    }

    var description: String {
        let ranges = resource.supportsRanges ? "ranges" : "no ranges"
        let failure = resource.failAfterBytes.map { ", fails after \($0)" } ?? ""
        return "\(source.count) bytes, \(ranges)\(failure), server chunks \(resource.chunkSize), "
            + "precached \(precached), readers \(readers.map { "\($0.range)/\($0.cancelAfterChunks.map(String.init) ?? "all")" })"
    }
}

// MARK: - Checks

/// Reads `plan.range` and checks every byte that arrives, whatever the outcome.
private func run(
    _ plan: Scenario.ReaderPlan,
    loader: RangeLoader,
    source: Data,
    mayFail: Bool,
    context: String
) async throws {
    try await Task.sleep(nanoseconds: plan.startDelay)
    let reader = try await loader.reader(for: plan.range)

    var received = Data()
    var chunks = 0
    do {
        while let chunk = try await reader.next() {
            received.append(chunk)
            chunks += 1
            if let limit = plan.cancelAfterChunks, chunks >= limit {
                reader.cancel()
                break
            }
        }
    } catch is URLError {
        // Expected when the server drops connections.
    }

    let start = plan.range.lowerBound
    #expect(received == source[start..<(start + received.count)], "\(context): reader \(plan.range)")
    if plan.cancelAfterChunks == nil, received.count < plan.range.count {
        // Only a dropped connection may end a full read early.
        #expect(mayFail, "\(context): reader \(plan.range) stopped early")
    }
}

/// Opens the entry as a fresh process would and checks every claimed byte against the source.
private func verifyDisk(_ directory: URL, source: Data, context: String) throws {
    guard let index = try? Data(contentsOf: directory.appendingPathComponent("index.json")),
        let claimed = try? JSONDecoder().decode(DiskIndex.self, from: index).ranges
    else {
        Issue.record("\(context): unreadable index")
        return
    }
    let file = try FileHandle(forReadingFrom: directory.appendingPathComponent("data"))
    defer { try? file.close() }
    for range in claimed.ranges {
        try file.seek(toOffset: UInt64(range.lowerBound))
        let bytes = try file.read(upToCount: range.count) ?? Data()
        #expect(bytes == source[range], "\(context): index claims \(range)")
    }
}

/// The part of `index.json` the check needs, decoded independently of `CacheEntry`.
private struct DiskIndex: Decodable {
    var ranges: ByteRangeSet
}
