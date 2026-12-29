import 'package:baka/services/frame_export/recipe.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const video = {
    'index': 1,
    'codec_type': 'video',
    'codec_name': 'h264',
    'has_b_frames': 0,
    'width': 1920,
    'height': 1080,
    'pix_fmt': 'yuv420p',
    'color_space': 'bt709',
    'field_order': 'progressive',
    'avg_frame_rate': '30/1',
    'r_frame_rate': '30/1',
    'start_time': '0.0',
  };
  const format = {'duration': '10.0000', 'start_time': '0.0'};
  test('ANVIL refuses mismatched geometry, timing, format or codec', () {
    expect(anvilCandidate(video, format), isTrue);
    for (final change in [
      {'height': 722},
      {'has_b_frames': 2},
      {'color_range': 'pc'},
      {'codec_name': 'hevc'},
      {'field_order': 'tt'},
      {'avg_frame_rate': '25/1'},
      {'start_time': '.04'},
      {
        'side_data_list': [
          {'rotation': 90},
        ],
      },
    ]) {
      expect(anvilCandidate({...video, ...change}, format), isFalse);
    }
    expect(anvilCandidate(video, {...format, 'duration': '7200'}), isTrue);
    expect(
      anvilCandidate({
        ...video,
        'width': 1280,
        'height': 720,
        'color_space': null,
      }, format),
      isTrue,
    );
    expect(
      anvilCandidate({...video, 'width': 640, 'height': 360}, format),
      isTrue,
    );
    expect(
      anvilSourceProblem({...video, 'has_b_frames': 2}, format),
      contains('B 帧'),
    );
    expect(
      anvilCommonProblem({
        ...video,
        'codec_name': 'hevc',
        'has_b_frames': 2,
      }, format),
      isNull,
    );
    expect(
      anvilCommonProblem({...video, 'color_primaries': 'bt2020'}, format),
      contains('宽色域'),
    );
    final args = anvilPrepare('input.mkv', 'compatible.mkv', {
      ...video,
      'color_space': 'smpte170m',
      'color_range': 'pc',
    }, 12000000);
    expect(
      args.join(' '),
      contains(
        'in_color_matrix=bt601:out_color_matrix=bt709:in_range=pc:out_range=tv',
      ),
    );
    expect(
      args,
      containsAll([
        '-bf',
        '0',
        'ref=1:bframes=0',
        '-crf',
        '13',
        '-an',
        '-sn',
        '-fps_mode',
        'passthrough',
      ]),
    );
    expect(args, isNot(contains('-r')));
    expect(anvilBitrate('48/1', 0, width: 1280, height: 720), 7077888);
  });
  test('restore short audio priming offset without changing relative timestamps', () {
    final offsetVideo = {...video, 'start_time': '.021', 'has_b_frames': 2};
    expect(anvilCommonProblem(offsetVideo, format), isNull);
    expect(anvilCandidate(offsetVideo, format), isFalse);
    expect(anvilVideoOffset(offsetVideo, format), closeTo(.021, .000001));
    expect(anvilCommonProblem({...video, 'start_time': '.200'}, format), isNotNull);
    expect(anvilCommonProblem({...video, 'start_time': 'NaN'}, format), isNotNull);
    final args = anvilMux('original', 'compressed', 'out', [offsetVideo], videoOffset: .021);
    expect(args.join(' '), contains('-i original -itsoffset 0.021000 -protocol_whitelist file -i compressed'));
  });
  test(
    'require one computed frame per interval and reject padding and truncation',
    () {
      expect(validAnvilOutput(300, 599, '60/1', 10), isTrue);
      expect(validAnvilOutput(240, 479, '48000/1001', 10.01), isTrue);
      for (final count in [598, 600, 300]) {
        expect(validAnvilOutput(300, count, '60/1', 10), isFalse);
      }
      expect(validAnvilOutput(200, 399, '60/1', 10), isFalse);
    },
  );
  test('preserve track order and metadata, no fps padding; CPU uses motion estimation', () {
    final args = anvilMux('in', 'compressed.mp4', 'out', [
      {
        'index': 0,
        'codec_type': 'audio',
        'disposition': {'default': 1},
      },
      video,
      {'index': 2, 'codec_type': 'subtitle'},
    ]);
    expect(args.join(' '), contains('-map 0:0 -map 1:v:0 -map 0:2'));
    expect(
      args,
      containsAll(['copy', '-map_chapters', '-map_metadata', 'compressed.mp4']),
    );
    expect(
      args.join(' '),
      contains(
        '-map_metadata:s:0 0:s:0 -disposition:0 +default '
        '-map_metadata:s:1 0:s:1 -disposition:1 -default '
        '-map_metadata:s:2 0:s:2 -disposition:2 -default',
      ),
    );
    for (final bad in ['rawvideo', '-vf', '-c:v:0', 'libx264']) {
      expect(args, isNot(contains(bad)));
    }
    expect(validAnvilOutput(3600, 7199, '60/1', 120), isTrue);
    expect(anvilSpace(100000000, 120, 20000000), 850000000);
    expect(motionFilter(FrameMode.anvil, '60/1', 10), contains('mi_mode=mci'));
  });
}
