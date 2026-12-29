import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:ios_orientation/ios_orientation.dart';

enum PlaybackWindowMode { normal, fullscreen, television }

typedef PlaybackWindowApply = Future<void> Function(
  PlaybackWindowMode mode,
  bool Function() isCurrent,
);

/// Queue changes to system chrome and orientation, even across routes.
/// Superseded operations cannot restore stale fullscreen/portrait state.
class PlaybackWindowModeQueue {
  PlaybackWindowModeQueue(this._apply);
  final PlaybackWindowApply _apply;
  Future<void> _tail = Future<void>.value();
  int _revision = 0;
  int get revision => _revision;

  Future<void> setIfCurrent(int previous, PlaybackWindowMode mode) =>
      previous == _revision ? set(mode) : Future<void>.value();

  Future<void> set(PlaybackWindowMode mode) {
    final revision = ++_revision;
    bool current() => revision == _revision;
    return _tail = _tail
        .then((_) async {
          if (current()) await _apply(mode, current);
        })
        .catchError((Object _) {
          // Large-screen Android may ignore a lock; do not strand a route.
        });
  }
}

final playbackWindowModes = PlaybackWindowModeQueue(_applyPlaybackWindowMode);

Future<void> _applyPlaybackWindowMode(
  PlaybackWindowMode mode,
  bool Function() current,
) async {
  final full = mode == PlaybackWindowMode.fullscreen;
  final television = mode == PlaybackWindowMode.television;
  if (Platform.isAndroid && !television) {
    // App targets Android SDK 36, where Flutter's manual/immersive modes are
    // no longer supported for edge-to-edge phones. Keep the decor geometry
    // in edge-to-edge and hide/show bars with WindowInsetsController.
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (!current()) return;
    try {
      final handled = await const MethodChannel('baka/platform')
          .invokeMethod<bool>('playbackWindowMode', {'fullscreen': full});
      if (handled != true && full && current()) {
        // On older Android versions, the legacy immersive API is supported.
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      }
    } on PlatformException {
      // Edge-to-edge remains a usable fallback if the native call fails.
    } on MissingPluginException {
      // Host tests or unsupported embeddings remain in edge-to-edge.
    }
    if (!current()) return;
    await SystemChrome.setPreferredOrientations(
      full ? const [DeviceOrientation.landscapeLeft] : const [],
    );
    return;
  }
  if (television) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (current()) {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    return;
  }
  await SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.manual,
    overlays: full ? const [] : SystemUiOverlay.values,
  );
  if (!current()) return;
  if (Platform.isIOS) {
    IosOrientation().setOrientation(
      full ? OrientationIOS.landscapeLeft : OrientationIOS.portraitUp,
    );
  } else {
    await SystemChrome.setPreferredOrientations(
      full ? const [DeviceOrientation.landscapeLeft] : const [],
    );
  }
}
