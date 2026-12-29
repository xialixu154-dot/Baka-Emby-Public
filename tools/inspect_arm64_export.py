"""Inspect the actual APK. This does not verify a signature or run the app."""
import hashlib
from pathlib import Path
import struct
import subprocess
import sys
from zipfile import ZipFile


def require(ok, msg):
    if not ok:
        raise ValueError(msg)


def inspect(path):
    manifest = subprocess.check_output(["aapt", "dump", "badging", path], text=True)
    require("package: name='ani.baka.emby'" in manifest, "wrong package")
    print(manifest.splitlines()[0])
    print("APK SHA-256", hashlib.sha256(path.read_bytes()).hexdigest())
    with ZipFile(path) as apk:
        require(apk.testzip() is None, "bad APK CRC")
        libs = [p for p in apk.namelist() if p.startswith("lib/") and p.endswith(".so")]
        require({p.split("/")[1] for p in libs} == {"arm64-v8a"}, "unexpected ABI set")
        checks = {
            "libapp.so": ["minterpolate=fps=48:mi_mode=mci", "libx264", "publish48",
                          "space48", "cancel48", "baka/platform"],
            "libavfilter.so": ["minterpolate", "tpad", "trim"],
            "libavcodec.so": ["libx264"],
            "libavformat.so": ["matroska"],
            "libmpv.so": [], "libflutter.so": [], "libffmpegkit.so": [],
            "libdartjni.so": [], "libech_http.so": [],
        }
        for name in sorted(libs):
            data = apk.read(name)
            require(data[:6] == b'\x7fELF\x02\x01' and struct.unpack_from("<H", data, 18)[0] == 183,
                    f"{name} not an AArch64 ELF")
            offset = struct.unpack_from("<Q", data, 32)[0]
            step, count = struct.unpack_from("<HH", data, 54)
            segments = [struct.unpack_from("<IIQQQQQQ", data, offset + i * step)
                        for i in range(count)]
            loads = [s for s in segments if s[0] == 1]
            require(loads and all(s[-1] >= 16384 and (s[2] - s[3]) % 16384 == 0 for s in loads),
                    f"{name} segment alignment")
            for token in checks.pop(Path(name).name, []):
                require(token.encode() in data, f"missing {token} in {name}")
            print(name, len(data))
        require(not checks, f"missing native libraries {list(checks)}")
        dex = b"".join(apk.read(p) for p in apk.namelist() if p.endswith(".dex"))
        for token in (b"baka/platform", b"space48", b"cancel48", b"publish48",
                      b"com/antonkarpenko/ffmpegkit/FFmpegKitFlutterPlugin"):
            require(token in dex, f"missing Android marker {token!r}")
        print("PASS ARM64 only, 16 KiB ELF alignment, FFmpeg and Flutter/Android bridge markers")


if __name__ == "__main__":
    inspect(Path(sys.argv[1]))
