"""Compare a pulled MKV with make_48_device_fixture.sh input. No device claims."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

import numpy as np


def require(value, error):
    if not value:
        raise ValueError(error)


def probe(path, *options):
    raw = subprocess.check_output(["ffprobe", "-v", "error", *options, "-of", "json", path])
    return json.loads(raw)


def packets(path, stream):
    return probe(path, "-select_streams", stream, "-show_packets", "-show_data_hash", "sha256",
                 "-show_entries", "packet=pts_time,duration_time,data_hash")["packets"]


def marker(path, rate):
    info = probe(path, "-show_streams", "-show_format")
    tracks = info["streams"]
    require([s["codec_name"] for s in tracks] == ["h264", "pcm_s16le", "subrip"],
            "unexpected track layout")
    video = tracks[0]
    require((video["width"], video["height"]) == (1920, 1080), "resolution changed")
    require(video["avg_frame_rate"] == f"{rate}/1", "unexpected reported rate")
    require(abs(float(info["format"]["duration"]) - 10) < 0.001, "duration changed")
    pts = sorted(float(p["pts_time"]) for p in packets(path, "v"))
    require(len(pts) == rate * 10, "wrong packet count")
    jitter = max(abs(t - i / rate) for i, t in enumerate(pts))
    require(jitter <= 0.001, "bad video timestamps")
    raw = subprocess.check_output([
        "ffmpeg", "-v", "error", "-xerror", "-threads", "2", "-i", path,
        "-map", "0:v:0", "-vf", "crop=1728:16:0:48", "-fps_mode", "passthrough",
        "-pix_fmt", "gray", "-f", "rawvideo", "-"
    ])
    pixels = np.frombuffer(raw, np.uint8).reshape((-1, 16, 1728))
    require(len(pixels) == len(pts), "decoded frame count mismatch")
    mask = pixels.mean(axis=1) > 160
    widths = mask.sum(axis=1)
    require(np.all(abs(widths - 96) <= 6), "marker missing or distorted")
    centers = (mask @ np.arange(1728)) / widths
    print(path.name, len(pts), "frames, max timestamp error (ms)", round(1000 * jitter, 4))
    return centers


def check_input_sync(path):
    # Source-only check. Audio packets are compared exactly after export.
    cmd = ["ffmpeg", "-v", "error", "-xerror", "-threads", "2", "-i", path]
    flashes = subprocess.check_output(cmd + [
        "-map", "0:v:0", "-vf", "crop=64:64:1776:32,scale=1:1", "-pix_fmt", "gray",
        "-fps_mode", "passthrough", "-f", "rawvideo", "-"
    ])
    bright = np.frombuffer(flashes, np.uint8).reshape(10, 24) > 160
    require(bright[:, :2].all() and not bright[:, 2:].any(), "bad flash timing")
    pcm = subprocess.check_output(cmd + ["-map", "0:a:0", "-f", "s16le", "-"])
    samples = np.frombuffer(pcm, "<i2").reshape(10, 48000)
    require(np.all(np.abs(samples[:, 1]) > 200) and not samples[:, 4000:].any(),
            "bad beep timing")
    print("input: 10 flash/beep pairs aligned on integer seconds")


def compare_motion(source, output):
    require(np.all(abs(output[::2] - source) <= 1), "original frame positions changed")
    # There is no following source frame for the last half-frame.
    target = (source[:-1] + source[1:]) / 2
    err = abs(output[1:-1:2] - target)
    print("midpoints within one pixel", int(sum(err <= 1)), "/", len(err))
    require(np.all(err <= 1), "duplicate or inaccurate intermediate positions")


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("source", type=Path)
    args.add_argument("export", nargs="?", type=Path)
    args.add_argument("--source-sha256", help="original hash recorded before export")
    opts = args.parse_args()
    digest = hashlib.sha256(opts.source.read_bytes()).hexdigest()
    if opts.source_sha256:
        require(digest == opts.source_sha256, "source changed")
    print("source SHA-256", digest)
    original = marker(opts.source, 24)
    require(np.all(abs(original - (143.5 + np.arange(240) * 6)) <= 1), "wrong source motion")
    check_input_sync(opts.source)
    cues = packets(opts.source, "s")
    require([float(p["pts_time"]) for p in cues] == [0.5, 4.25, 8.5], "wrong subtitle timing")
    if not opts.export:
        print("Input only. No export tested.")
        return
    require(not opts.source.samefile(opts.export), "same file")
    output = marker(opts.export, 48)
    for stream in ("a", "s"):
        before = packets(opts.source, stream)
        require(before and before == packets(opts.export, stream),
                f"{stream} packet content or timing changed")
        print(stream, len(before), "packet hashes, timestamps and durations match")
    compare_motion(original, output)


if __name__ == "__main__":
    main()
