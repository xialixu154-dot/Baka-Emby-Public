"""Feed the actual native queue to a host AVC encoder without raw files."""
import pathlib
import subprocess
import sys
import time

exe, source, movie, seconds = sys.argv[1:]
start = time.monotonic()
n = 1920 * 1080 * 3 // 2
duplicates = []
last = mid = None
count = 0
with subprocess.Popen([exe, source], stdout=subprocess.PIPE) as producer:
    with subprocess.Popen([
        'ffmpeg', '-v', 'error', '-nostdin', '-n', '-f', 'rawvideo',
        '-video_size', '1920x1080', '-pixel_format', 'yuv420p', '-framerate', '60',
        '-i', 'pipe:0', '-an', '-c:v', 'libx264', '-preset', 'ultrafast',
        '-crf', '17', '-bf', '0', '-color_range', 'tv', '-colorspace', 'bt709',
        '-fps_mode', 'passthrough', movie], stdin=subprocess.PIPE) as encoder:
        try:
            while True:
                frame = producer.stdout.read(n)
                if not frame:
                    break
                if len(frame) != n:
                    raise RuntimeError('partial I420 frame')
                if count % 2:
                    mid = frame
                else:
                    if last is not None and mid in (last, frame):
                        duplicates.append(count//2)
                    last = frame
                encoder.stdin.write(frame)
                count += 1
        finally:
            producer.stdout.close()
            encoder.stdin.close()
        if encoder.wait() or producer.wait():
            raise RuntimeError('producer or encoder failed')
print(f'encodePipelineSeconds={time.monotonic()-start:.3f} frames={count} duplicates={duplicates} compressedBytes={pathlib.Path(movie).stat().st_size}',flush=True)
if count != int(seconds)*60-1 or duplicates:
    raise RuntimeError('frame acceptance failed')
