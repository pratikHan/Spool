# ``Spool``

Cache progressive video to disk while it plays with `AVPlayer`.

## Overview

`AVPlayer` streams an MP4 straight from an HTTPS URL but keeps nothing: replay the video, scroll back
up a feed or relaunch the app, and it downloads the same bytes again. Spool sits between the player and
the network. Bytes are written to disk as they arrive, later playback reads them from disk, and only
the parts that are missing are downloaded, so seeking works anywhere even when a video is only partly
cached.

```swift
import Spool

let item = Spool.shared.playerItem(for: videoURL)
player.replaceCurrentItem(with: item)
```

Spool works with anything that plays an `AVPlayerItem` or `AVAsset`: `AVPlayer`, `AVQueuePlayer`,
`AVPlayerLooper`, `AVPlayerViewController` and SwiftUI's `VideoPlayer`.

It caches progressive files (MP4, MOV, M4V and similar) served over HTTP(S). HLS and DASH streams aren't
cached; for offline HLS, use `AVAssetDownloadURLSession`.

## Topics

### Essentials

- <doc:GettingStarted>
- ``Spool/Spool``
- ``Spool/playerItem(for:)``
- ``Spool/asset(for:)``

### Feeds

- <doc:VideoFeeds>
- ``Spool/prefetch(_:bytes:)``
- ``Spool/cancelPrefetch(_:)``
- ``Spool/PrefetchConfiguration``

### Managing the Cache

- ``Spool/cacheStatus(for:)``
- ``CacheStatus``
- ``Spool/pin(_:)``
- ``Spool/unpin(_:)``
- ``Spool/isPinned(_:)``
- ``Spool/remove(_:)``
- ``Spool/removeAll()``
- ``Spool/exportCompleteFile(for:to:)``
- ``SpoolError``

### Configuration

- ``Spool/Configuration``
- ``Spool/shared``
- ``Spool/defaultDirectory``

### Observing

- ``Spool/stats``
- ``Spool/stats(for:)-(AVPlayerItem)``
- ``Spool/stats(for:)-(AVAsset)``
- ``CacheStats``
- ``LogLevel``
- ``Spool/systemLogHandler``

### Internals

- <doc:HowItWorks>
