import 'dart:collection';

import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:baka/services/shared_media/shared_media_server.dart';
import 'package:baka/sharing/shared_library_client.dart';

enum ShareDiagnosticEvent {
  controlStart,
  identityReady,
  controlReady,
  controlFailure,
  joinStart,
  joinReady,
  joinFailure,
  mediaStart,
  mediaReady,
  mediaFailure,
  libraryStart,
  libraryReady,
  libraryFailure,
  scanAccepted,
  scanRejected,
  playbackLeaseOpened,
  playbackLeaseClosed,
  playbackFailure,
  receiveStart,
  receiveComplete,
  receivePaused,
  receiveFailure,
  transportClosing,
}

/// Session-local, bounded diagnostic events. There is no API that accepts a
/// free-form exception, URL, peer name, address, path, QR code or file label.
/// Nothing is persisted or uploaded; the user may copy the report manually.
class OfflineShareDiagnostics {
  OfflineShareDiagnostics({int Function()? elapsedMs})
    : _elapsed = elapsedMs ?? (() => _clock.elapsedMilliseconds);
  static final _clock = Stopwatch()..start();
  final int Function() _elapsed;
  final _events = Queue<String>();
  String? _lastState;
  static const _max = 80;
  static const _knownErrors = {
    'unsupported',
    'wifiDisabled',
    'permissionDenied',
    'locationDisabled',
    'channelUnavailable',
    'invalidConnectionState',
    'systemError',
    'userStopped',
    'receiverUnavailable',
    'groupAlreadyExists',
    'connectionLost',
    'unexpectedRole',
    'unexpectedPeer',
    'connectionTimeout',
    'busy',
    'createFailed',
    'createFailedLocationOff',
    'connectFailed',
    'channelLost',
    'cleanupRequired',
    'sessionBusy',
    'notificationDenied',
    'cleanupFailed',
  };
  static String _safeCode(String? code) => code == null
      ? 'none'
      : _knownErrors.contains(code)
      ? code
      : 'other';
  void _add(String text) {
    if (_events.length >= _max) _events.removeFirst();
    _events.addLast('${_elapsed()}ms $text');
  }

  void state(OfflineP2pState state) {
    // Presence of an endpoint is diagnostic; the endpoint itself is not.
    final text =
        'p2p ${state.phase.name} role=${state.role.name} '
        'supported=${state.supported} wifi=${state.wifiEnabled} '
        'nearby=${state.permissionGranted} location=${state.locationEnabled} '
        'notification=${state.notificationPermissionGranted} foreground=${state.foregroundActive} '
        'group=${state.groupFormed} owner=${state.isGroupOwner} '
        'localAddressReady=${state.localAddress != null} peerCount=${state.peers.length} '
        'clientCount=${state.clientCount.clamp(0, 10000)} error=${_safeCode(state.errorCode)}';
    if (text == _lastState) return;
    _lastState = text;
    _add(text);
  }

  void event(
    ShareDiagnosticEvent event, {
    SharedMediaStartStage? stage,
    SharedLibraryFault? fault,
    SharedIdentityFault? identityPrimary,
    SharedIdentityFault? identityFallback,
    SharedIdentityBackend? identityBackend,
    int? count,
    int? receivedBytes,
    int? totalBytes,
  }) {
    _add(
      [
        event.name,
        if (stage != null) 'stage=${stage.name}',
        if (fault != null) 'fault=${fault.name}',
        if (identityPrimary != null) 'identityPrimary=${identityPrimary.name}',
        if (identityFallback != null)
          'identityFallback=${identityFallback.name}',
        if (identityBackend != null) 'identityBackend=${identityBackend.name}',
        if (count != null) 'count=${count.clamp(0, 10000)}',
        if (receivedBytes != null && receivedBytes >= 0)
          'received=$receivedBytes',
        if (totalBytes != null && totalBytes >= 0) 'total=$totalBytes',
      ].join(' '),
    );
  }

  String report() => [
    '共享影片诊断（本次运行；无地址、配对码、身份、片名、凭据）',
    'playbackLeaseOpened 仅表示连接可读，不代表播放器已输出画面。',
    if (_events.isEmpty) '暂无事件',
    ..._events,
  ].join('\n');
}
