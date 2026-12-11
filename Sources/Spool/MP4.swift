import Foundation

/// Just enough MP4 structure to decide what a prefetch should download.
///
/// An MP4 is a sequence of boxes, each starting with a 4-byte big-endian size and a 4-byte type.
/// Playback can't start without the `moov` box (the index of every sample). In fast-start files it
/// comes before the media data (`mdat`); otherwise it's at the end, and prefetching the start of the
/// file isn't enough.
enum MP4 {
    /// Where the boxes after `mdat` begin when `moov` wasn't found before it, so the rest of the file
    /// (normally just `moov`) should be prefetched too. Nil for fast-start files and unknown layouts.
    ///
    /// Only box headers are read, so `head` needs to reach `mdat`'s header, not its end: box sizes
    /// say where the next box starts even when that's far beyond `head`.
    static func trailingBoxesOffset(head: Data, contentLength: Int) -> Int? {
        let bytes = [UInt8](head)
        var offset = 0
        while offset + 8 <= bytes.count {
            var size = Int(bigEndian(bytes, at: offset, count: 4))
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)

            if size == 1 {
                // A 64-bit size follows the type; large `mdat` boxes use this.
                guard offset + 16 <= bytes.count else { return nil }
                let largeSize = bigEndian(bytes, at: offset + 8, count: 8)
                guard largeSize <= UInt64(Int.max) else { return nil }
                size = Int(largeSize)
            } else if size == 0 {
                // The box runs to the end of the file, so nothing follows it.
                size = contentLength - offset
            }
            guard size >= 8 else { return nil }

            switch type {
            case "moov":
                return nil
            case "mdat":
                let next = offset + size
                return next < contentLength ? next : nil
            default:
                offset += size
            }
        }
        return nil
    }

    private static func bigEndian(_ bytes: [UInt8], at offset: Int, count: Int) -> UInt64 {
        bytes[offset..<(offset + count)].reduce(0) { $0 << 8 | UInt64($1) }
    }
}
