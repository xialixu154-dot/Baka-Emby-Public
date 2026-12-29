import 'dart:async';

import 'package:baka/playback/presentation/playback_exit_guard.dart';
import 'package:baka/playback/presentation/playback_window_mode.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _VideoSurfaceProbe extends StatefulWidget {
  const _VideoSurfaceProbe({required this.events});
  final List<String> events;
  @override
  State<_VideoSurfaceProbe> createState() => _VideoSurfaceProbeState();
}

class _VideoSurfaceProbeState extends State<_VideoSurfaceProbe> {
  @override
  void dispose() {
    widget.events.add('surface detached');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      const ColoredBox(color: Colors.black, child: SizedBox.expand());
}

void main() {
  testWidgets(
    'back removes player texture first, restores viewport, then settings scroll normally',
    (tester) async {
      final events = <String>[];
      final cleanup = Completer<void>();
      final nav = GlobalKey<NavigatorState>();
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                const SliverAppBar.large(title: Text('设置')),
                SliverList.builder(
                  itemCount: 30,
                  itemBuilder: (_, index) =>
                      ListTile(title: Text('设置项 $index')),
                ),
              ],
            ),
          ),
        ),
      );
      unawaited(
        nav.currentState!.push<void>(
          MaterialPageRoute<void>(
            allowSnapshotting: false,
            builder: (_) => PlaybackExitGuard(
              enabled: true,
              onExit: () async {
                events.add('native cleanup started');
                await cleanup.future;
                tester.view.physicalSize = const Size(400, 800);
                events.add('window restored');
              },
              child: _VideoSurfaceProbe(events: events),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(800, 400);
      await tester.pumpAndSettle();
      await nav.currentState!.maybePop();
      await tester.pump();
      await tester.pump();
      expect(events, ['surface detached', 'native cleanup started']);
      expect(nav.currentState!.canPop(), isTrue);
      // Repeated back while native disposal is pending must not pop or close twice.
      await nav.currentState!.maybePop();
      await tester.pump();
      expect(events, ['surface detached', 'native cleanup started']);
      cleanup.complete();
      await tester.pumpAndSettle();
      expect(events, [
        'surface detached',
        'native cleanup started',
        'window restored',
      ]);
      expect(nav.currentState!.canPop(), isFalse);
      expect(find.text('设置'), findsWidgets);
      await tester.scrollUntilVisible(
        find.text('设置项 27'),
        400,
        scrollable: find.byType(Scrollable),
      );
      expect(find.text('设置项 27'), findsOneWidget);
      final lower = tester.getRect(find.text('设置项 27'));
      expect(lower.top, greaterThan(0));
      expect(lower.bottom, lessThanOrEqualTo(800));
    },
  );

  test(
    'new fullscreen ownership supersedes delayed restore and prior stale exit',
    () async {
      final events = <PlaybackWindowMode>[];
      final started = Completer<void>(), gate = Completer<void>();
      final driver = PlaybackWindowModeQueue((mode, current) async {
        if (mode == PlaybackWindowMode.fullscreen && !started.isCompleted) {
          started.complete();
          await gate.future;
        }
        if (current()) events.add(mode);
      });
      final first = driver.set(PlaybackWindowMode.fullscreen);
      await started.future;
      final oldRevision = driver.revision;
      final restore = driver.set(PlaybackWindowMode.normal);
      final newer = driver.set(PlaybackWindowMode.fullscreen);
      await driver.setIfCurrent(oldRevision, PlaybackWindowMode.normal);
      gate.complete();
      await Future.wait([first, restore, newer]);
      expect(events, [PlaybackWindowMode.fullscreen]);
      await driver.setIfCurrent(driver.revision, PlaybackWindowMode.normal);
      expect(events, [
        PlaybackWindowMode.fullscreen,
        PlaybackWindowMode.normal,
      ]);
    },
  );

  test('failed native command does not poison queued restore', () async {
    final applied = <PlaybackWindowMode>[];
    final queue = PlaybackWindowModeQueue((mode, current) async {
      if (mode == PlaybackWindowMode.fullscreen) throw StateError('fixture');
      applied.add(mode);
    });
    await queue.set(PlaybackWindowMode.fullscreen);
    await queue.set(PlaybackWindowMode.normal);
    expect(applied, [PlaybackWindowMode.normal]);
  });
}
