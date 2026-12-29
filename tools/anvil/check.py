"""Acceptance checks for the moving 1080p30 fixture, including decoded PTS."""
import json
import subprocess
import sys


def probe(path, selector):
    return json.loads(subprocess.check_output([
        'ffprobe', '-v', 'error', '-select_streams', selector, '-show_frames',
        '-show_streams', '-show_format', '-show_entries',
        'frame=best_effort_timestamp_time,nb_samples:stream=width,height,codec_name,avg_frame_rate,sample_rate:format=duration',
        '-of', 'json', path]))


def packets(path, selector):
    return subprocess.check_output([
        'ffprobe', '-v', 'error', '-select_streams', selector, '-show_packets',
        '-show_data_hash', 'sha256', '-show_entries',
        'packet=pts_time,duration_time,data_hash', '-of', 'compact', path])


def tracks(path):
    return json.loads(subprocess.check_output([
        'ffprobe', '-v', 'error', '-show_entries',
        'stream=index,codec_name:stream_tags=title,language:stream_disposition=default,forced',
        '-of', 'json', path]))['streams']


source, output, duration = sys.argv[1:]
assert tracks(source) == tracks(output), 'track order, language, title or disposition changed'
duration = int(duration)
for path, count, fps in ((source, 30*duration, 30), (output, 60*duration-1, 60)):
    data = probe(path, 'v:0')
    video, = data['streams']
    assert (video['width'], video['height'], video['avg_frame_rate']) == (1920, 1080, f'{fps}/1')
    assert abs(float(data['format']['duration']) - duration) < .002
    pts = [float(f['best_effort_timestamp_time']) for f in data['frames']]
    assert len(pts) == count
    error = max(abs(t - i/fps) for i, t in enumerate(pts))
    assert error < .001
    audio = probe(path, 'a:0')
    samples = 0
    rate = int(audio['streams'][0]['sample_rate'])
    for f in audio['frames']:
        assert abs(float(f['best_effort_timestamp_time']) - samples/rate) < .001
        samples += f['nb_samples']
    assert samples == duration * rate
    print(f'{fps}fps {count} frames, first={pts[0]} last={pts[-1]} maxErrorMs={error*1000:.3f} audioEnd={samples/rate}')
for track in ('a:0', 's:0'):
    before = packets(source, track)
    assert before and before == packets(output, track)
    print(track, 'PTS, duration and payload hashes unchanged')
