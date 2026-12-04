#!/bin/bash
#
# Regenerates the test clips in Tests/SwiftSrtTests/Fixtures: six seconds of
# the srt-testpattern at 320x180, 30 fps, a keyframe every second, as H.264
# in MPEG-TS. One clip has no B-frames, as a zero-latency encoder sends; the
# other has three between references, so a picture's decode order and its
# presentation order differ. The scrubbing tests read the sweeping bar back
# off the decoded picture to know which frame they are looking at.
#
#   swift build
#   Scripts/make-fixtures.sh
#
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${BIN:-$ROOT/.build/debug}
OUT="$ROOT/Tests/SwiftSrtTests/Fixtures"
WORK=$(mktemp -d)

command -v ffmpeg >/dev/null || { echo "ffmpeg not found (brew install ffmpeg)"; exit 1; }
[ -x "$BIN/srt-testpattern" ] || { echo "$BIN/srt-testpattern not found, run swift build first"; exit 1; }

"$BIN/srt-testpattern" --frames 180 --fps 30 --width 320 --height 180 > "$WORK/raw.bgra"
ffmpeg -loglevel error -y -f rawvideo -pix_fmt bgra -s 320x180 -r 30 -i "$WORK/raw.bgra" \
    -c:v libx264 -preset veryfast -tune zerolatency -g 30 -crf 30 -pix_fmt yuv420p -f mpegts "$OUT/clock-ipp.ts"
ffmpeg -loglevel error -y -f rawvideo -pix_fmt bgra -s 320x180 -r 30 -i "$WORK/raw.bgra" \
    -c:v libx264 -preset veryfast -g 30 -bf 3 -crf 30 -pix_fmt yuv420p -f mpegts "$OUT/clock-bframes.ts"
rm -rf "$WORK"
ls -la "$OUT"
