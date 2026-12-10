#!/usr/bin/env bash
# Regenerates the test videos in Tests/SpoolTests/Fixtures. Requires ffmpeg.
#
#   faststart.mp4    moov atom at the start of the file (typical web video)
#   moov-at-end.mp4  moov atom at the end, so playback needs the file's tail
set -euo pipefail

cd "$(dirname "$0")/.."
out=Tests/SpoolTests/Fixtures
mkdir -p "$out"

encode() {
    ffmpeg -y -loglevel error \
        -f lavfi -i "testsrc2=size=320x240:rate=30:duration=10" \
        -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=10" \
        -c:v libx264 -profile:v main -pix_fmt yuv420p -b:v 200k -g 30 \
        -c:a aac -b:a 64k \
        -map_metadata -1 -fflags +bitexact -flags:v +bitexact -flags:a +bitexact \
        "$@"
}

encode -movflags +faststart "$out/faststart.mp4"
encode "$out/moov-at-end.mp4"

ls -l "$out"
