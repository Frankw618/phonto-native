#!/usr/bin/env bash
# Synthetic 64x64, 12-frame sources for the compressed-track diagnostic tests.
# Regeneration only; the test suite reads the checked-in files without ffmpeg.
set -Eeuo pipefail
command -v ffmpeg >/dev/null || { echo 'ffmpeg is required for regeneration only' >&2; exit 1; }
media_dir="$(cd "$(dirname "$0")" && pwd)"
for depth in 8 10; do
  format=yuv420p
  [[ "$depth" == 8 ]] || format=yuv420p10le
  ffmpeg -hide_banner -loglevel error -nostdin -y \
    -f lavfi -i 'testsrc2=size=64x64:rate=12:duration=1' -an \
    -c:v libx265 -pix_fmt "$format" -tag:v hvc1 \
    -x265-params 'log-level=error:pools=none:frame-threads=1:bframes=0' \
    -movflags +faststart "$media_dir/diagnostic-main${depth}.mp4"
  ffmpeg -hide_banner -loglevel error -nostdin -y \
    -i "$media_dir/diagnostic-main${depth}.mp4" \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1' \
    -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -b:a 32k \
    -movflags +faststart "$media_dir/diagnostic-main${depth}-audio.mp4"
done
ffmpeg -hide_banner -loglevel error -nostdin -y \
  -i "$media_dir/diagnostic-main10-audio.mp4" -map 0 -c copy \
  -movflags +frag_keyframe+empty_moov+default_base_moof \
  "$media_dir/diagnostic-main10-fragmented.mp4"
