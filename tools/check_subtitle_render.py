"""Generate original cues and check actual mpv GPU window pixels on Linux.

Requires Python 3, Pillow, numpy, ffmpeg, mpv, Noto Sans CJK and an X display.
Run with: python3 tools/check_subtitle_render.py /tmp/baka-frames
These checks do not exercise Flutter, Android surfaces or the user's movie.
"""
import itertools
import json
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

FONT = Path('/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc')


def pgs(start, index, text):
    """A two-colour PGS object made directly from a glyph mask, plus a clear."""
    width, height, x, y = 400, 64, 120, 172
    bitmap = Image.new('L', (width, height))
    ImageDraw.Draw(bitmap).text((width // 2, height // 2), text, 1,
                                font=ImageFont.truetype(str(FONT), 36, index=2), anchor='mm')
    runs = bytearray()
    for line in np.asarray(bitmap):
        for pixel, group in itertools.groupby(line):
            n = sum(1 for _ in group)
            if pixel:
                runs.extend([1] * n)
            else:
                while n:
                    runs.extend([0, min(n, 63)])
                    n -= min(n, 63)
        runs.extend([0, 0])

    def segment(kind, data=b'', offset=0):
        return b'PG' + struct.pack('>IIBH', (start + offset) * 90000, 0, kind, len(data)) + data

    def composition(clear):
        return struct.pack('>HHBHBBBB', 640, 360, 0x10, index + clear,
                           0 if clear else 0x80, 0, 0, 1 - clear)

    return b''.join([
        segment(0x16, composition(0) + struct.pack('>HBBHH', 0, 0, 0, x, y)),
        segment(0x17, struct.pack('>BBHHHH', 1, 0, x, y, width, height)),
        segment(0x14, bytes([0, 0, 0, 16, 128, 128, 0, 1, 180, 16, 166, 255])),
        segment(0x15, struct.pack('>HBB', 0, index, 0xc0) + (len(runs) + 4).to_bytes(3, 'big')
                + struct.pack('>HH', width, height) + runs),
        segment(0x80), segment(0x16, composition(1), 3), segment(0x80, offset=3),
    ])


def fixtures(folder):
    for name, title in [('text', '内嵌文字 SRT'), ('external', '外挂字幕 SRT')]:
        (folder / (name + '.srt')).write_text(
            f'1\n00:00:01,000 --> 00:00:04,000\n{title} A\n\n'
            f'2\n00:00:06,000 --> 00:00:09,000\n{title} B\n', encoding='utf8')
    (folder / 'style.ass').write_text('''[Script Info]
ScriptType: v4.00+
PlayResX: 640
PlayResY: 360

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,SimSun,38,&H0000FFFF,&H000000FF,&H00000000,&H00000000,-1,-1,0,0,100,100,0,0,1,2,0,8,10,10,26,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,顶部样式 ASS A
Dialogue: 0,0:00:06.00,0:00:09.00,Default,,0,0,0,,顶部样式 ASS B
''', encoding='utf8')
    (folder / 'image.sup').write_bytes(pgs(1, 0, '图片字幕 PGS A') + pgs(6, 2, '图片字幕 PGS B'))

    def mux(*args):
        subprocess.run(['ffmpeg', '-v', 'error', '-y', *args], cwd=folder, check=True)
    mux('-f', 'lavfi', '-i', 'color=0x172839:s=640x360:r=24:d=10',
        '-i', 'text.srt', '-i', 'style.ass', '-itsoffset', '1', '-i', 'image.sup',
        '-map', '0:v', '-map', '1:s', '-map', '2:s', '-map', '3:s',
        '-c:v', 'libx264', '-c:s', 'copy', '-disposition:s:0', 'default', 'tracks.mkv')
    # A small, highly compressible long-seek control. Offset the raw SUP
    # input because ffmpeg normalizes its first packet (at 1s) to zero.
    (folder / 'long.sup').write_bytes((folder / 'image.sup').read_bytes()
                                      + pgs(779, 4, '图片字幕 13:00'))
    mux('-f', 'lavfi', '-i', 'color=0x172839:s=640x360:r=24:d=784',
        '-itsoffset', '1', '-i', 'long.sup', '-map', '0:v', '-map', '1:s',
        '-c:v', 'libx264', '-preset', 'ultrafast', '-g', '48', '-c:s', 'copy',
        '-disposition:s:0', 'default', 'pgs-only.mkv')


def run(folder, tmp):
    ipc = tmp / 'ipc'
    fonts = tmp / 'fonts'
    fonts.mkdir()
    (fonts / FONT.name).symlink_to(FONT)
    proc = subprocess.Popen([
        'mpv', '--no-config', '--no-osc', '--osd-level=0', '--pause', '--ao=null',
        '--geometry=960x540', '--dither=no', '--vo=gpu', '--gpu-api=opengl', '--gpu-context=x11egl', '--gpu-sw',
        '--input-ipc-server=' + str(ipc), '--sub-auto=no', '--sub-visibility=no',
        '--sub-ass=no', '--sub-font-provider=none', '--keep-open=yes', '--idle=yes',
        '--subs-fallback=yes', '--subs-with-matching-audio=yes',
    ], stdout=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if ipc.exists():
                break
            time.sleep(.05)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(5)
            client.connect(str(ipc))
            with client.makefile('rb') as replies:
                def cmd(*args):
                    client.sendall(json.dumps(dict(command=args, request_id=2)).encode() + b'\n')
                    while True:
                        answer = json.loads(replies.readline())
                        if answer.get('request_id') == 2:
                            if answer['error'] != 'success' and args[0] != 'get_property':
                                raise RuntimeError((args, answer))
                            return answer.get('data')
                check(cmd, folder, fonts)
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def check(cmd, folder, fonts):
    def get(key):
        return cmd('get_property', key)

    def wait(predicate):
        for _ in range(100):
            if predicate():
                return
            time.sleep(.04)
        raise RuntimeError((get('time-pos'), get('track-list')))

    def seek(seconds):
        cmd('seek', seconds, 'absolute+exact')
        wait(lambda: not get('seeking') and abs((get('time-pos') or -1) - seconds) < .05)

    def load(name):
        cmd('loadfile', str(folder / name), 'replace')
        wait(lambda: get('filename') == name and get('video-params') and not get('seeking'))
        seek(2)

    def capture(name):
        time.sleep(.22)
        path = folder / (name + '.png')
        cmd('screenshot-to-file', str(path), 'window')
        rgb = np.array(Image.open(path).convert('RGB'), dtype=int)
        mask = rgb.max(axis=2) > 100
        print(name, 'sid', get('sid'), get('current-tracks/sub/codec'),
              'text?', bool(get('sub-text')), 'pixels', int(mask.sum()), flush=True)
        return rgb, mask

    # Prime the X11 surface before comparing the same video on both paths.
    load('tracks.mkv')
    load('pgs-only.mkv')
    assert get('sid') == 1 and get('current-tracks/sub/codec') == 'hdmv_pgs_subtitle'
    assert not get('sub-text') and not capture('baseline-pgs')[1].any()
    seek(780)
    assert not get('sub-text') and not capture('baseline-13min')[1].any()
    load('tracks.mkv')
    cmd('set_property', 'sid', 2)
    seek(2)
    assert get('sub-text') == '顶部样式 ASS A'
    print('Original ASS sub-text contains plain cue only.')
    cmd('stop')
    wait(lambda: get('idle-active'))
    props = Path(__file__).resolve().parents[1] / 'test/fixtures/android_subtitles.json'
    # Same values as the Flutter regression test, including the Android
    # controller's disabled system font provider. Pass a real CJK font dir.
    cmd('set', 'sub-fonts-dir', str(fonts))
    for key, value in json.loads(props.read_text()).items():
        cmd('set', key, value)
    assert get('sub-ass') and not get('secondary-sub-visibility')
    print('native visibility / ASS override', repr(get('sub-visibility')), repr(get('sub-ass-override')))
    assert get('sub-visibility') and get('sub-ass-override') is False

    def visible(name, kind):
        rgb, mask = capture(name)
        r, g, b = rgb.transpose(2, 0, 1)
        y = np.where(mask)[0] * 360 / mask.shape[0]
        assert len(y) > 150, name
        if kind == 'ass':
            assert y.max() < 100 and ((r > 160) & (g > 160) & (b < 90)).sum() > 150
        elif kind == 'pgs':
            assert y.min() > 158 and y.max() < 245 and ((r < 100) & (g > 150) & (b > 150)).sum() > 150
            assert not get('sub-text')
        else:
            assert y.min() > 260 and (rgb.min(axis=2) > 128).sum() > 60
        return mask

    cmd('set', 'sid', 'auto')
    load('pgs-only.mkv')
    assert get('sid') == 1
    visible('fixed-pgs', 'pgs')
    seek(780)
    visible('fixed-13min', 'pgs')
    load('tracks.mkv')
    for sid, kind in enumerate(['text', 'ass', 'pgs', 'external'], 1):
        if kind == 'external':
            cmd('sub-add', (folder / 'external.srt').as_uri(), 'select')
        else:
            cmd('set_property', 'sid', sid)
        wait(lambda: get('sid') == sid)
        seek(2)
        first = visible(kind + '-A', kind)
        if kind != 'pgs':
            assert get('sub-text').endswith(' A')
        cmd('set', 'sub-visibility', 'no')
        assert not capture(kind + '-off')[1].any()
        cmd('set', 'sub-visibility', 'yes')
        assert np.array_equal(visible(kind + '-on', kind), first)
        seek(5)
        assert not capture(kind + '-gap')[1].any()
        seek(7)
        assert not np.array_equal(visible(kind + '-B', kind), first)
        if kind != 'pgs':
            assert get('sub-text').endswith(' B')
    bad = folder / 'bad.srt'
    bad.write_text('not a subtitle file')
    try:
        cmd('sub-add', bad.as_uri(), 'select')
    except RuntimeError:
        pass
    time.sleep(.25)
    assert get('sid') == 4 and get('sub-text') == '外挂字幕 SRT B'
    cmd('set', 'pause', 'no')
    wait(lambda: get('time-pos') > 7.3)
    cmd('set', 'pause', 'yes')
    visible('after-bad-file', 'external')
    cmd('stop')
    wait(lambda: get('idle-active'))
    cmd('set', 'sid', 'auto')
    load('pgs-only.mkv')
    assert get('sid') == 1 and len(get('track-list')) == 2
    visible('next-episode', 'pgs')
    print('PASS: pixel masks, colours, positions, switch, off/on, seek, invalid file and next media')


if __name__ == '__main__':
    out = Path(sys.argv[1]).resolve()
    out.mkdir(parents=True, exist_ok=True)
    fixtures(out)
    with tempfile.TemporaryDirectory() as directory:
        run(out, Path(directory))
