#!/usr/bin/env bash
set -eu
: "${ANVIL_SRC:?set pinned ANVIL checkout}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 tools/anvil/prepare.py "$ANVIL_SRC" "$work"
# Use the real Java callback bridge with the desktop JVM.
cat > "$work/bridge.c" <<'SRC'
#include <jni.h>
#define main unused_test_main
#include "offline.c"
#include "android_sink.h"
SRC
cc -O2 -pthread -fPIC -shared -I"$work" -Itools/anvil -I"$JNI_HEADERS" \
   -I"$JNI_HEADERS/linux" "$work/bridge.c" -o "$work/libtest.so" \
   $(pkg-config --cflags --libs libavformat libavcodec libavutil vulkan) -lm
kotlinc tools/anvil/JniSmoke.kt -d "$work/classes"
ffmpeg -v error -f lavfi -i testsrc2=size=1920x1080:rate=30:duration=0.4 \
    -c:v libx264 -preset ultrafast -colorspace bt709 "$work/in.mkv"
java -Xcheck:jni -cp "$work/classes:$KOTLIN_STDLIB" ani.baka.JniSmokeKt "$work/libtest.so" "$work/in.mkv"
