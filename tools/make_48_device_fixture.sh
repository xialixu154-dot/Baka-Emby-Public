#!/usr/bin/env bash
# Deterministic 10 s input for the Android download/export/replay acceptance test.
set -euo pipefail
out=${1:?Output MKV path required}
dir=$(mktemp -d)
trap 'unlink "$dir/cues.srt"; rmdir "$dir"' EXIT
cat > "$dir/cues.srt" <<'CUES'
1
00:00:00,500 --> 00:00:01,500
第一段 0.5 s

2
00:00:04,250 --> 00:00:05,250
中段 4.25 s

3
00:00:08,500 --> 00:00:09,750
末段 8.5 s
CUES
# The marker moves 6 px/frame. The square on the right flashes on each beep.
ffmpeg -hide_banner -nostdin -loglevel error -n \
  -f lavfi -i "testsrc2=s=1920x1080:r=24:d=10" \
  -f lavfi -i "color=white:s=96x96:r=24:d=10" \
  -f lavfi -i "aevalsrc=if(lt(mod(t\\,1)\\,0.08333333)\\,0.35*sin(2*PI*880*t)\\,0):s=48000:d=10" \
  -i "$dir/cues.srt" -filter_complex \
  "[0:v]drawbox=x=0:y=0:w=iw:h=128:c=black:t=fill,drawbox=x=1760:y=16:w=96:h=96:c=white:t=fill:enable='lt(mod(t,1),0.08)'[base];[base][1:v]overlay=x='96+round(144*t)':y=16:eval=frame[v]" \
  -map '[v]' -map 2:a -map 3:s -c:v libx264 -threads 2 -preset veryfast -crf 17 \
  -pix_fmt yuv420p -c:a pcm_s16le -c:s srt -metadata:s:s:0 language=zho "$out"
sha256sum "$out"
