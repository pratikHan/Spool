import Spool
import SwiftUI

/// A full-screen, vertically paging feed, like short-video apps.
struct FeedView: View {
    @Bindable var feed: FeedModel

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(feed.videos) { video in
                    VideoCell(video: video, feed: feed)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(video.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $feed.currentID)
        .scrollIndicators(.hidden)
        .ignoresSafeArea()
        .background(.black)
        .overlay(alignment: .top) {
            TotalsBar(feed: feed)
        }
        .onChange(of: feed.currentID) {
            feed.update()
        }
    }
}

struct VideoCell: View {
    let video: SampleVideo
    let feed: FeedModel

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            if let playback = feed.playbacks[video.id] {
                PlayerView(player: playback.player)
            }
            CacheOverlay(video: video, feed: feed)
                .padding(.bottom, 48)
        }
    }
}

/// The cache status and stats of one video, refreshed twice a second.
struct CacheOverlay: View {
    let video: SampleVideo
    let feed: FeedModel

    @State private var status = CacheStatus.notCached
    @State private var stats: CacheStats?
    @State private var isPinned = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(video.title).font(.headline)
                Spacer()
                Button {
                    Task { await togglePin() }
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                }
                .accessibilityLabel(isPinned ? "Unpin" : "Pin for offline")
            }
            StatusRow(status: status)
            if let stats, stats.bytesServed > 0 {
                Text(stats.summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal)
        .task(id: video.id) {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func refresh() async {
        status = await feed.spool.cacheStatus(for: video.url)
        isPinned = await feed.spool.isPinned(video.url)
        stats = feed.playbacks[video.id].flatMap { feed.spool.stats(for: $0.asset) }
    }

    private func togglePin() async {
        if isPinned {
            try? await feed.spool.unpin(video.url)
        } else {
            try? await feed.spool.pin(video.url)
        }
        await refresh()
    }
}

struct StatusRow: View {
    let status: CacheStatus

    var body: some View {
        switch status {
        case .notCached:
            Label("Not cached", systemImage: "icloud")
        case .partial(let fraction):
            HStack {
                Label("Partly cached", systemImage: "arrow.down.circle")
                ProgressView(value: fraction)
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
            }
        case .complete:
            Label("Cached", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        }
    }
}

/// Totals for the whole feed, and a button to clear the cache.
struct TotalsBar: View {
    let feed: FeedModel
    @State private var stats = CacheStats()

    var body: some View {
        HStack {
            Text(stats.bytesServed > 0 ? stats.summary : "Scroll to play")
                .font(.caption.monospacedDigit())
            Spacer()
            Button("Clear cache", systemImage: "trash") {
                Task { await feed.clearCache() }
            }
            .labelStyle(.iconOnly)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal)
        .task {
            while !Task.isCancelled {
                stats = feed.spool.stats
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}

extension CacheStats {
    var summary: String {
        let hit = hitRatio.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "–"
        return "disk \(bytesFromCache.bytes) · network \(bytesFromNetwork.bytes) · hit \(hit) · "
            + "\(Int(downloadSpeed).bytes)/s"
    }
}

extension Int {
    var bytes: String { Int64(self).formatted(.byteCount(style: .file, spellsOutZero: false)) }
}
