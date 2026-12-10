import Foundation
import Testing

@testable import Spool

struct ByteRangeSetTests {
    // MARK: insert

    @Test(
        arguments: [
            // (existing, inserted, expected)
            ([], 0..<10, [0..<10]),
            ([0..<10], 0..<0, [0..<10]),  // empty is ignored
            ([0..<10], 20..<30, [0..<10, 20..<30]),  // disjoint, after
            ([20..<30], 0..<10, [0..<10, 20..<30]),  // disjoint, before
            ([0..<10], 10..<20, [0..<20]),  // adjacent after
            ([10..<20], 0..<10, [0..<20]),  // adjacent before
            ([0..<10], 5..<15, [0..<15]),  // overlap
            ([0..<10], 2..<8, [0..<10]),  // already contained
            ([2..<8], 0..<10, [0..<10]),  // swallows existing
            ([0..<10, 20..<30, 40..<50], 5..<45, [0..<50]),  // bridges several
            ([0..<10, 20..<30, 40..<50], 10..<20, [0..<30, 40..<50]),  // fills a gap exactly
            ([0..<10, 40..<50], 20..<30, [0..<10, 20..<30, 40..<50]),  // lands in a gap
        ] as [([Range<Int>], Range<Int>, [Range<Int>])]
    )
    func insert(existing: [Range<Int>], inserted: Range<Int>, expected: [Range<Int>]) {
        var set = ByteRangeSet(existing)
        set.insert(inserted)
        #expect(set.ranges == expected)
    }

    @Test func initializerNormalizesUnsortedOverlappingInput() {
        let set: ByteRangeSet = [40..<50, 0..<10, 5..<20, 20..<25, 30..<30]
        #expect(set.ranges == [0..<25, 40..<50])
    }

    // MARK: remove

    @Test(
        arguments: [
            // (existing, removed, expected)
            ([0..<10], 0..<0, [0..<10]),  // empty is ignored
            ([0..<10], 20..<30, [0..<10]),  // disjoint
            ([0..<10], 10..<20, [0..<10]),  // adjacent, untouched
            ([0..<10], 3..<7, [0..<3, 7..<10]),  // splits
            ([0..<10], 0..<5, [5..<10]),  // trims the start
            ([0..<10], 5..<10, [0..<5]),  // trims the end
            ([0..<10], 0..<10, []),  // exact
            ([5..<10], 0..<20, []),  // covers it
            ([0..<10, 20..<30, 40..<50], 5..<45, [0..<5, 45..<50]),  // spans several
            ([0..<10, 20..<30, 40..<50], 15..<35, [0..<10, 40..<50]),  // removes a whole middle range
        ] as [([Range<Int>], Range<Int>, [Range<Int>])]
    )
    func remove(existing: [Range<Int>], removed: Range<Int>, expected: [Range<Int>]) {
        var set = ByteRangeSet(existing)
        set.remove(removed)
        #expect(set.ranges == expected)
    }

    // MARK: queries

    @Test func containsOffset() {
        let set: ByteRangeSet = [10..<20, 30..<40]
        #expect(!set.contains(9))
        #expect(set.contains(10))
        #expect(set.contains(19))
        #expect(!set.contains(20))
        #expect(!set.contains(25))
        #expect(set.contains(30))
        #expect(!set.contains(40))
        #expect(!ByteRangeSet().contains(0))
    }

    @Test func containsRange() {
        let set: ByteRangeSet = [10..<20, 30..<40]
        #expect(set.contains(10..<20))
        #expect(set.contains(12..<18))
        #expect(set.contains(5..<5))  // empty
        #expect(!set.contains(5..<15))
        #expect(!set.contains(15..<25))
        #expect(!set.contains(10..<40))  // spans a gap
        #expect(!ByteRangeSet().contains(0..<1))
    }

