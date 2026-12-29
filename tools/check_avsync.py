"""Linux mpv control with null audio. Does not measure Android display/speaker latency."""

import json
import socket
import statistics
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def validate_source(media):
    def decode(*args):
        return subprocess.check_output(["ffmpeg", "-loglevel", "error", "-i", media, *args, "-"])

    video = decode("-an", "-vf", "scale=1:1", "-pix_fmt", "gray", "-f", "rawvideo")
    audio = decode("-vn", "-ac", "1", "-ar", "48000", "-f", "s16le")
    assert len(video) == 1500 and len(audio) == 48000 * 2 * 50
    for sec in range(50):
        offset = 96000 * sec
        assert video[30 * sec] > 235 and max(video[30 * sec + 4:30 * (sec + 1)]) < 20
        assert abs(struct.unpack_from("<h", audio, offset + 2)[0]) > 200
        assert not any(audio[offset + 9600:offset + 96000])
    print("50 simultaneous flash/beep onsets validated at 30 fps / 48 kHz")


def run(folder, output, tmp):
    media = folder / "音画同步样片.mkv"
    validate_source(media)
    ipc = tmp / "mpv.sock"
    proc = subprocess.Popen([
        "mpv", "--no-config", "--no-osc", "--pause", "--ao=null",
        "--vo=gpu", "--gpu-api=opengl", "--gpu-context=x11egl", "--gpu-sw",
        "--input-ipc-server=" + str(ipc), "--sub-auto=no", "--sub-visibility=no", media,
    ], stdout=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if ipc.exists():
                break
            time.sleep(.05)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(4)
            client.connect(str(ipc))
            with client.makefile("rb") as replies:
                def cmd(*args):
                    client.sendall(json.dumps(dict(command=args, request_id=2)).encode() + b"\n")
                    while True:
                        answer = json.loads(replies.readline())
                        if answer.get("request_id") == 2:
                            return answer.get("data")

                measure(cmd, folder, output, tmp)
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def measure(cmd, folder, output, tmp):
    def get(key):
        return cmd("get_property", key)

    def wait_for(key, target):
        for _ in range(100):
            if get(key) == target:
                return
            time.sleep(.05)
        raise RuntimeError(f"{key} did not reach expected value")

    wait_for("duration", 50)
    assert get("audio-delay") == 0
    print("audio-delay", get("audio-delay"), "vo", get("current-vo"), "ao", get("current-ao"))
    cmd("set_property", "pause", False)
    log = []

    def collect(phase, seconds):
        end = time.monotonic() + seconds
        data = []
        while time.monotonic() < end:
            pos, sync = get("time-pos"), get("avsync")
            if sync is not None and pos is not None and not get("seeking"):
                data.append(1000 * sync)
                log.append(dict(phase=phase, seconds=pos, avsync_ms=1000 * sync))
            time.sleep(.15)
        if not data:
            raise RuntimeError("No avsync samples in " + phase)
        stats = statistics.median(data), max(map(abs, data)), data[0], data[-1]
        print(phase, len(data), "median/maxabs/first/last ms", *(round(v, 3) for v in stats))

    collect("startup", 4)
    collect("continuous", 31)
    cmd("seek", 9.4, "absolute+exact")
    # mpv can still report the pre-seek position while seeking is false.
    # Require the target timestamp as well before labelling a sample.
    for _ in range(100):
        pos = get("time-pos")
        if pos is not None and 9.35 <= pos < 10.9 and get("seeking") is False:
            break
        time.sleep(.05)
    else:
        raise RuntimeError(f"Seek did not reach the 9.4s target (last time-pos {pos})")
    print("seek target 9.4s confirmed at", pos)
    collect("after_seek", 8)
    output.write_text(json.dumps(log, indent=2))
    cmd("set_property", "sid", 1)
    wait_for("sub-text", "内嵌中文字幕")
    print("embedded cue confirmed in mpv sub-text")
    uri = (folder / "外挂.srt").resolve().as_uri()
    cmd("sub-add", uri, "select")
    wait_for("sub-text", "手机外挂字幕")
    index = next(i for i, t in enumerate(get("track-list")) if t["type"] == "sub" and t["selected"])
    assert cmd("get_property_string", f"track-list/{index}/selected") == "yes"
    assert cmd("get_property_string", f"track-list/{index}/external-filename") == uri
    print("external cue, selected flag and file URI confirmed")
    cmd("set_property", "pause", True)
    wait_for("pause", True)
    bad = tmp / "4.srt"
    bad.write_text("not a subtitle")
    cmd("sub-add", bad.as_uri(), "select")
    time.sleep(.3)
    assert get("sid") == 2 and get("pause") and get("sub-text") == "手机外挂字幕"
    print("invalid sub-add while paused retains prior sid and cue")


if __name__ == "__main__":
    if len(sys.argv) != 3 or not __debug__:
        sys.exit("Run python3 tools/check_avsync.py <long-fixture-directory> <output.json>")
    with tempfile.TemporaryDirectory() as temp:
        run(Path(sys.argv[1]), Path(sys.argv[2]), Path(temp))
