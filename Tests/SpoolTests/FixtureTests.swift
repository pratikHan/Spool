import AVFoundation
import Foundation
import Testing

/// Sanity checks for the bundled test videos, so later tests can rely on them.
struct FixtureTests {
    @Test(arguments: ["faststart", "moov-at-end"])
    func fixtureIsPlayable(name: String) async throws {
        let asset = AVURLAsset(url: try fixtureURL(name))
        let (isPlayable, duration) = try await asset.load(.isPlayable, .duration)

        #expect(isPlayable)
        #expect(abs(duration.seconds - 10) < 0.1)
    }

    @Test(arguments: [("faststart", true), ("moov-at-end", false)])
    func moovAtomPlacement(name: String, moovBeforeData: Bool) throws {
        let atoms = try topLevelAtoms(in: Data(contentsOf: fixtureURL(name)))
        let moov = try #require(atoms.firstIndex(of: "moov"))
        let mdat = try #require(atoms.firstIndex(of: "mdat"))

        #expect((moov < mdat) == moovBeforeData)
    }
}

private func fixtureURL(_ name: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: "mp4", subdirectory: "Fixtures"))
}

/// Reads the four-character types of the top-level boxes in an MP4 file.
private func topLevelAtoms(in data: Data) throws -> [String] {
    var atoms: [String] = []
    var offset = 0
    while offset + 8 <= data.count {
        let size = data[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
        atoms.append(String(decoding: data[offset + 4..<offset + 8], as: UTF8.self))
        try #require(size >= 8, "unsupported box size \(size)")
        offset += size
    }
    return atoms
}
