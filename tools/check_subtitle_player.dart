// Integration probe for Linux libmpv + media_kit. Run after
// check_subtitle_render.py, with BAKA_SUB_FIXTURES set to its output folder.
import 'dart:io';

import 'package:baka/playback/domain/playback_diagnostics.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/subtitle_probe.dart';
import 'package:baka/playback/engine/subtitle_rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'media_kit selects actual native rows and composites subtitles',
    () async {
      final folder = Directory(Platform.environment['BAKA_SUB_FIXTURES']!);
      final session = await Directory.systemTemp.createTemp('baka-font-test-');
      addTearDown(() => session.delete(recursive: true));
      final fonts = await prepareSubtitleFonts(
        session,
        systemFonts: '/usr/share/fonts/opentype/noto',
      );
      expect(fonts, isNotNull);
      MediaKit.ensureInitialized(libmpv: Platform.environment['LIBMPV']);
      final player = Player(
        configuration: PlayerConfiguration(
          libass: useNativeSubtitles('gpu', android: true),
        ),
      );
      addTearDown(player.dispose);
      final native = player.platform as NativePlayer;
      final properties = nativeSubtitleProperties(
        defaultSubtitleConfig,
        visible: true,
        fonts: fonts,
      );
      for (final entry in {
        'ao': 'null',
        'gpu-context': 'x11egl',
        'gpu-sw': 'yes',
        'vo': 'gpu',
        'vid': 'auto',
        'sub-font-provider': 'none',
        'sub-use-margins': 'no',
        'sub-scale-with-window': 'yes',
        ...properties,
      }.entries) {
        await native.setProperty(entry.key, entry.value);
      }
      for (final key in [
        'sub-ass',
        'sub-ass-override',
        'secondary-sub-visibility',
        'sub-visibility',
        'sub-fonts-dir',
      ]) {
        expect(await native.getProperty(key), properties[key], reason: key);
      }
      native.onLoadHooks.add(() => native.setProperty('sid', 'auto'));
      Future<void> open(String filename) async {
        await player.open(Media('${folder.path}/$filename'), play: false);
        for (var i = 0; i < 100; i++) {
          if (await native.getProperty('filename') == filename &&
              await native.getProperty('current-vo') == 'gpu' &&
              await native.getProperty('seeking') == 'no') {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        fail('Waiting for $filename video');
      }

      Future<void> frame(
        String label,
        int seconds, {
        bool visible = true,
      }) async {
        await player.seek(Duration(seconds: seconds));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final image = await player.screenshot(
          format: 'image/png',
          includeLibassSubtitles: true,
        );
        expect(image, isNotNull);
        await File('${folder.path}/kit-$label.png').writeAsBytes(image!);
        final pixels = await player.screenshot(
          format: null,
          includeLibassSubtitles: true,
        );
        expect(pixels, isNotNull);
        // Verify a decoded blue background even in the negative control.
        expect(pixels![0], inInclusiveRange(48, 68));
        expect(pixels[1], inInclusiveRange(30, 50));
        var bright = 0;
        for (int i = 0; i < pixels.length; i += 4) {
          if (pixels[i + 1] > 140) bright++;
        }
        print('$label: $bright bright pixels');
        expect(bright, visible ? greaterThan(50) : 0);
      }

      // Mirror the previous media_kit configuration on an image-only file.
      await native.setProperty('sub-ass', 'no');
      await native.setProperty('sub-visibility', 'no');
      await open('pgs-only.mkv');
      expect(
        (await verifySubtitle(native.getProperty, expectedId: 1)).codec,
        SubtitleCodec.pgs,
      );
      await frame('baseline', 2, visible: false);
      await frame('baseline-13min', 780, visible: false);
      expect(player.state.subtitle.join().trim(), isEmpty);
      await native.setProperty('sub-ass', 'yes');
      await native.setProperty('sub-visibility', 'yes');
      await frame('fixed', 2);
      await frame('fixed-13min', 780);
      expect(await subtitleSnapshot(native.getProperty), contains('主轨 #1 PGS'));

      await open('tracks.mkv');
      for (final pair in [
        SubtitleCodec.srt,
        SubtitleCodec.ass,
        SubtitleCodec.pgs,
      ].indexed) {
        final id = pair.$1 + 1;
        await player.setSubtitleTrack(SubtitleTrack('$id', null, null));
        final selected = await verifySubtitle(
          native.getProperty,
          expectedId: id,
        );
        expect(selected.codec, pair.$2);
        await frame(selected.codec.name, 2);
      }
      final uri = File('${folder.path}/external.srt').absolute.uri.toString();
      await player.setSubtitleTrack(SubtitleTrack.uri(uri));
      final track = await verifySubtitle(native.getProperty, fileUri: uri);
      expect(track.id, 4);
      expect(track.codec, SubtitleCodec.srt);
      await frame('external', 7);
      await native.setProperty('sub-visibility', 'no');
      await frame('off', 2, visible: false);
      expect(player.state.subtitle.first, '外挂字幕 SRT A');
      await native.setProperty('sub-visibility', 'yes');
      final errors = <String>[];
      final subscription = player.stream.error.listen(errors.add);
      addTearDown(subscription.cancel);
      final missing = File('${session.path}/5.srt').uri.toString();
      await player.setSubtitleTrack(SubtitleTrack.uri(missing));
      await expectLater(
        verifySubtitle(native.getProperty, fileUri: missing),
        throwsFormatException,
      );
      expect(errors, isNotEmpty);
      expect(
        errors.every((error) => isSessionSubtitleError(error, session)),
        isTrue,
      );
      print('Isolated ${errors.length} subtitle errors while paused');
      expect((await selectedSubtitle(native.getProperty))?.id, 4);
      await frame('after-missing', 7);
      await open('pgs-only.mkv');
      expect(
        (await verifySubtitle(native.getProperty, expectedId: 1)).codec,
        SubtitleCodec.pgs,
      );
      await frame('next', 7);
    },
  );
}
