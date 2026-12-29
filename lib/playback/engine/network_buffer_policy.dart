const _mib = 1024 * 1024;

/// Conservative bounded cache adjustment. Bitrate is encoded bits/s, cache
/// speed is bytes/s reported by the demuxer. Never changes source quality.
Map<String, String> adaptiveNetworkBuffer({
  required bool lowMemoryMode,
  required double? bitrate,
  required double? cacheBytesPerSecond,
}) {
  if (lowMemoryMode)
    return const {
      'cache-secs': '5',
      'demuxer-max-bytes': '8388608',
      'demuxer-max-back-bytes': '2097152',
      'demuxer-hysteresis-secs': '2',
    };
  final validRate = bitrate != null && bitrate.isFinite && bitrate > 0;
  final rate = validRate ? bitrate : 0.0;
  final speed = cacheBytesPerSecond ?? 0;
  final pressure =
      speed.isFinite && speed > 0 && rate > 8e6 && speed * 8 < rate * 1.4;
  final seconds = rate >= 45e6
      ? 30
      : rate >= 24e6 || pressure
      ? 28
      : 24;
  final bytes = rate >= 45e6
      ? 128 * _mib
      : rate >= 24e6 || pressure
      ? 96 * _mib
      : 64 * _mib;
  return {
    'cache-secs': seconds.toString(),
    'demuxer-max-bytes': bytes.toString(),
    'demuxer-max-back-bytes': (16 * _mib).toString(),
    'demuxer-hysteresis-secs': '3',
  };
}
