import 'package:baka/playback/domain/external_subtitle.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/presentation/panels/audio_sync_panel.dart';
import 'package:baka/playback/presentation/panels/subtitle_settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Controller extends PlaybackController {
  _Controller()
    : super(externalSubtitles: [ExternalSubtitle('简体中文', () async => [])]);

  ExternalSubtitle? mountedTrack;

  @override
  Future<void> mountServerSubtitle(
    ExternalSubtitle subtitle,
    int generation,
  ) async {
    mountedTrack = subtitle;
  }

  @override
  Future<void> setSubtitleVisible(bool visible) async {
    preferences.value = preferences.value.copyWith(showSubtitle: visible);
  }

  @override
  Future<void> setAudioDelay(int milliseconds) async {
    audioDelayMs.value = milliseconds;
  }
}

void main() {
  testWidgets('字幕面板区分开关、内嵌轨、服务器字幕与手机挂载', (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _Controller();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SubtitleSettingsPage(controller: controller)),
      ),
    );
    expect(find.text('显示字幕'), findsOneWidget);
    expect(find.text('视频字幕轨道'), findsOneWidget);
    expect(find.text('Emby 外挂字幕'), findsOneWidget);
    expect(find.text('挂载本地字幕'), findsOneWidget);
    await tester.tap(find.byType(Switch).first);
    expect(controller.preferences.value.showSubtitle, isFalse);
    await tester.pump();
    await tester.tap(find.text('简体中文'));
    await tester.pump();
    expect(controller.mountedTrack?.label, '简体中文');
  });

  testWidgets('音画同步支持提前、推迟和重置', (tester) async {
    final controller = _Controller();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AudioSyncPanel(controller: controller)),
      ),
    );
    expect(find.text('复制本次诊断'), findsOneWidget);
    await tester.tap(find.text('提前 50 ms'));
    await tester.pump();
    expect(find.text('声音提前 50 ms'), findsOneWidget);
    await tester.tap(find.text('推迟 50 ms'));
    await tester.pump();
    expect(find.text('未偏移 · 0 ms'), findsOneWidget);
    await tester.tap(find.text('推迟 50 ms'));
    await tester.pump();
    expect(find.text('声音推迟 50 ms'), findsOneWidget);
    await tester.tap(find.text('重置'));
    await tester.pump();
    expect(controller.audioDelayMs.value, 0);
  });
}
