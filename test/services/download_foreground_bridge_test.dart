import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../lib/services/download/download_foreground_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('baka/download_foreground_test');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<void> sendPause(String reason) async {
    final result = Completer<void>();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall('pauseRequested', reason)),
      (_) => result.complete(),
    );
    await result.future;
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('native start denial and active update gating', () async {
    var allow = false;
    final methods = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      methods.add(call.method);
      return call.method == 'start' ? allow : null;
    });
    final bridge = DownloadForegroundBridge.forTesting(channel);
    expect(await bridge.start(), false);
    expect(bridge.active, false);
    await bridge.update(bytes: 1, total: 3, activeCount: 1, bytesPerSecond: 2, playbackWaiting: false);
    expect(methods, ['start']);
    allow = true;
    expect(await bridge.start(), true);
    expect(bridge.active, true);
    await bridge.update(bytes: 1, total: 3, activeCount: 1, bytesPerSecond: 2, playbackWaiting: true);
    await bridge.stop();
    expect(bridge.active, false);
    expect(methods, ['start', 'start', 'update', 'stop']);
  });

  test('timeout pauses Dart and invalidates native active status', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'start' ? true : null);
    final bridge = DownloadForegroundBridge.forTesting(channel);
    final reasons = <String>[];
    bridge.onPauseRequested = reasons.add;
    expect(await bridge.start(), true);
    await sendPause('android_timeout');
    expect(bridge.active, false);
    expect(reasons, ['android_timeout']);
  });

  test('stale native start response cannot activate after stop', () async {
    final started = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') return started.future;
      return null;
    });
    final bridge = DownloadForegroundBridge.forTesting(channel);
    final pending = bridge.start();
    await bridge.stop();
    started.complete(true);
    expect(await pending, false);
    expect(bridge.active, false);
  });
}
