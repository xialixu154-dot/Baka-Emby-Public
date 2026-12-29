import 'package:baka/playback/domain/video_color_profile.dart';
import 'package:baka/playback/engine/network_buffer_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('known DV5 and DV full-range trigger only automatic compatibility', () {
    final p5 = detectVideoColor({
      'current-tracks/video/dolby-vision-profile': '5',
      'video-dec-params/gamma': 'pq',
      'video-dec-params/primaries': 'bt.2020',
    });
    expect(p5.kind, VideoColorKind.dolbyVision);
    expect(p5.dolbyVisionProfile, 5);
    expect(shouldUseCompatibleColor(p5, ColorPlaybackMode.automatic), isTrue);
    expect(shouldUseCompatibleColor(p5, ColorPlaybackMode.original), isFalse);
    expect(shouldUseCompatibleColor(p5, ColorPlaybackMode.compatible), isTrue);
    final old = detectVideoColor({
      'video-dec-params/colormatrix': 'auto',
      'video-params/colormatrix': 'dolbyvision',
      'video-params/colorlevels': 'full',
    });
    expect(old.dolbyVisionProfile, isNull);
    expect(requiresDolbyCompatibility(old), isTrue);
    expect(describeVideoColor(old), contains('可能'));
  });
  test(
    'normal SDR/HDR, unknown metadata and DV8 do not force compatibility',
    () {
      for (final metadata in [
        <String, String>{},
        {'video-params/gamma': 'pq', 'video-params/primaries': 'bt.2020'},
        {'video-params/gamma': 'hlg'},
        {'video-params/gamma': 'bt.1886'},
        {
          'current-tracks/video/dolby-vision-profile': '8',
          'video-params/colorlevels': 'full',
          'video-params/colormatrix': 'dolbyvision',
        },
      ]) {
        expect(
          shouldUseCompatibleColor(
            detectVideoColor(metadata),
            ColorPlaybackMode.automatic,
          ),
          isFalse,
        );
      }
    },
  );
  test(
    'actual renderer and decoder are allow-listed; no invented color proof',
    () {
      final state = readColorStatus(
        signal: unknownVideoColorSignal,
        mode: ColorPlaybackMode.compatible,
        compatible: true,
        values: {'current-vo': 'gpu', 'hwdec-current': 'secret path'},
        requestedDecoder: 'no',
      );
      expect(state.renderer, 'gpu');
      expect(state.decoder, isNull);
      expect(state.requestedDecoder, 'no');
      expect(state.issue, isNotNull);
    },
  );
  test('adaptive cache bounded by bitrate and memory preference', () {
    final base = adaptiveNetworkBuffer(
      lowMemoryMode: false,
      bitrate: 6e6,
      cacheBytesPerSecond: 5e6,
    );
    expect(base['demuxer-max-bytes'], '67108864');
    final large = adaptiveNetworkBuffer(
      lowMemoryMode: false,
      bitrate: 49e6,
      cacheBytesPerSecond: 8e6,
    );
    expect(large['demuxer-max-bytes'], '134217728');
    final low = adaptiveNetworkBuffer(
      lowMemoryMode: true,
      bitrate: 90e6,
      cacheBytesPerSecond: 2e6,
    );
    expect(low['demuxer-max-bytes'], '8388608');
    expect(low['cache-secs'], '5');
    expect(
      adaptiveNetworkBuffer(
        lowMemoryMode: false,
        bitrate: double.nan,
        cacheBytesPerSecond: double.infinity,
      )['demuxer-max-bytes'],
      '67108864',
    );
  });
}
