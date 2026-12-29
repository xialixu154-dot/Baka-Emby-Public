import 'package:baka/instance.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/domain/video_color_profile.dart';
import 'package:baka/playback/data/playback_settings.dart';
import 'package:baka/playback/engine/mpv_configuration.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('preferences and migration', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      Instances.sp = await SharedPreferences.getInstance();
    });

    test('persists and migrates the video renderer selection', () async {
      const previous = defaultPlaybackPreferences;
      final next = previous.copyWith(videoRenderer: 'gpu-next');

      await PlaybackSettingsService.saveChanges(previous, next);

      expect(Instances.sp.getString('player_videoRenderer'), 'gpu-next');
      expect(PlaybackSettingsService.normalizeVideoRenderer('auto'), 'gpu');
      expect(
        PlaybackSettingsService.normalizeVideoRenderer('compatibility'),
        'gpu',
      );
      expect(
        PlaybackSettingsService.normalizeVideoRenderer('quality'),
        'gpu-next',
      );
      expect(PlaybackSettingsService.normalizeVideoRenderer('gpu'), 'gpu');
      expect(
        PlaybackSettingsService.normalizeVideoRenderer('gpu-next'),
        'gpu-next',
      );
      expect(
        PlaybackSettingsService.normalizeVideoRenderer(
          'mediacodec_embed',
          android: false,
        ),
        'gpu',
      );
      expect(PlaybackSettingsService.normalizeVideoRenderer(null), 'gpu');

      expect(PlaybackSettingsService.loadAll().videoRenderer, 'gpu-next');
      expect(
        PlaybackSettingsService.normalizeVideoRenderer(
          'gpu-next',
          android: true,
        ),
        'gpu-next',
      );
      expect(
        PlaybackSettingsService.normalizeVideoRenderer(
          'quality',
          android: true,
        ),
        'gpu-next',
      );
      expect(
        PlaybackSettingsService.normalizeVideoRenderer(
          'mediacodec_embed',
          android: true,
        ),
        'mediacodec_embed',
      );
      expect(
        PlaybackSettingsService.normalizeVideoRenderer(null, android: true),
        'gpu',
      );
    });

    test(
      'source color and decoding choices are independent, hashed and isolated',
      () async {
        final a = PlaybackSettingsService.sourceVideoKey('private media A')!;
        final b = PlaybackSettingsService.sourceVideoKey('private media B')!;
        expect(a, hasLength(64));
        await PlaybackSettingsService.saveSourceVideo(
          a,
          color: ColorPlaybackMode.compatible,
          hwdec: 'mediacodec-copy',
          knownRisk: true,
        );
        expect(
          PlaybackSettingsService.loadSourceVideo(a).color,
          ColorPlaybackMode.compatible,
        );
        expect(
          PlaybackSettingsService.loadSourceVideo(a).hwdec,
          'mediacodec-copy',
        );
        expect(
          PlaybackSettingsService.loadSourceVideo(b).color,
          ColorPlaybackMode.automatic,
        );
        expect(PlaybackSettingsService.loadSourceVideo(b).hwdec, isNull);
        expect(
          Instances.sp.getString('player_sourceVideoPreferencesV1'),
          isNot(contains('private media')),
        );
        await PlaybackSettingsService.saveSourceVideo(
          a,
          color: ColorPlaybackMode.original,
          hwdec: 'no',
          knownRisk: true,
        );
        expect(
          PlaybackSettingsService.loadSourceVideo(a).color,
          ColorPlaybackMode.original,
        );
        expect(PlaybackSettingsService.loadSourceVideo(a).hwdec, 'no');
      },
    );

    test('损坏的字幕设置不影响其余播放设置', () async {
      await Instances.sp.setBool('player_autoFullscreen', true);
      for (final raw in ['{', '[]', '{"fontColor":"invalid"}']) {
        await Instances.sp.setString('subtitle_settings', raw);
        final settings = PlaybackSettingsService.loadAll();
        expect(settings.subtitleConfig, defaultSubtitleConfig);
        expect(settings.autoFullscreen, isTrue);
      }
    });
  });

  group('renderer configuration', () {
    test('Android legacy Dolby renderer migrates; active compatibility uses strict gpu-next and independent decoding', () {
      expect(defaultPlaybackPreferences.videoRenderer, 'gpu');
      expect(
        PlaybackSettingsService.normalizeVideoRenderer(
          dolbyCompatibleRenderer,
          android: true,
        ),
        'gpu-next',
      );
      expect(
        PlaybackSettingsService.normalizeVideoRenderer(
          dolbyCompatibleRenderer,
          android: false,
        ),
        'gpu',
      );
      for (final original in ['auto', 'auto-safe', 'mediacodec-copy', 'no']) {
        final config = videoControllerConfiguration(
          dolbyCompatibleRenderer,
          hwdecMode: original,
          android: true,
        );
        expect(config.vo, 'gpu-next'); // no silent gpu fallback
        expect(
          config.hwdec,
          original == 'auto' || original == 'auto-safe'
              ? 'mediacodec-copy,auto-copy'
              : original,
        );
      }
      final props = buildPlayerProperties(
        videoRenderer: dolbyCompatibleRenderer,
        android: true,
      );
      expect(props['target-prim'], 'bt.709');
      expect(props['target-trc'], 'srgb');
      expect(props['target-colorspace-hint'], 'no');
      expect(props['tone-mapping'], 'auto');
      expect(props, isNot(contains('vo')));
      final normal = buildPlayerProperties(
        videoRenderer: 'gpu-next',
        android: true,
      );
      expect(normal, isNot(contains('target-trc')));
      expect(normal, isNot(contains('target-prim')));
      expect(
        videoControllerConfiguration('gpu-next', android: true).vo,
        'gpu-next,gpu',
      );
    });
    test(
      'Android attaches gpu-next with GPU fallback and selectable decoding',
      () {
        final config = videoControllerConfiguration('gpu-next', android: true);
        expect(config.vo, 'gpu-next,gpu');
        expect(config.hwdec, 'auto-safe');
        expect(
          videoControllerConfiguration(
            'gpu-next',
            hwdecMode: 'no',
            android: true,
          ).hwdec,
          'no',
        );
        expect(videoControllerConfiguration('gpu', android: true).vo, isNull);
        final direct = videoControllerConfiguration(
          'mediacodec_embed',
          android: true,
        );
        expect(direct.vo, 'mediacodec_embed');
        expect(direct.hwdec, 'mediacodec');
        expect(
          videoControllerConfiguration('gpu-next', android: false).vo,
          isNull,
        );
        expect(
          buildPlayerProperties(videoRenderer: 'gpu-next', android: true),
          isNot(contains('vo')),
        );
      },
    );
  });
}
