/// A set of byte offsets, stored as sorted, non-overlapping, non-adjacent half-open ranges.
///
/// Tracks which parts of a video are on disk. Because the stored form is canonical
/// (`[0..<10] + [10..<20]` is always kept as `[0..<20]`), two sets with the same bytes are `==`.
///
/// Offsets are `Int`, which is 64-bit on every supported platform.
struct ByteRangeSet: Sendable, Hashable {
    private(set) var ranges: [Range<Int>] = []

    init() {}

    init(_ ranges: some Sequence<Range<Int>>) {
        for range in ranges {
            insert(range)
        }
    }

    var isEmpty: Bool { ranges.isEmpty }

    /// Total number of bytes in the set.
    var count: Int { ranges.reduce(0) { $0 + $1.count } }

    func contains(_ offset: Int) -> Bool {
        let index = firstIndex { $0.upperBound > offset }
        return index < ranges.endIndex && ranges[index].lowerBound <= offset
    }

    /// Whether every byte of `range` is in the set. An empty range is always contained.
    func contains(_ range: Range<Int>) -> Bool {
        guard !range.isEmpty else { return true }
        let index = firstIndex { $0.upperBound > range.lowerBound }
        return index < ranges.endIndex
            && ranges[index].lowerBound <= range.lowerBound
            && ranges[index].upperBound >= range.upperBound
    }

    /// Adds `range`, merging it with any ranges it overlaps or touches.
    mutating func insert(_ range: Range<Int>) {
        precondition(range.lowerBound >= 0, "byte offsets can't be negative")
        guard !range.isEmpty else { return }

        // Ranges that overlap or are adjacent to `range` form one contiguous run: start..<end.
        let start = firstIndex { $0.upperBound >= range.lowerBound }
        let end = firstIndex { $0.lowerBound > range.upperBound }

        var merged = range
        if start < end {
            merged = min(range.lowerBound, ranges[start].lowerBound)..<max(range.upperBound, ranges[end - 1].upperBound)
        }
        ranges.replaceSubrange(start..<end, with: [merged])
    }

    /// Removes every byte of `range`, splitting a stored range if `range` falls inside it.
    mutating func remove(_ range: Range<Int>) {
        guard !range.isEmpty else { return }

        // Only ranges that actually overlap `range`; adjacent ones are untouched.
        let start = firstIndex { $0.upperBound > range.lowerBound }
        let end = firstIndex { $0.lowerBound >= range.upperBound }
        guard start < end else { return }

        // What survives on either side of `range`; empty when `range` covers that edge.
        let first = ranges[start]
        let last = ranges[end - 1]
        let left = first.lowerBound..<max(first.lowerBound, range.lowerBound)
        let right = min(last.upperBound, range.upperBound)..<last.upperBound
        ranges.replaceSubrange(start..<end, with: [left, right].filter { !$0.isEmpty })
    }

    /// The parts of `range` that are in the set, in order.
    func present(in range: Range<Int>) -> [Range<Int>] {
        guard !range.isEmpty else { return [] }

        var result: [Range<Int>] = []
        for stored in ranges[firstIndex { $0.upperBound > range.lowerBound }...] {
            guard stored.lowerBound < range.upperBound else { break }
            result.append(stored.clamped(to: range))
        }
        return result
    }

    /// The parts of `range` that are not in the set, in order. These are what still need downloading.
    func missing(in range: Range<Int>) -> [Range<Int>] {
        guard !range.isEmpty else { return [] }

        var result: [Range<Int>] = []
        var cursor = range.lowerBound
        for stored in present(in: range) {
            if stored.lowerBound > cursor {
                result.append(cursor..<stored.lowerBound)
            }
            cursor = stored.upperBound
        }
        if cursor < range.upperBound {
            result.append(cursor..<range.upperBound)
        }
        return result
    }

    /// Binary search for the first index whose range satisfies `predicate`.
    ///
    /// `predicate` must be false for some prefix of `ranges` and true for the rest,
    /// which holds for comparisons against either bound because `ranges` is sorted.
    private func firstIndex(where predicate: (Range<Int>) -> Bool) -> Int {
        var low = ranges.startIndex
        var high = ranges.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if predicate(ranges[mid]) {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low
    }
}

extension ByteRangeSet: ExpressibleByArrayLiteral {
    init(arrayLiteral ranges: Range<Int>...) {
        self.init(ranges)
    }
}

extension ByteRangeSet: Codable {
    init(from decoder: any Decoder) throws {
        let ranges = try decoder.singleValueContainer().decode([Range<Int>].self)
        if ranges.contains(where: { $0.lowerBound < 0 }) {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Negative byte offset in \(ranges)")
            )
        }
        // Re-inserting restores the invariants even if the stored list was edited or reordered.
        self.init(ranges)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(ranges)
    }
}
