#!/usr/bin/env bash
set -euo pipefail
out="${1:-./subtitle-sync-fixture}"
case "${2:-short}" in
  short) seconds=4; end=03 ;;
  long) seconds=50; end=48 ;;
  *) echo "Choose short or long" >&2; exit 2 ;;
esac
mkdir -p -- "$out"
out="$(cd -- "$out" && pwd)"
cat > "$out/内嵌.srt" <<SRT
1
00:00:00,100 --> 00:00:$end,900
内嵌中文字幕
SRT
cat > "$out/外挂.srt" <<SRT
1
00:00:00,100 --> 00:00:$end,900
手机外挂字幕
SRT
# Keep the beep and white flash on integer seconds on the same time base.
ffmpeg -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i "color=c=black:s=320x180:r=30:d=$seconds" \
  -f lavfi -i "aevalsrc=if(lt(mod(t\,1)\,0.08)\,0.4*sin(2*PI*880*t)\,0):s=48000:d=$seconds" \
  -i "$out/内嵌.srt" -vf "drawbox=x=0:y=0:w=iw:h=ih:color=white:t=fill:enable='lt(mod(t,1),0.08)'" \
  -map 0:v -map 1:a -map 2:s -metadata:s:s:0 language=zho \
  -c:v libx264 -pix_fmt yuv420p -c:a pcm_s16le -c:s srt "$out/音画同步样片.mkv"
ffprobe -v error -show_entries stream=codec_type,codec_name -of compact "$out/音画同步样片.mkv"
