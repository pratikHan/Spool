# Changelog

Spool follows [Semantic Versioning](https://semver.org). Before 1.0, minor versions may contain
breaking changes.

## 0.1.0

First release.

- Caches progressive HTTP(S) video while it plays: `Spool.playerItem(for:)` and `asset(for:)`.
- Partial caching in one sparse file per video, with a crash-safe range index.
- Serves cached ranges from disk and downloads only missing ones, written to disk and passed to the
  player as they arrive. Seeking cancels downloads that are no longer needed.
- Players and prefetches of the same video share one download.
- Servers that ignore `Range` (`200` instead of `206`) are supported.
- Prefetching for feeds, with a concurrency limit, low priority and a Low Data Mode / cellular policy.
- Size and age limits with LRU eviction that never evicts videos in use; pinning; cache status;
  removal; export of complete files.
- Detects changed videos (`ETag`, `Last-Modified`, length) and downloads them again; optional
  revalidation of old entries.
- Per-item and overall stats, and optional logging to `os.Logger` or a custom handler.
- iOS 15+, tvOS 15+, macOS 12+, visionOS 1+. Swift 6, no dependencies.
