#!/usr/bin/env bash
# Software AVC replaces MediaCodec on the host. Raw frames only cross a pipe.
set -euo pipefail
: "${ANVIL_SRC:?set mpv-android-anvil checkout}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 tools/anvil/prepare.py "$ANVIL_SRC" "$work/gen"
cc -O2 -pthread -I"$work/gen" tools/anvil/offline.c -o "$work/export" \
    $(pkg-config --cflags --libs libavformat libavcodec libavutil vulkan) -lm
cc -O2 -pthread tools/anvil/queue_test.c -o "$work/queue_test" $(pkg-config --cflags --libs libavutil)
timeout 240 "$work/queue_test"
printf '1\n00:00:00,500 --> 00:00:08,800\nANVIL test\n' > "$work/test.srt"
if [[ $# = 0 ]]; then set -- 10 120; fi
for seconds in "$@"; do
  [[ "$seconds" =~ ^[1-9][0-9]*$ ]]
  dir=$(mktemp -d "$work/run.XXXXXX")
  echo "1080p30 duration=$seconds"
  ffmpeg -v error -f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=$seconds" \
    -f lavfi -i "sine=d=$seconds" -i "$work/test.srt" -map 0 -map 1 -map 2 \
    -metadata:s:a:0 language=jpn -metadata:s:s:0 language=chi -disposition:s:0 forced \
    -c:v libx264 -preset ultrafast -colorspace bt709 -g 120 -c:a pcm_s16le -c:s copy "$dir/in.mkv"
  python3 tools/anvil/stream.py "$work/export" "$dir/in.mkv" "$dir/video.mp4" "$seconds"
  dart tools/anvil/mux.dart "$dir/in.mkv" "$dir/video.mp4" "$dir/out.mkv"
  python3 tools/anvil/check.py "$dir/in.mkv" "$dir/out.mkv" "$seconds"
done
