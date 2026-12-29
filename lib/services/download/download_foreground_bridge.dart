import 'dart:io';

import 'package:flutter/services.dart';

/// Android data-sync service owns the process while the Dart queue has work.
/// The platform never starts or resumes a download by itself.
class DownloadForegroundBridge {
  DownloadForegroundBridge._(this._channel, this.isAndroid) {
    _channel.setMethodCallHandler(_handle);
  }

  static final instance = DownloadForegroundBridge._(
    const MethodChannel('baka/download_foreground'),
    Platform.isAndroid,
  );

  factory DownloadForegroundBridge.forTesting(MethodChannel channel) =>
      DownloadForegroundBridge._(channel, true);

  final MethodChannel _channel;
  final bool isAndroid;
  bool _active = false;
  int _revision = 0;

  bool get active => _active;
  void Function(String reason)? onPauseRequested;

  Future<dynamic> _handle(MethodCall call) async {
    if (call.method == 'pauseRequested') {
      ++_revision;
      _active = false;
      onPauseRequested?.call(call.arguments is String
          ? call.arguments as String
          : 'service_stopped');
    }
    return null;
  }

  Future<bool> start() async {
    if (!isAndroid) return true;
    if (_active) return true;
    final revision = ++_revision;
    try {
      final accepted = await _channel.invokeMethod<bool>('start') == true;
      if (revision != _revision) return false;
      return _active = accepted;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> update({
    required int bytes,
    required int total,
    required int activeCount,
    required double bytesPerSecond,
    required bool playbackWaiting,
  }) async {
    if (!isAndroid || !_active) return;
    try {
      await _channel.invokeMethod<void>('update', {
        'bytes': bytes,
        'total': total,
        'activeCount': activeCount,
        'bytesPerSecond': bytesPerSecond,
        'playbackWaiting': playbackWaiting,
      });
    } on PlatformException {
      // The service may have stopped between snapshot and update.
    } on MissingPluginException {
      // No native bridge attached.
    }
  }

  Future<void> stop() async {
    ++_revision;
    _active = false;
    if (!isAndroid) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } on PlatformException {
      // Already stopped.
    } on MissingPluginException {
      // No native bridge attached.
    }
  }
}
