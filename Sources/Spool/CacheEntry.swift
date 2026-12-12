import Foundation

/// What Spool knows about a cached video, besides which bytes it has.
struct CacheEntryMetadata: Codable, Sendable, Equatable {
    var contentLength: Int
    var mimeType: String?
    var eTag: String?
    var lastModified: String?
    /// When every byte became durably cached.
    var completedAt: Date?
    /// When the server last confirmed this version of the file (length and validators).
    var validatedAt: Date?
    var lastAccessedAt: Date
}

enum CacheEntryError: Error, Equatable {
    /// The range extends outside `0..<contentLength`.
    case outOfBounds(Range<Int>, contentLength: Int)
    /// Some bytes of the range haven't been written.
    case notCached(Range<Int>)
    /// The entry on disk is unreadable or inconsistent and should be deleted.
    case corrupt(String)
}

extension CacheEntryMetadata {
    /// Whether `other` describes the same version of the file, judged by what the server sends.
    func isSameVersion(as other: CacheEntryMetadata) -> Bool {
        contentLength == other.contentLength && eTag == other.eTag && lastModified == other.lastModified
    }
}

/// One cached video: a sparse data file plus an index of the byte ranges it contains.
///
/// Layout of `directory`:
/// - `data`: sized to the full content length up front. Unwritten regions are holes that take
///   no disk space (APFS sparse files) and read as zeros, which is why the index is the only
///   source of truth for what's cached.
/// - `index.json`: format version, metadata and the byte ranges that are durably on disk.
///
/// Crash safety: written bytes are tracked separately from persisted ones. `flush()` syncs the
/// data file first and only then records those ranges in the index, so after a crash the index
/// may miss some bytes (they're simply downloaded again) but never claims bytes that aren't there.
actor CacheEntry {
    static let indexVersion = 1

    let directory: URL
    private(set) var metadata: CacheEntryMetadata
    /// Every byte written so far. Reads are allowed from these.
    private(set) var cachedRanges: ByteRangeSet
    /// The subset of `cachedRanges` known to be on disk. Only this is ever saved to the index.
    private var persistedRanges: ByteRangeSet
    private let file: FileHandle
    /// Set by `retire()`: the index is never saved again.
    private var isRetired = false

    var isComplete: Bool { cachedRanges.count == metadata.contentLength }

    /// Creates a new, empty entry in `directory`, replacing any entry already there.
    init(creatingAt directory: URL, metadata: CacheEntryMetadata) throws {
        precondition(metadata.contentLength >= 0, "content length can't be negative")

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let dataURL = Self.dataURL(in: directory)
        // Allows background writes while the device is locked (e.g. audio playback),
        // which the default `.complete` protection would block.
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        guard fileManager.createFile(atPath: dataURL.path, contents: nil, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: dataURL.path])
        }
        file = try FileHandle(forUpdating: dataURL)
        try file.truncate(atOffset: UInt64(metadata.contentLength))

        self.directory = directory
        self.metadata = metadata
        cachedRanges = ByteRangeSet()
        persistedRanges = ByteRangeSet()

        try Self.saveIndex(Index(metadata: metadata, ranges: persistedRanges), in: directory)
    }

    /// Opens an existing entry. Throws `CacheEntryError.corrupt` if it's unusable.
    init(openingAt directory: URL) throws {
        let index = try Index(loadingFrom: directory)
        let contentLength = index.metadata.contentLength

        let dataURL = Self.dataURL(in: directory)
        let size = try? FileManager.default.attributesOfItem(atPath: dataURL.path)[.size] as? Int
        guard size == contentLength else {
            throw CacheEntryError.corrupt(
                "Data file size \(size.map(String.init) ?? "missing"), expected \(contentLength)"
            )
        }

        file = try FileHandle(forUpdating: dataURL)
        self.directory = directory
        metadata = index.metadata
        cachedRanges = index.ranges
        persistedRanges = index.ranges
    }

    /// Writes `data` at `offset`. The bytes can be read back immediately, but only survive a
    /// crash once `flush()` has been called.
    func write(_ data: Data, at offset: Int) throws {
        let range = offset..<(offset + data.count)
        try checkBounds(range)
        guard !data.isEmpty else { return }

        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: data)
        cachedRanges.insert(range)
    }

    /// Reads bytes that have been written. Callers should read in bounded chunks rather than
    /// whole videos, to keep memory use flat.
    func read(_ range: Range<Int>) throws -> Data {
        try checkBounds(range)
        guard cachedRanges.contains(range) else { throw CacheEntryError.notCached(range) }
        guard !range.isEmpty else { return Data() }

        try file.seek(toOffset: UInt64(range.lowerBound))
        let data = try file.read(upToCount: range.count) ?? Data()
        guard data.count == range.count else {
            throw CacheEntryError.corrupt("Short read: \(data.count) of \(range.count) bytes at \(range.lowerBound)")
        }
        return data
    }

    /// Makes everything written so far durable, then records it in the index.
    func flush(now: Date = .now) throws {
        guard cachedRanges != persistedRanges else { return }

        try syncDataFile()
        persistedRanges = cachedRanges
        if persistedRanges.count == metadata.contentLength, metadata.completedAt == nil {
            metadata.completedAt = now
        }
        try saveIndex()
    }

    /// Records a playback or prefetch, for least-recently-used eviction.
    func markAccessed(now: Date = .now) throws {
        metadata.lastAccessedAt = now
        // Saves only the persisted ranges, so this never claims unsynced bytes.
        try saveIndex()
    }

    /// Records that the server still has this version of the file.
    func markValidated(now: Date = .now) throws {
        metadata.validatedAt = now
        try saveIndex()
    }

    /// Stops the entry from saving its index, so its directory can be deleted and reused without
    /// this entry overwriting a new one there.
    ///
    /// Reads and writes keep working on the open file (unlinked once the directory is deleted), so a
    /// player still using the entry carries on. The disk space is freed when the entry is released.
    func retire() {
        isRetired = true
    }

    // MARK: - Private

    private func checkBounds(_ range: Range<Int>) throws {
        guard range.lowerBound >= 0, range.upperBound <= metadata.contentLength else {
            throw CacheEntryError.outOfBounds(range, contentLength: metadata.contentLength)
        }
    }

    /// Orders the data writes before the index write that follows.
    ///
    /// `F_BARRIERFSYNC` guarantees that ordering at a fraction of the cost of `F_FULLFSYNC`,
    /// which waits for the drive to flush its cache. Plain `fsync` is the fallback.
    private func syncDataFile() throws {
        if fcntl(file.fileDescriptor, F_BARRIERFSYNC) == -1 {
            try file.synchronize()
        }
    }

    private func saveIndex() throws {
        guard !isRetired else { return }
        try Self.saveIndex(Index(metadata: metadata, ranges: persistedRanges), in: directory)
    }

    /// Writes to a temporary file and renames it over the old index, so a crash leaves
    /// either the old index or the new one, never a partial file.
    private static func saveIndex(_ index: Index, in directory: URL) throws {
        try JSONEncoder().encode(index).write(
            to: indexURL(in: directory),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    static func dataURL(in directory: URL) -> URL { directory.appendingPathComponent("data") }
    private static func indexURL(in directory: URL) -> URL { directory.appendingPathComponent("index.json") }

    /// The contents of `index.json`.
    struct Index: Codable {
        var version = CacheEntry.indexVersion
        var metadata: CacheEntryMetadata
        var ranges: ByteRangeSet

        init(metadata: CacheEntryMetadata, ranges: ByteRangeSet) {
            self.metadata = metadata
            self.ranges = ranges
        }

        /// Reads and checks an entry's index without opening its data file.
        init(loadingFrom directory: URL) throws {
            do {
                self = try JSONDecoder().decode(Index.self, from: Data(contentsOf: CacheEntry.indexURL(in: directory)))
            } catch {
                throw CacheEntryError.corrupt("Unreadable index: \(error)")
            }
            guard version == CacheEntry.indexVersion else {
                throw CacheEntryError.corrupt("Unsupported index version \(version)")
            }
            if let last = ranges.ranges.last, last.upperBound > metadata.contentLength {
                throw CacheEntryError.corrupt("Range \(last) is past the content length \(metadata.contentLength)")
            }
        }
    }
}
