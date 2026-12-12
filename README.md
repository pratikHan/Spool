# Spool

[![CI](https://github.com/pratikHan/Spool/actions/workflows/ci.yml/badge.svg)](https://github.com/pratikHan/Spool/actions/workflows/ci.yml)

A Swift package that caches progressive video to disk while it plays with `AVPlayer`.

> 🚧 **Work in progress** — not ready for production use yet.

The first time a video plays, it streams from the network. Played bytes are written to disk, and later playback is served from that cache. Seeking works at any point, even when a video is only partly cached.

## Planned features

- One-line integration that returns an `AVPlayerItem`
- Handles `AVAssetResourceLoaderDelegate` for you: byte ranges, content info, seek and cancellation
- Partial (sparse) caching, so watched segments are saved even if the video isn't finished
- Prefetches the first bytes of upcoming videos so feeds start instantly
- LRU eviction, size and age limits, pinning, and export of fully cached files
- Detects when a video changes on the server and downloads it again
- Configurable cache keys for signed CDN URLs
- Stats (bytes from cache vs network, hit ratio, download speed) and an optional logging hook
- Swift 6 concurrency, zero dependencies

## Requirements

- iOS 15+, tvOS 15+, macOS 12+, visionOS 1+
- Swift 6

## Installation

Coming soon (Swift Package Manager).

## Development

```sh
swift test                                                         # run tests on macOS
swift format lint --strict --recursive Package.swift Sources Tests  # lint
swift format --in-place --recursive Package.swift Sources Tests     # auto-format
./Scripts/generate-fixtures.sh                                     # regenerate test videos (needs ffmpeg)
```

## License

MIT
