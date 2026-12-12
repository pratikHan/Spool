import AVFoundation
import Observation
import Spool

/// Drives a vertical video feed: a looping player for the video on screen, and the next few videos
/// prefetched so they start instantly when scrolled to.
///
/// Only the current video gets a player. AVFoundation asks a resource loader for the rest of the
/// file even for a paused item, and never cancels when its buffer is full, so a preloaded neighbour
/// would download its whole video. A 1 MB prefetch gives the same instant start for a fraction of
/// the data.
@MainActor
@Observable
final class FeedModel {
    struct Playback {
        let asset: AVURLAsset
        let player: AVQueuePlayer
        /// Loops the video. Its replicas of the item share the cached asset.
        let looper: AVPlayerLooper
    }

    let videos: [SampleVideo]
    let spool: Spool
    /// The video on screen, bound to the scroll position.
    var currentID: Int?
    private(set) var playbacks: [Int: Playback] = [:]

    /// How many videos after the current one to prefetch.
    @ObservationIgnored private let prefetchAhead = 3
    @ObservationIgnored private var prefetching: Set<URL> = []

    init(videos: [SampleVideo]) {
        self.videos = videos
        spool = Spool(
            configuration: .init(
                maxDiskSize: 300 * 1024 * 1024,
                logLevel: .info
            )
        )
        currentID = videos.first?.id
        update()
    }

    /// Call when `currentID` changes.
    func update() {
        guard let currentID, let index = videos.firstIndex(where: { $0.id == currentID }) else { return }

        // A player for the current video only. Releasing the others also stops their downloads.
        for id in playbacks.keys where id != currentID {
            playbacks[id]?.player.pause()
            playbacks[id] = nil
        }
        if playbacks[currentID] == nil {
            let playback = makePlayback(for: videos[index])
            playbacks[currentID] = playback
            playback.player.play()
        }

        // Prefetch the start of the next few videos, and stop prefetching ones scrolled past.
        let ahead = Set(videos[(index + 1)..<min(videos.count, index + 1 + prefetchAhead)].map(\.url))
        for url in ahead.subtracting(prefetching) {
            spool.prefetch(url, bytes: 1024 * 1024)
        }
        for url in prefetching.subtracting(ahead) {
            spool.cancelPrefetch(url)
        }
        prefetching = ahead
    }

    func clearCache() async {
        await spool.removeAll()
    }

    private func makePlayback(for video: SampleVideo) -> Playback {
        let asset = spool.asset(for: video.url)
        let player = AVQueuePlayer()
        player.isMuted = true
        let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
        return Playback(asset: asset, player: player, looper: looper)
    }
}
