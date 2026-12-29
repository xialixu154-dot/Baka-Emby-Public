import 'package:baka/playback/domain/external_subtitle.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/presentation/panels/subtitle_settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('复制本次诊断只写剪贴板，不复制账号、鉴权链接和异常', (tester) async {
    const sensitive = 'alice https://example.org/x?api_key=secret';
    final controller = PlaybackController(
      externalSubtitles: [
        ExternalSubtitle(sensitive, () async => throw Exception(sensitive)),
      ],
    );
    addTearDown(controller.dispose);
    final copies = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SubtitleSettingsPage(controller: controller)),
      ),
    );
    expect(find.text('复制本次诊断'), findsOneWidget);
    expect(copies, isEmpty);
    await tester.tap(find.text(sensitive));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制本次诊断'));
    await tester.pumpAndSettle();
    final report = copies.single;
    expect(report, contains('Emby 外挂'));
    expect(report, contains('加载失败'));
    expect(report, contains('avsync'));
    expect(report, contains('非实测'));
    expect(report, isNot(matches(r'alice|https|example|api_key|secret|正常')));
  });
}
