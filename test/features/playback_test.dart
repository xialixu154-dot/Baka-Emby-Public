import 'dart:async';

import 'package:baka/instance.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/domain/skip_segment.dart';
import 'package:baka/playback/engine/mpv_configuration.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/presentation/player_view.dart';
import 'package:baka/playback/presentation/controls/bottom_control.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SelectionPlayback extends PlaybackController {
  int pauses = 0;
  Completer<void>? pauseGate;
  final seeks = <Duration>[];

  @override
  Future<void> pause({bool remote = false}) async {
    pauses++;
    await pauseGate?.future;
    await super.pause(remote: remote);
  }

  @override
  Future<void> seek(Duration target, {bool remote = false}) {
    seeks.add(target);
    return super.seek(target, remote: remote);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'OP/ED seek broadcasts and undo restores the exact prior position',
    () async {
      SharedPreferences.setMockInitialValues({});
      Instances.sp = await SharedPreferences.getInstance();
      final controller = PlaybackController();
      controller.timeline.value = controller.timeline.value.copyWith(
        position: const Duration(milliseconds: 12456),
        duration: const Duration(minutes: 24),
      );
      const segment = SkipSegment(
        id: 'op',
        type: 'op',
        startMs: 10000,
        endMs: 100000,
        durationMs: 1440000,
        origin: 'community',
        automatic: true,
      );
      final nextSeek = controller.seekEvents.first;
      controller.skips.jump(segment);
      expect(await nextSeek, const Duration(milliseconds: 100000));
      controller.timeline.value = controller.timeline.value.copyWith(
        position: const Duration(seconds: 102),
      );
      final undo = controller.seekEvents.first;
      controller.skips.undo();
      expect(await undo, const Duration(milliseconds: 12456));
      await controller.configureWatchParty(connected: true, canControl: false);
      controller.skips.jump(segment);
      expect(
        controller.timeline.value.position,
        const Duration(milliseconds: 12456),
      );
      await controller.dispose();
    },
  );

  group('OP/ED selection position', () {
    Future<_SelectionPlayback> createController(Duration duration) async {
      SharedPreferences.setMockInitialValues({});
      Instances.sp = await SharedPreferences.getInstance();
      final controller = _SelectionPlayback();
      controller.skips.setContext(
        const SkipContext(sourceKey: 'video', episodeNumber: 2),
      );
      controller.timeline.value = (
        position: Duration.zero,
        buffered: Duration.zero,
        duration: duration,
      );
      return controller;
    }

    test('a pending ending jump cannot seek a newly selected video', () async {
      final controller = await createController(const Duration(minutes: 24));
      final gate = Completer<void>();
      controller.pauseGate = gate;
      controller.skips.beginEdit('ed');
      controller.skips.setContext(
        const SkipContext(sourceKey: 'next-video', episodeNumber: 3),
      );
      gate.complete();
      await pumpEventQueue();
      expect(controller.seeks, isEmpty);
      expect(controller.skips.selection.value, isNull);
      expect(controller.timeline.value.position, Duration.zero);
      await controller.dispose();
    });
  });

  group('controls', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      Instances.sp = await SharedPreferences.getInstance();
    });

    tearDown(() {
      Instances.isTV = false;
    });

    testWidgets('共享播放异常时提示重试当前影片，而不是换源', (tester) async {
      final controller = PlaybackController();
      addTearDown(controller.dispose);
      controller.core.value = initialPlaybackCore.copyWith(loading: false);
      controller.timeline.value = const (
        position: Duration(minutes: 2),
        duration: Duration(minutes: 20),
        buffered: Duration.zero,
      );
      var retries = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BakaPlayer(
              controller: controller,
              onRetryPlayback: () => retries++,
            ),
          ),
        ),
      );
      expect(find.text('重试当前影片'), findsNothing);
      expect(controller.confirmSharedCompletion(), isFalse);
      await tester.pump();
      expect(find.text('共享影片读取中断，请重试当前影片'), findsOneWidget);
      await tester.tap(find.text('重试当前影片'));
      expect(retries, 1);
      expect(find.text('搜索番剧源'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('进出全屏后，选集使用当前播放器的显示模式', (tester) async {
      const window = MethodChannel('fullscreen_window');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(window, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(window, null));

      final controller = PlaybackController()..setControlsVisible(true);
      controller.mediaInfo.value = (
        title: '',
        episode: '第 1 集',
        imageUrl: '',
        logoUrl: '',
        episodeNumber: null,
        totalEpisodes: 1,
      );
      final picks = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BakaPlayer(
              controller: controller,
              onPickEpisode: ({required fullscreen}) => picks.add(fullscreen),
            ),
          ),
        ),
      );
      await tester.tap(find.text('第 1 集'));
      await tester.tap(find.byTooltip('全屏'));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('第 1 集'));
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('第 1 集'));
      expect(picks, [false, true, false]);
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.dispose();
    });

    testWidgets(
      'WebDAV playback exposes direct download for one movie and explicit series selection',
      (tester) async {
        final controller = PlaybackController()..setControlsVisible(true);
        final downloads = <bool>[], picks = <bool>[];
        Widget player({required bool series}) => MaterialApp(
          home: Scaffold(
            body: BakaPlayer(
              controller: controller,
              full: true,
              onDownload: ({required fullscreen}) => downloads.add(fullscreen),
              onPickEpisode: series
                  ? ({required fullscreen}) => picks.add(fullscreen)
                  : null,
            ),
          ),
        );
        await tester.pumpWidget(player(series: false));
        await tester.pump();
        expect(
          find.byKey(const ValueKey('webdav-player-episodes')),
          findsNothing,
        );
        await tester.tap(find.byKey(const ValueKey('webdav-player-download')));
        expect(downloads, [true]);
        await tester.pumpWidget(player(series: true));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('webdav-player-episodes')));
        expect(picks, [true]);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await controller.dispose();
      },
    );

    testWidgets('direct player has a visible episode button without download action', (tester) async {
      await tester.binding.setSurfaceSize(const Size(640, 320));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = PlaybackController()..setControlsVisible(true);
      final picks = <bool>[];
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: BakaPlayer(
        controller: controller, full: true,
        onPickEpisode: ({required fullscreen}) => picks.add(fullscreen),
      ))));
      await tester.pump();
      final button = find.byKey(const ValueKey('webdav-player-episodes'));
      expect(button, findsOneWidget);
      expect(find.byKey(const ValueKey('webdav-player-download')), findsNothing);
      await tester.tap(button);
      expect(picks, [true]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.dispose();
    });

    testWidgets(
      'drag preview never publishes watch progress and can be cancelled',
      (tester) async {
        final controller = PlaybackController();
        controller.timeline.value = const (
          position: Duration.zero,
          buffered: Duration.zero,
          duration: Duration(minutes: 2),
        );
        var notifications = 0;
        controller.timeline.addListener(() => notifications++);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: BottomControl(
                  controller: controller,
                  isWideLayout: false,
                  updatesEnabled: true,
                ),
              ),
            ),
          ),
        );
        final bar = tester.getRect(find.byType(Slider));
        final drag = await tester.startGesture(bar.center);
        await drag.moveBy(Offset(bar.width / 4, 0));
        expect(
          controller.seekPreview.value,
          greaterThan(const Duration(minutes: 1)),
        );
        await drag.cancel();
        expect(controller.seekPreview.value, isNull);
        expect(controller.timeline.value.position, Duration.zero);
        expect(notifications, 0);
        final nextDrag = await tester.startGesture(bar.center);
        await nextDrag.moveBy(Offset(bar.width / 4, 0));
        final target = controller.seekPreview.value!;
        await nextDrag.up();
        expect(controller.timeline.value.position, target);
        expect(controller.seekPreview.value, isNull);
        expect(notifications, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        await controller.dispose();
      },
    );

    test('watch party locks user controls when connected as viewer', () async {
      final controller = PlaybackController();
      controller.timeline.value = controller.timeline.value.copyWith(
        duration: const Duration(minutes: 10),
      );

      await controller.configureWatchParty(connected: true, canControl: false);

      await controller.play();
      await controller.pause();
      await controller.seek(const Duration(seconds: 30));
      await controller.setRate(2.0);

      expect(controller.core.value.playing, isFalse);
      expect(controller.core.value.playbackRate, 1.0);
      expect(controller.timeline.value.position, Duration.zero);

      // Remote operations succeed
      await controller.seek(const Duration(seconds: 30), remote: true);
      expect(controller.timeline.value.position, const Duration(seconds: 30));

      await controller.setRate(1.05, roomCorrection: true);
      expect(controller.core.value.playbackRate, 1.05);

      await controller.dispose();
    });

    test('sanitizePlaybackError removes sensitive filesystem and network traces', () {
      expect(
        sanitizePlaybackError(
          Exception('Failed to open C:\\Users\\secret\\video.mp4'),
        ),
        contains('Failed to open'),
      );
      expect(
        sanitizePlaybackError('Failed to open C:\\Users\\secret\\video.mp4'),
        isNot(contains('secret')),
      );
      expect(
        sanitizePlaybackError(
          'Network connection refused (http://user:pass@127.0.0.1:8080/stream)',
        ),
        isNot(contains('pass')),
      );
    });
  });
}
