# Spool

[![CI](https://github.com/pratikHan/Spool/actions/workflows/ci.yml/badge.svg)](https://github.com/pratikHan/Spool/actions/workflows/ci.yml)

Cache progressive video to disk while it plays with `AVPlayer`.

`AVPlayer` streams an MP4 straight from a URL but keeps nothing. Replay a video, scroll back up a feed or
relaunch the app, and it downloads the same bytes again. With Spool, bytes are written to disk as they
play, replays come from disk (offline too), and only the parts still missing are downloaded. Seeking
works anywhere, even in a partly cached video.

- One line to adopt: `spool.playerItem(for: url)`
- Partial caching: watched parts are kept even if the video isn't finished
- Prefetching for feeds: the next videos start instantly
- Size and age limits, LRU eviction, pinning, export of complete files
- Detects when a video changes on the server and downloads it again
- Stats (cache vs network bytes, hit ratio, speed) and optional logging
- Swift 6, actors throughout, no dependencies

## Quick start

Add the package in Xcode (**File › Add Package Dependencies…**) or in `Package.swift`:

```swift
.package(url: "https://github.com/pratikHan/Spool.git", from: "0.1.0")
```

Then play through the cache:

```swift
import AVKit
import Spool

let player = AVPlayer(playerItem: Spool.shared.playerItem(for: videoURL))
player.play()
```

That's it. The first play streams from the network while it's cached; later plays start from disk.

## Feeds

Prefetch the start of the next few videos and cancel when the user scrolls away:

```swift
for url in nextThreeVideos { spool.prefetch(url, bytes: 1024 * 1024) }
spool.cancelPrefetch(videoScrolledPast)
```

Prefetches run at low priority, a few at a time, skip Low Data Mode by default, and land in the same
cache that playback reads from.

> **Give only the visible video a player item.** AVFoundation asks a resource loader for the rest of
> the file even for a *paused* item, and doesn't cancel when its buffer is full, so a preloaded
> neighbour would download its whole video. A 1 MB prefetch gives the same instant start for a
> fraction of the data. Releasing an item stops its downloads.

## Managing the cache

```swift
let spool = Spool(configuration: .init(
    cacheKey: { $0.removingQuery() },      // e.g. signed CDN URLs (default: the full URL)
    maxDiskSize: 1024 * 1024 * 1024,       // default 500 MB
    maxAge: 30 * 24 * 60 * 60,             // default 7 days since last played
    revalidationInterval: 24 * 60 * 60     // check old entries with the server (default: off)
))

await spool.cacheStatus(for: url)          // .notCached, .partial(0.42) or .complete
try await spool.pin(url)                   // never evicted, e.g. "save for offline"
let file = try await spool.exportCompleteFile(for: url)
await spool.remove(url)
await spool.removeAll()
```

`removingQuery()` stands for your own function. Strip only what doesn't change the video, such as an
expiring token.

Videos that are playing are never evicted, and removing one while it plays is safe: it keeps playing
from its open file.

## Stats and logging

```swift
spool.stats                       // all items: bytesFromCache, bytesFromNetwork, hitRatio, downloadSpeed
spool.stats(for: playerItem)      // one item

Spool(configuration: .init(logLevel: .info))   // off by default; goes to os.Logger, subsystem "Spool"
```

URLs are logged without their query strings, so tokens in signed URLs stay out of logs.

## How it works

```mermaid
flowchart LR
    Player["AVPlayer"] -- "spool-https://…" --> Delegate["Resource loader delegate"]
    Delegate -- "byte range" --> Loader["Range loader<br/>(one per video, shared)"]
    Loader -- "cached bytes" --> Entry[("Cache entry<br/>sparse file + range index")]
    Loader -- "missing bytes<br/>HTTP Range" --> Server[("Server")]
    Server -- "written as they arrive" --> Entry
    Entry -- "chunks ≤ 256 KB" --> Delegate
```

1. Spool gives the asset a private URL scheme, so AVFoundation sends every request for the video to
   Spool's `AVAssetResourceLoaderDelegate` instead of the network.
2. Each request is a byte range. Cached parts are read from disk, and missing parts are downloaded with
   HTTP `Range` requests. Bytes are written to disk and passed to the player as they arrive.
3. Each video is one sparse file (gaps take no space) plus an index of the ranges on disk. A range is
   recorded only after its bytes are flushed, so a crash can lose cached bytes but never corrupt a
   video.
4. Players and prefetches of the same video share one loader and one download.
5. Every response is checked against the cached version (`ETag`, `Last-Modified`, length). A changed
   video is never mixed with the old one; it's downloaded again.

The [documentation](Sources/Spool/Spool.docc) covers getting started, feeds, and the internals.

## Performance

Time from creating a player to its first frame, median (min–max) of 9 runs:

| Video | Plain `AVPlayer` | Spool, not cached | Spool, cached |
|---|---|---|---|
| [Jellyfish, 720p, 5.2 MB](https://test-videos.co.uk/vids/jellyfish/mp4/h264/720/Jellyfish_720_10s_5MB.mp4) | 2053 ms (1787–4104) | 2006 ms (752–2375) | **11 ms** (9–15) |
| [Sintel trailer, 4.4 MB](https://media.w3.org/2010/05/sintel/trailer.mp4) | 458 ms (405–639) | 468 ms (414–682) | **128 ms** (124–129) |

- **Not cached:** Spool adds no noticeable startup time over plain `AVPlayer`.
- **Cached:** the video starts from disk with no network request.

Method: macOS 26.6 on an M5 Pro Mac over a home connection, with the three cases interleaved. Every run
requests a unique URL (an ignored query parameter) so that AVFoundation can't reuse data from an earlier
run. That also defeats the first host's CDN cache, which is why both network columns are slow for that
video; the comparison between them is what matters. Run it yourself:

```sh
SPOOL_BENCHMARK=1 swift test --filter Benchmarks
SPOOL_BENCHMARK=1 SPOOL_BENCHMARK_URL=https://your.cdn/video.mp4 swift test --filter Benchmarks
```

## Demo app

`Demo/SpoolDemo.xcodeproj` is a vertical video feed (iOS 17+) with prefetching and looping. Each video
has an overlay showing how much is cached, bytes from disk vs network, hit ratio and speed, with
buttons to pin a video and clear the cache. Open the project and run it.

## Requirements

- iOS 15+, tvOS 15+, macOS 12+, visionOS 1+
- Swift 6 (Xcode 16+)

## Limitations

- Progressive files only (MP4, MOV, M4V…). HLS and DASH aren't cached; for offline HLS use
  `AVAssetDownloadURLSession`.
- AirPlay video to an Apple TV may not work with custom-scheme assets, since the receiver can't reach
  the app's resource loader.
- A paused item downloads the rest of its video (see [Feeds](#feeds)).
- One `Spool` instance per cache directory.

## Development

```sh
swift test                                                                         # tests (macOS)
swift format lint --strict --recursive Package.swift Sources Tests Demo/SpoolDemo  # lint
./Scripts/generate-fixtures.sh                                                     # test videos (needs ffmpeg)
```

The tests include an in-process HTTP mock (ranges, `200`-only servers, slow and dropped connections),
byte-for-byte fuzz tests against random seeks, crash-safety checks, and real `AVPlayer` playback.

## License

MIT
