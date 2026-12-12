# How It Works

The path a byte takes from the network to the player, and how the cache stays correct.

## Intercepting the player's requests

`AVURLAsset` only consults its `AVAssetResourceLoader` delegate for URLs it can't load itself. Spool
gives the asset a private scheme (`https` → `spool-https`), so AVFoundation hands every request for
the video to Spool. Spool turns the URL back into `https` for the network.

AVFoundation asks two kinds of questions:

- **Content information:** the length, the type, and whether byte ranges are supported. Spool answers
  from the cache entry's metadata. For a new video it learns them with one request for the first two
  bytes (`Range: bytes=0-1`), and keeps those two bytes, which are usually the first thing the player
  reads.
- **Data:** a byte range. Spool serves the cached parts from disk and downloads only the gaps with
  HTTP `Range` requests.

## One file per video

Each video is a directory holding:

- `data`, a sparse file sized to the full video. Bytes are written at their real offsets, and gaps take
  no disk space (APFS). Exporting a complete video is just a copy of this file.
- `index.json`, with the length, type, validators (`ETag`, `Last-Modified`), access time and the
  byte ranges that are on disk.

A range is added to the index only after its bytes are flushed to disk, so after a crash the index can
miss bytes (they're downloaded again) but never claims bytes that aren't there.

## Downloading while playing

Each cache entry has one loader that every player and prefetch of that video shares. Network bytes are
written to the entry, and readers read from the entry, so one download feeds every reader waiting on
it, and bytes reach the player as soon as they're written. A seek starts a download at the new position
and cancels downloads no reader needs any more.

## Keeping it correct

- **Changed videos:** downloads send `If-Range`, and every response's validators and length are
  checked against the entry. A different version fails the player's request instead of being mixed into
  the old file, and the entry is rebuilt for the next play.
- **Deleting safely:** eviction never removes a video that's in use. A video removed while it plays
  keeps playing from its open file, and its entry can no longer write to the directory, so it can't
  overwrite a new entry created there.
- **Memory:** data flows in chunks of at most 256 KB, pulled by the player, never whole videos.

## Known limitations

- HLS and DASH aren't cached.
- AirPlay video to an Apple TV may not work with custom-scheme assets, since the receiver can't reach
  the app's resource loader.
- A paused item downloads the rest of its video (see <doc:VideoFeeds>).
- One process per cache directory.
