import 'dart:async';

import 'package:baka/services/download/download_bandwidth_governor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('buffer stalls hold downloads, stable recovery releases them', () async {
    final governor = DownloadBandwidthGovernor();
    addTearDown(governor.dispose);
    final player = Object();
    governor.update(player, active: true, loadingOrStalled: true, position: Duration.zero, buffered: Duration.zero, duration: const Duration(minutes: 2));
    expect(governor.held, isTrue);
    var allowed = false;
    final operation = governor.permit(1, isCancelled: () => false)
      .then((value) => allowed = value);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(allowed, isFalse);
    governor.update(player, active: true, loadingOrStalled: false, position: Duration.zero, buffered: const Duration(seconds: 20), duration: const Duration(minutes: 2));
    expect(governor.held, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    governor.update(player, active: true, loadingOrStalled: false, position: Duration.zero, buffered: const Duration(seconds: 20), duration: const Duration(minutes: 2));
    expect(governor.held, isFalse);
    await operation.timeout(const Duration(seconds: 2));
    expect(allowed, isTrue);
  });

  test('held download can cancel, and unrelated player cannot clear', () async {
    final governor = DownloadBandwidthGovernor();
    addTearDown(governor.dispose);
    final player = Object();
    governor.update(player, active: true, loadingOrStalled: true, position: Duration.zero, buffered: Duration.zero, duration: const Duration(minutes: 2));
    var cancelled = false;
    final permit = governor.permit(100, isCancelled: () => cancelled);
    governor.remove(Object());
    expect(governor.held, isTrue);
    cancelled = true;
    expect(await permit.timeout(const Duration(seconds: 1)), isFalse);
    governor.clear(player);
    expect(governor.held, isFalse);
    await governor.permit(10000000, isCancelled: () => false)
      .timeout(const Duration(seconds: 1));
  });
  test('two active playback owners use strictest policy and one cannot release the other', () async {
    var now = 0;
    final governor = DownloadBandwidthGovernor(nowMicroseconds: () => now);
    addTearDown(governor.dispose);
    final first = Object(), second = Object();
    void update(Object owner, bool stalled) => governor.update(owner, active: true,
      loadingOrStalled: stalled, position: Duration.zero,
      buffered: stalled ? Duration.zero : const Duration(seconds: 30),
      duration: const Duration(minutes: 2), bitrateBitsPerSecond: 8 * 1024 * 1024,
      measuredCacheBytesPerSecond: 50 * 1024 * 1024, bufferCapacityBytes: 64 * 1024 * 1024);
    update(first, false);
    update(second, true);
    expect(governor.policy.hold, isTrue);
    governor.remove(first);
    expect(governor.policy.hold, isTrue);
    update(second, false);
    now += 2000000;
    update(second, false);
    expect(governor.policy.hold, isFalse);
    expect(governor.policy.bytesPerSecond, 4 * 1024 * 1024);
    governor.remove(second);
    expect(governor.policy.bytesPerSecond, isNull);
    expect(await governor.permit(128 * 1024, isCancelled: () => false), isTrue);
  });

  testWidgets('high permitted rate is not capped by the polling interval', (tester) async {
    final origin = tester.binding.clock.now();
    final governor = DownloadBandwidthGovernor(nowMicroseconds: () =>
      tester.binding.clock.now().difference(origin).inMicroseconds);
    final owner = Object();
    governor.update(owner, active: true, loadingOrStalled: false,
      position: Duration.zero, buffered: const Duration(seconds: 20),
      duration: const Duration(minutes: 1), bitrateBitsPerSecond: 8000000,
      measuredCacheBytesPerSecond: 50000000);
    expect(governor.policy.bytesPerSecond, 4 * 1024 * 1024);
    var done = false, cancelled = false;
    Future<void> grant() async {
      for (var i = 0; i < 8; i++) {
        if (!await governor.permit(128 * 1024, isCancelled: () => cancelled)) return;
      }
      done = true;
    }
    final work = grant();
    try {
      // 1 MiB should require ~250ms, not eight fixed 200ms waits.
      for (var i = 0; i < 10 && !done; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done, isTrue);
    } finally {
      cancelled = true;
      governor.dispose();
      await tester.pump();
      await work;
    }
  });
}
