import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

typedef DownloadBandwidthPolicy = ({bool hold, int? bytesPerSecond});

class _PlaybackDemand {
  bool hold = false;
  int? recoveredAt;
  int rate = 512 * 1024;
}

/// One shared governor coordinates ordinary downloads and offline transfers.
/// The player publishes actual buffered-ahead and network/bitrate measurements.
/// No media quality or playback setting is changed by the limiter.
class DownloadBandwidthGovernor extends ChangeNotifier {
  DownloadBandwidthGovernor({int Function()? nowMicroseconds})
      : _now = nowMicroseconds ?? _clock;
  static final _stopwatch = Stopwatch()..start();
  static int _clock() => _stopwatch.elapsedMicroseconds;
  static final instance = DownloadBandwidthGovernor();
  static DownloadBandwidthGovernor get shared => instance;

  final int Function() _now;
  final _demands = HashMap<Object, _PlaybackDemand>.identity();
  final _waiters = <Completer<void>>{};
  DownloadBandwidthPolicy _policy = (hold: false, bytesPerSecond: null);
  DownloadBandwidthPolicy get policy => _policy;
  bool get held => _policy.hold;
  int? _last;
  double _tokens = 0;
  bool _closed = false;

  void remove(Object owner) {
    if (_closed || _demands.remove(owner) == null) return;
    _publish();
  }

  /// Retained as an alias for callers from the interim reconstruction.
  void clear(Object owner) => remove(owner);

  void update(
    Object owner, {
    required bool active,
    required bool loadingOrStalled,
    required Duration position,
    required Duration buffered,
    required Duration duration,
    int? bitrateBitsPerSecond,
    int? measuredCacheBytesPerSecond,
    int? bufferCapacityBytes,
    double cacheTargetSeconds = 24,
    double playbackRate = 1,
  }) {
    if (_closed) return;
    if (!active) {
      remove(owner);
      return;
    }
    final demand = _demands.putIfAbsent(owner, _PlaybackDemand.new);
    final now = _now();
    final rate = playbackRate.isFinite && playbackRate > 0 ? playbackRate : 1.0;
    final bitrate = bitrateBitsPerSecond != null && bitrateBitsPerSecond > 0
      ? bitrateBitsPerSecond / 8 * rate : null;
    var target = cacheTargetSeconds.isFinite && cacheTargetSeconds > 0
      ? cacheTargetSeconds : 24.0;
    if (bitrate != null && bufferCapacityBytes != null && bufferCapacityBytes > 0) {
      target = math.min(target, bufferCapacityBytes / bitrate);
    }
    final ahead = math.max(0, (buffered - position).inMicroseconds) / 1000000 / rate;
    final remaining = (duration - position).inMicroseconds / 1000000 / rate;
    final entireRemainderBuffered = duration > Duration.zero &&
      buffered >= duration - const Duration(milliseconds: 250) && remaining >= 0;
    final low = math.min(2.0, target / 3);
    final high = math.min(8.0, target * 2 / 3);
    if (loadingOrStalled || (!entireRemainderBuffered && ahead < low)) {
      demand.hold = true;
      demand.recoveredAt = null;
    } else if (demand.hold) {
      if (entireRemainderBuffered || ahead >= high) {
        demand.recoveredAt ??= now;
        if (now - demand.recoveredAt! >= 1500000) demand.hold = false;
      } else {
        demand.recoveredAt = null;
      }
    }
    final network = measuredCacheBytesPerSecond;
    final spare = network != null && network > 0 && bitrate != null ? network - bitrate : null;
    // Keep a conservative cap when measured playback speed isn't available.
    // If measured bandwidth is no greater than playback bitrate, the lowest
    // quota limits competition; actual low-buffer events then suspend transfer.
    demand.rate = spare == null ? 512 * 1024 :
      (spare * .4).clamp(128 * 1024, 4 * 1024 * 1024).round();
    _publish();
  }

  void _publish() {
    final next = (
      hold: _demands.values.any((demand) => demand.hold),
      bytesPerSecond: _demands.isEmpty ? null :
        _demands.values.map((demand) => demand.rate).reduce(math.min),
    );
    if (_policy == next) return;
    _policy = next;
    _tokens = 0;
    _last = _now();
    _wake();
    notifyListeners();
  }

  void _wake() {
    for (final c in _waiters.toList()) {
      if (!c.isCompleted) c.complete();
    }
  }

  /// Returns false promptly on cancellation/disposal. Bounded token grants
  /// are consumed incrementally, so a caller may request a multi-megabyte
  /// chunk without waiting for an impossibly large instantaneous burst.
  Future<bool> permit(int bytes, {required bool Function() isCancelled}) async {
    if (bytes < 0) throw ArgumentError.value(bytes, 'bytes');
    var left = bytes;
    while (!_closed && !isCancelled()) {
      if (left == 0) return true;
      final now = _now();
      final current = _policy;
      if (!current.hold && current.bytesPerSecond == null) return true;
      final elapsed = math.max(0, now - (_last ?? now)) / 1000000;
      _last = now;
      if (!current.hold) {
        _tokens = math.min(128.0 * 1024, _tokens + elapsed * current.bytesPerSecond!);
        final amount = math.min(left, _tokens.floor());
        left -= amount;
        _tokens -= amount;
        if (left == 0) return true;
      } else {
        _tokens = 0;
      }
      final waiter = Completer<void>();
      _waiters.add(waiter);
      try {
        // Wake when the next bounded grant can actually accumulate. A
        // fixed 200ms sleep plus a 128KiB burst caps even a 4MiB/s policy
        // at roughly 640KiB/s for a sequential receiver.
        final nextGrant = math.min(left, 128 * 1024);
        final waitMicros = current.hold ? 200000 :
          (((nextGrant - _tokens).clamp(0.0, 128.0 * 1024) /
            current.bytesPerSecond!) * 1000000).ceil().clamp(1000, 200000);
        await waiter.future.timeout(Duration(microseconds: waitMicros));
      } on TimeoutException {
        // The bounded wait observes cancellation even without new player events.
      } finally {
        _waiters.remove(waiter);
      }
    }
    return false;
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _demands.clear();
    _wake();
    super.dispose();
  }
}
