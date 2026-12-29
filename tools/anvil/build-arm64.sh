#!/usr/bin/env bash
# Builds only the optional JNI module and stages the locally licensed dependencies.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# Default build is Vulkan only, even when an SDK is present.
arch=${BAKA_HTP:-none}
flags=()
case "$arch" in
  none) ;;
  75|79)
    : "${QAIRT_SDK_ROOT:?missing QAIRT 2.42.0.251225 including QNN headers and matching HTP runtime}"
    test -f "$QAIRT_SDK_ROOT/include/QNN/QnnInterface.h"
    test "$(basename "$QAIRT_SDK_ROOT")" = 2.42.0.251225
    flags=(-DBAKA_QNN -I"$QAIRT_SDK_ROOT/include" -I"$QAIRT_SDK_ROOT/include/QNN")
    if [[ "$arch" = 79 ]]; then
      : "${ANVIL_V79_DIR:?missing SM8750 conversion directory}"
      (cd "$ANVIL_V79_DIR" && test -s context.serialized.bin &&
        sha256sum -c sm8750.sha256 &&
        python3 -c 'import json; d=json.load(open("htp.json"))["devices"]; assert len(d)==1 and d[0]["soc_model"]==69 and d[0]["dsp_arch"]=="v79"')
      [[ $(sha256sum "$ANVIL_V79_DIR/context.serialized.bin" | cut -d' ' -f1) == babb014c43feb6b9f69d879777da807d400f859e373aeecba76bac3efb4727a8 ]]
    fi ;;
  *) echo 'BAKA_HTP must be none, 75 or 79' >&2; exit 1 ;;
esac
: "${ANDROID_NDK_HOME:?missing Android NDK 28.2.13676358}"
: "${ANVIL_SRC:?missing pinned mpv-android-anvil checkout}"
: "${FFMPEG_SRC:?missing clean FFmpeg n7.1.5 checkout}"
: "${BAKA_ANVIL_DIR:?set an absolute staging path outside the app repository}"
[[ "$BAKA_ANVIL_DIR" = /* && ! -e "$BAKA_ANVIL_DIR" ]] || { echo "Use a fresh absolute staging path" >&2; exit 1; }
[[ $(git -C "$FFMPEG_SRC" rev-parse HEAD) == 3a0867c2bfda4a4d4309ca1a8cbdc6175e67f587 ]]
[[ -z $(git -C "$FFMPEG_SRC" status --porcelain) ]]
grep -q '28.2.13676358' "$ANDROID_NDK_HOME/source.properties"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
BAKA_HTP="$arch" python3 "$here/prepare.py" "$ANVIL_SRC" "$tmp/gen"
cd "$tmp"
export PATH="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin:$PATH"
cc=aarch64-linux-android31-clang
"$FFMPEG_SRC/configure" --target-os=android --arch=aarch64 --enable-cross-compile \
  --cc="$cc" --ar=llvm-ar --ranlib=llvm-ranlib --nm=llvm-nm --strip=llvm-strip \
  --enable-pic --disable-shared --enable-static --disable-programs --disable-doc \
  --disable-network --disable-debug --disable-autodetect --disable-everything \
  --enable-demuxer=mov,matroska,mpegts --enable-decoder=h264,mpeg2video --enable-parser=h264 \
  --enable-protocol=file --disable-avdevice --disable-avfilter --disable-swscale \
  --disable-swresample --prefix="$tmp/av"
# FFmpeg 7.1.5 h264dec.c guards motion-vector export with CONFIG_MPEGVIDEODEC.
grep -Eq '^#define CONFIG_MPEGVIDEODEC 1$' config.h config_components.h
make -j"${JOBS:-2}" install
libs=stage/jniLibs/arm64-v8a
assets=stage/assets/anvil
mkdir -p "$libs" "$assets"
"$cc" -std=gnu11 -shared -fPIC -O3 -Igen -Iav/include "${flags[@]}" "$here/offline.c" -Lav/lib -lavformat -lavcodec -lavutil \
  -lvulkan -llog -ldl -lm -Wl,--exclude-libs,ALL,-z,defs,-z,max-page-size=16384 \
  -o "$libs/libbaka_anvil.so"
if [[ "$arch" != none ]]; then
  for lib in QnnHtp QnnSystem QnnHtpPrepare "QnnHtpV${arch}Stub"; do
    cp "$QAIRT_SDK_ROOT/lib/aarch64-android/lib$lib.so" "$libs/"
  done
  cp "$QAIRT_SDK_ROOT/NOTICE.txt" "$assets/Qualcomm-NOTICE.txt"
  cp "$QAIRT_SDK_ROOT/LICENSE.pdf" "$assets/Qualcomm-LICENSE.pdf"
  mkdir -p "$assets/v$arch"
  cp "$QAIRT_SDK_ROOT/lib/hexagon-v$arch/unsigned/libQnnHtpV${arch}Skel.so" "$assets/v$arch/"
  if [[ "$arch" = 79 ]]; then
    cp "$ANVIL_V79_DIR/context.serialized.bin" "$assets/v79/"
  else
    git -C "$ANVIL_SRC" show 1efc82739f6f7034cd63e7ee8b3ec5431df27467:app/src/main/assets/anvil/context.serialized.bin > "$assets/v75/context.serialized.bin"
    echo "86b6557a03ca751b3a21176d2905dee24c1bcbd8b3d052c6f984608ce08ea491  $assets/v75/context.serialized.bin" | sha256sum -c -
  fi
fi
git -C "$ANVIL_SRC" show 1efc82739f6f7034cd63e7ee8b3ec5431df27467:LICENSE > "$assets/LICENSE"
cat "$here/LICENSE-ANVIL" >> "$assets/LICENSE"
# The separately compiled FFmpeg subset is LGPL; ship notices and pinned
# corresponding source/build instructions with the privately delivered APK.
cp "$FFMPEG_SRC/COPYING.LGPLv2.1" "$assets/FFmpeg-LGPL-2.1.txt"
cp "$FFMPEG_SRC/COPYING.LGPLv3" "$assets/FFmpeg-LGPL-3.txt"
cp "$FFMPEG_SRC/LICENSE.md" "$assets/FFmpeg-LICENSE.md"
cp "$here/README.md" "$assets/source-and-build.md"
printf '%s\n' 'FFmpeg: https://github.com/FFmpeg/FFmpeg/tree/3a0867c2bfda4a4d4309ca1a8cbdc6175e67f587' 'ANVIL: https://github.com/NihilDigit/mpv-android-anvil/tree/1efc82739f6f7034cd63e7ee8b3ec5431df27467' >> "$assets/source-and-build.md"
mv stage "$BAKA_ANVIL_DIR"