    @Test func presentAndMissing() {
        // The "partly cached request" example from the study guide.
        let set: ByteRangeSet = [0..<20, 40..<70]
        #expect(set.present(in: 10..<90) == [10..<20, 40..<70])
        #expect(set.missing(in: 10..<90) == [20..<40, 70..<90])

        #expect(set.present(in: 20..<40) == [])
        #expect(set.missing(in: 20..<40) == [20..<40])
        #expect(set.present(in: 45..<50) == [45..<50])
        #expect(set.missing(in: 45..<50) == [])
        #expect(set.missing(in: 5..<5) == [])
        #expect(ByteRangeSet().missing(in: 0..<100) == [0..<100])
    }

    @Test func countAndEquality() {
        let set: ByteRangeSet = [0..<10, 20..<25]
        #expect(set.count == 15)
        #expect(!set.isEmpty)
        #expect(ByteRangeSet().count == 0)
        #expect(ByteRangeSet().isEmpty)

        // Same bytes, built differently, are equal because the representation is canonical.
        #expect(ByteRangeSet([0..<5, 5..<10]) == ByteRangeSet([0..<10]))
    }

    // MARK: Codable

    @Test func codableRoundTrip() throws {
        let set: ByteRangeSet = [0..<10, 20..<30]
        let decoded = try JSONDecoder().decode(ByteRangeSet.self, from: JSONEncoder().encode(set))
        #expect(decoded == set)
    }

    @Test func decodingNormalizesRanges() throws {
        let json = Data("[[20,30],[0,10],[10,15]]".utf8)
        #expect(try JSONDecoder().decode(ByteRangeSet.self, from: json).ranges == [0..<15, 20..<30])
    }

    @Test func decodingRejectsNegativeOffsets() {
        let json = Data("[[-5,10]]".utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ByteRangeSet.self, from: json)
        }
    }

    // MARK: Fuzz

    /// Applies random inserts and removes, and after each one compares every query
    /// against a brute-force model that tracks each byte individually.
    @Test(arguments: 0..<200)
    func matchesBruteForceModel(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        let size = 64
        var set = ByteRangeSet()
        var model = [Bool](repeating: false, count: size)

        for _ in 0..<100 {
            let range = random.range(in: size)
            if random.next() % 3 == 0 {
                set.remove(range)
                model.replaceSubrange(range, with: repeatElement(false, count: range.count))
            } else {
                set.insert(range)
                model.replaceSubrange(range, with: repeatElement(true, count: range.count))
            }

            #expect(isCanonical(set.ranges), "seed \(seed): \(set.ranges)")
            #expect(set.count == model.filter { $0 }.count, "seed \(seed)")
            for offset in 0..<size {
                #expect(set.contains(offset) == model[offset], "seed \(seed), offset \(offset)")
            }

            let query = random.range(in: size)
            #expect(set.contains(query) == model[query].allSatisfy { $0 }, "seed \(seed), query \(query)")
            #expect(set.present(in: query) == runs(of: true, in: model, within: query), "seed \(seed)")
            #expect(set.missing(in: query) == runs(of: false, in: model, within: query), "seed \(seed)")
        }
    }
}

// MARK: - Helpers

/// Sorted, non-empty, and with a gap between neighbours (so neither overlapping nor adjacent).
private func isCanonical(_ ranges: [Range<Int>]) -> Bool {
    ranges.allSatisfy { !$0.isEmpty && $0.lowerBound >= 0 }
        && zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound < $1.lowerBound }
}

/// Maximal runs of `value` in `model[range]`, as ranges.
private func runs(of value: Bool, in model: [Bool], within range: Range<Int>) -> [Range<Int>] {
    var result: [Range<Int>] = []
    var runStart: Int?
    for offset in range {
        if model[offset] == value {
            runStart = runStart ?? offset
        } else if let start = runStart {
            result.append(start..<offset)
            runStart = nil
        }
    }
    if let start = runStart {
        result.append(start..<range.upperBound)
    }
    return result
}

/// Small deterministic generator, so a failing seed reproduces exactly.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A random range inside `0..<size`, sometimes empty.
    mutating func range(in size: Int) -> Range<Int> {
        let a = Int.random(in: 0...size, using: &self)
        let b = Int.random(in: 0...size, using: &self)
        return min(a, b)..<max(a, b)
    }
}
