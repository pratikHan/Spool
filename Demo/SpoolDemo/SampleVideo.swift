import Foundation

/// A short clip in the feed.
///
/// The clips are from the Blender Foundation's open movies (Big Buck Bunny, Sintel; CC BY 3.0),
/// hosted by test-videos.co.uk and the W3C, plus a CC0 clip from MDN.
struct SampleVideo: Identifiable, Hashable {
    let id: Int
    let title: String
    let url: URL

    static let all: [SampleVideo] = [
        clip("Big Buck Bunny", 720, size: "5MB"),
        clip("Jellyfish", 720, size: "5MB"),
        clip("Sintel", 720, size: "5MB"),
        ("Flower", "https://interactive-examples.mdn.mozilla.net/media/cc0-videos/flower.mp4"),
        clip("Big Buck Bunny", 1080, size: "10MB"),
        clip("Jellyfish", 1080, size: "10MB"),
        ("Sintel trailer", "https://media.w3.org/2010/05/sintel/trailer.mp4"),
        ("Big Buck Bunny trailer", "https://media.w3.org/2010/05/bunny/trailer.mp4"),
        clip("Sintel", 1080, size: "10MB"),
        clip("Jellyfish", 360, size: "1MB"),
    ].enumerated().compactMap { index, video in
        URL(string: video.url).map { SampleVideo(id: index, title: video.title, url: $0) }
    }

    /// A 10-second clip from test-videos.co.uk.
    private static func clip(_ name: String, _ height: Int, size: String) -> (title: String, url: String) {
        let file = name.replacingOccurrences(of: " ", with: "_")
        let folder = file.replacingOccurrences(of: "_", with: "").lowercased()
        return (
            "\(name) · \(height)p",
            "https://test-videos.co.uk/vids/\(folder)/mp4/h264/\(height)/\(file)_\(height)_10s_\(size).mp4"
        )
    }
}
