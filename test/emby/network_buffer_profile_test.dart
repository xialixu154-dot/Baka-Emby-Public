import 'package:baka/playback/engine/mpv_configuration.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'network and authenticated loopback playback get larger bounded buffers',
    () {
      for (final url in [
        'https://fixture.test/video.mkv',
        'http://127.0.0.1:12345/path/video.mkv',
      ]) {
        final properties = buildMediaProperties(url, lowMemoryMode: false);
        expect(properties['cache-secs'], '24');
        expect(properties['demuxer-max-bytes'], '67108864');
        expect(properties['demuxer-max-back-bytes'], '16777216');
      }
    },
  );
  test('direct range streaming retains native timestamps and indexes', () {
    final props = buildMediaProperties(
      'http://127.0.0.1:54321/media',
      lowMemoryMode: false,
      directWebDav: true,
    );
    expect(props['demuxer-lavf-o'], contains('reconnect_on_network_error=1'));
    expect(props['demuxer-lavf-o'], isNot(contains('ignidx')));
    expect(props['demuxer-lavf-o'], isNot(contains('igndts')));
  });
  test('local playback and low memory preference retain previous limits', () {
    expect(
      buildMediaProperties(
        '/local/video.mkv',
        lowMemoryMode: false,
      )['demuxer-max-bytes'],
      '16777216',
    );
    expect(
      buildMediaProperties(
        'https://fixture.test/video',
        lowMemoryMode: true,
      )['demuxer-max-bytes'],
      '8388608',
    );
  });
}
