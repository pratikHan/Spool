# Video Feeds

Make every video in a scrolling feed start instantly without wasting data.

## Prefetch the next few videos

Download the start of the videos the user is about to reach, and stop when they scroll away:

```swift
func didScroll(to index: Int) {
    let upcoming = videos[(index + 1)...].prefix(3).map(\.url)
    for url in upcoming {
        spool.prefetch(url, bytes: 1024 * 1024)
    }
    for url in previouslyUpcoming.subtracting(upcoming) {
        spool.cancelPrefetch(url)
    }
}
```

Prefetches run in the background at low network priority, a few at a time
(``Spool/PrefetchConfiguration/maxConcurrentPrefetches``), so they don't slow down the video on screen.
They go into the same cache as playback: when the user reaches the video, its first megabyte is already
on disk and it starts at once. Cancelling keeps what was downloaded.

For MP4 files whose index (the `moov` box) is at the end of the file, Spool also fetches that end when it
fits in the byte budget, since playback can't start without it.

By default prefetching is skipped in Low Data Mode. See ``Spool/PrefetchConfiguration`` to also skip it
on cellular.

## Give only the visible video a player item

It's tempting to preload the next video in a paused player so its first frame shows while scrolling.
With Spool, don't. AVFoundation asks a resource loader for everything up to the end of the file, even
for a paused item, and doesn't cancel the request when its buffer is full. So a preloaded neighbour
downloads its whole video, whether or not the user ever watches it.

Prefetching gives the same instant start for a fraction of the data. Create the player item when a
video becomes current, and release it when the video leaves the screen. Releasing the item also stops
its downloads.

## Measure it

Show ``Spool/stats(for:)-(AVPlayerItem)`` in a debug overlay. A high
``CacheStats/hitRatio`` for videos that were prefetched means they started from disk.
