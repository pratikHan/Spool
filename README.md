# Spool

A Swift package that caches progressive video to disk while it plays with `AVPlayer`.

> 🚧 **Work in progress** — not ready for production use yet.

The first time a video plays, it streams from the network. Played bytes are written to disk, and later playback is served from that cache. Seeking works at any point, even when a video is only partly cached.

## Planned features

- One-line integration that returns an `AVPlayerItem`
- Handles `AVAssetResourceLoaderDelegate` for you: byte ranges, content info, seek and cancellation
- Partial (sparse) caching, so watched segments are saved even if the video isn't finished
- Prefetches the first bytes of upcoming videos so feeds start instantly
- LRU eviction, size and age limits, pinning, and export of fully cached files
- Configurable cache keys for signed CDN URLs
- Swift 6 concurrency, zero dependencies

## Installation

Coming soon (Swift Package Manager).

## License

MIT
