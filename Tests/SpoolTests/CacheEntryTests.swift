import Foundation
import Testing

@testable import Spool

struct CacheEntryTests {
    /// Stand-in for a video: a deterministic, non-repeating-looking byte pattern.
    let source = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
    let start = Date(timeIntervalSince1970: 1_000_000)

    var metadata: CacheEntryMetadata {
        CacheEntryMetadata(
            contentLength: source.count,
            mimeType: "video/mp4",
            eTag: "\"v1\"",
            lastAccessedAt: start
        )
    }

    // MARK: Reading and writing

    @Test func newEntryIsEmptyAndSizedToContentLength() async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)

            #expect(await entry.cachedRanges.isEmpty)
            #expect(await !entry.isComplete)
            let size = try FileManager.default.attributesOfItem(atPath: dataPath(directory))[.size] as? Int
            #expect(size == source.count)
        }
    }

    @Test func readsBackWrittenBytes() async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await entry.write(source[1000..<3000], at: 1000)
            try await entry.write(source[3000..<4000], at: 3000)

            #expect(await entry.cachedRanges == [1000..<4000])
            #expect(try await entry.read(1000..<4000) == source[1000..<4000])
            #expect(try await entry.read(2500..<3500) == source[2500..<3500])  // spans both writes
        }
    }

    @Test func readingUncachedBytesThrows() async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await entry.write(source[0..<100], at: 0)

            await #expect(throws: CacheEntryError.notCached(50..<150)) {
                try await entry.read(50..<150)
            }
            await #expect(throws: CacheEntryError.notCached(200..<300)) {
                try await entry.read(200..<300)
            }
        }
    }

    @Test(arguments: [-1, 9_990])
    func outOfBoundsWriteThrows(offset: Int) async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            let error = CacheEntryError.outOfBounds(offset..<(offset + 20), contentLength: source.count)

            await #expect(throws: error) {
                try await entry.write(Data(count: 20), at: offset)
            }
            #expect(await entry.cachedRanges.isEmpty)
        }
    }

    @Test func dataFileIsSparse() async throws {
        try await withTemporaryDirectory { directory in
            let oneGigabyte = 1 << 30
            var metadata = metadata
            metadata.contentLength = oneGigabyte
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await entry.write(Data(repeating: 1, count: 4096), at: oneGigabyte / 2)
            try await entry.flush()

            let values = try directory.appendingPathComponent("data").resourceValues(forKeys: [
                .fileSizeKey, .totalFileAllocatedSizeKey,
            ])
            #expect(values.fileSize == oneGigabyte)
            #expect(try #require(values.totalFileAllocatedSize) < 1 << 20)
        }
    }

    // MARK: Persistence and crash safety

    @Test func flushedStateSurvivesReopening() async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await entry.write(source[0..<500], at: 0)
            try await entry.write(source[2000..<2500], at: 2000)
            try await entry.flush()

            let reopened = try CacheEntry(openingAt: directory)
            #expect(await reopened.cachedRanges == [0..<500, 2000..<2500])
            #expect(await reopened.metadata == metadata)
            #expect(try await reopened.read(2000..<2500) == source[2000..<2500])
        }
    }

    /// Simulates a crash: bytes written after the last flush must not be claimed on reopen.
    @Test func unflushedWritesAreNotClaimedAfterCrash() async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await entry.write(source[0..<1000], at: 0)
            try await entry.flush()
            try await entry.write(source[1000..<2000], at: 1000)
            // Even a later index save (here, for LRU) must not record the unflushed range.
            try await entry.markAccessed(now: start.addingTimeInterval(60))

            // "Crash": abandon `entry` without flushing.
            let reopened = try CacheEntry(openingAt: directory)
            #expect(await reopened.cachedRanges == [0..<1000])
            #expect(await reopened.metadata.lastAccessedAt == start.addingTimeInterval(60))
        }
    }

    @Test func completionIsRecordedOnFlush() async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await entry.write(source[5000...], at: 5000)
            try await entry.write(source[..<5000], at: 0)
            #expect(await entry.isComplete)
            #expect(await entry.metadata.completedAt == nil)  // not durable yet

            let finished = start.addingTimeInterval(30)
            try await entry.flush(now: finished)
            #expect(await entry.metadata.completedAt == finished)

            let reopened = try CacheEntry(openingAt: directory)
            #expect(await reopened.isComplete)
            #expect(await reopened.metadata.completedAt == finished)
            #expect(try await reopened.read(0..<source.count) == source)
        }
    }

    @Test func creatingReplacesAnExistingEntry() async throws {
        try await withTemporaryDirectory { directory in
            let old = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await old.write(source[0..<100], at: 0)
            try await old.flush()

            var newMetadata = metadata
            newMetadata.contentLength = 50
            newMetadata.eTag = "\"v2\""
            _ = try CacheEntry(creatingAt: directory, metadata: newMetadata)

            let reopened = try CacheEntry(openingAt: directory)
            #expect(await reopened.cachedRanges.isEmpty)
            #expect(await reopened.metadata == newMetadata)
        }
    }

    // MARK: Corruption

    @Test(arguments: CorruptionCase.allCases)
    func openingCorruptEntryThrows(corruption: CorruptionCase) async throws {
        try await withTemporaryDirectory { directory in
            let entry = try CacheEntry(creatingAt: directory, metadata: metadata)
            try await entry.write(source[0..<100], at: 0)
            try await entry.flush()

            try corruption.apply(to: directory, contentLength: source.count)

            #expect {
                try CacheEntry(openingAt: directory)
            } throws: { error in
                guard case .corrupt = error as? CacheEntryError else { return false }
                return true
            }
        }
    }

    @Test func openingMissingEntryThrows() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(throws: CacheEntryError.self) {
            try CacheEntry(openingAt: missing)
        }
    }
}

enum CorruptionCase: CaseIterable, Sendable {
    case garbageIndex
    case unsupportedVersion
    case rangePastContentLength
    case truncatedDataFile
    case missingDataFile

    func apply(to directory: URL, contentLength: Int) throws {
        let indexURL = directory.appendingPathComponent("index.json")
        switch self {
        case .garbageIndex:
            try Data("not json".utf8).write(to: indexURL)
        case .unsupportedVersion:
            try editIndex(at: indexURL) { $0["version"] = 999 }
        case .rangePastContentLength:
            try editIndex(at: indexURL) { $0["ranges"] = [[0, contentLength + 1]] }
        case .truncatedDataFile:
            let file = try FileHandle(forUpdating: directory.appendingPathComponent("data"))
            try file.truncate(atOffset: UInt64(contentLength / 2))
            try file.close()
        case .missingDataFile:
            try FileManager.default.removeItem(at: directory.appendingPathComponent("data"))
        }
    }

    private func editIndex(at url: URL, _ edit: (inout [String: Any]) -> Void) throws {
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }
}

// MARK: - Helpers

private func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SpoolTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
}

private func dataPath(_ directory: URL) -> String {
    directory.appendingPathComponent("data").path
}
