# Getting Started

Play a video through the cache, configure the cache, and check what it holds.

## Play through the cache

Ask Spool for the player item instead of creating it from the URL:

```swift
import AVKit
import Spool

let player = AVPlayer(playerItem: Spool.shared.playerItem(for: videoURL))
player.play()
```

The first play streams from the network and writes the bytes to disk as they arrive. The next play of
the same URL reads from disk and starts without waiting for the network, even offline.

Only `http` and `https` URLs are cached. Anything else, such as a local file URL, gets a plain asset, so
you can pass every URL through Spool.

## Configure the cache

``Spool/shared`` uses the defaults: up to 500 MB in `Library/Caches/Spool`, and videos not played for a
week are evicted. For other limits, create your own instance and keep it for the life of the app:

```swift
let spool = Spool(configuration: .init(
    cacheKey: { url in                         // signed CDN URLs: ignore the token
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        return components?.string ?? url.absoluteString
    },
    maxDiskSize: 1024 * 1024 * 1024,           // 1 GB
    maxAge: 30 * 24 * 60 * 60                  // 30 days
))
```

The cache key decides which URLs share a cache entry. It's the full URL by default. Strip only the parts
that don't change the video, such as an expiring token.

> Important: Use one `Spool` per cache directory. Two instances writing to the same directory don't
> coordinate with each other.

## Check and manage what's cached

```swift
switch await spool.cacheStatus(for: videoURL) {
case .notCached: …
case .partial(let fraction): …   // e.g. 0.42
case .complete: …
}

try await spool.pin(videoURL)                 // never evicted, e.g. "save for offline"
let file = try await spool.exportCompleteFile(for: videoURL)   // a plain file you own
await spool.remove(videoURL)
```

## Stay up to date

If a video changes on the server, Spool notices when it next downloads part of it (the `ETag` or
`Last-Modified` no longer matches), throws the old copy away and downloads the new one. A fully cached
video never touches the network, so to catch changes to those too, set
``Spool/Configuration/revalidationInterval``. Spool then checks old entries with one tiny request when
they're played, and keeps playing the cached copy if that check fails, for example offline.

## See what's happening

``Spool/stats`` and ``Spool/stats(for:)-(AVPlayerItem)`` report bytes served from the cache and from
the network, the hit ratio, and the download speed. To log what Spool does, set
``Spool/Configuration/logLevel``. Messages go to the unified logging system (subsystem "Spool") unless
you pass your own ``Spool/Configuration/logHandler``. URLs are logged without their query strings, so
tokens in signed URLs stay out of logs.
