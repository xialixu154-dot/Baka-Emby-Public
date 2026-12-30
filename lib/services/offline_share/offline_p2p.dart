import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum OfflineP2pPhase {
  idle,
  discovering,
  creating,
  connecting,
  connected,
  disconnecting,
  error,
}

enum OfflineP2pRole { none, host, guest }

/// User-visible messages from fixed native reason codes. No raw system text
/// or addresses are displayed, and the app never enables system settings.
String? offlineP2pErrorMessage(String? code) => switch (code) {
  null => null,
  'locationDisabled' => '请打开系统位置信息，再点重试。手机直连无需互联网，本应用不读取 GPS。',
  'createFailedLocationOff' => '建立直连组失败，系统位置信息未开启。请打开后重试。',
  'wifiDisabled' => '请开启 Wi-Fi 功能，不必连接路由器',
  'permissionDenied' => '请允许附近设备权限，才能建立手机直连',
  'busy' => '系统 Wi-Fi 直连暂时忙，请稍后重试',
  'createFailed' => '系统拒绝建立直连组，请停止共享后重新连接',
  'connectFailed' => '系统未能连接对方手机，请重新配对',
  'groupAlreadyExists' => '系统已有直连组，请先结束原连接再重试',
  'unsupported' => '这台设备不支持 Wi-Fi 直连',
  'channelUnavailable' || 'channelLost' => '手机直连服务暂不可用，请重试',
  'cleanupRequired' || 'cleanupFailed' => '原直连组尚未释放，请稍后重试',
  'connectionTimeout' => '直连等待超时，请重新配对',
  _ => '手机直连暂时不可用，请重试',
};

@immutable
class OfflineP2pPeer {
  const OfflineP2pPeer({
    required this.name,
    required this.address,
    required this.status,
  });
  final String name, address;
  final int status;

  static OfflineP2pPeer? fromMap(Object? value) {
    if (value is! Map) return null;
    final address = value['address'];
    if (address is! String ||
        !RegExp(
          r'^[0-9a-f]{2}(:[0-9a-f]{2}){5}$',
          caseSensitive: false,
        ).hasMatch(address)) {
      return null;
    }
    final name = value['name'];
    return OfflineP2pPeer(
      name: name is String ? name : '',
      address: address.toLowerCase(),
      status: value['status'] is int ? value['status'] as int : -1,
    );
  }
}

/// Session-scoped native state only. Never persist peer names, addresses or
/// credentials. CONNECTED requires confirmed group info and owner endpoint,
/// not an accepted discover/connect/createGroup request.
@immutable
class OfflineP2pState {
  const OfflineP2pState({
    this.revision = -1,
    this.receiveStopRevision = 0,
    this.phase = OfflineP2pPhase.idle,
    this.role = OfflineP2pRole.none,
    this.supported = false,
    this.wifiEnabled = false,
    this.permissionGranted = false,
    this.locationEnabled = false,
    this.notificationPermissionGranted = false,
    this.foregroundActive = false,
    this.discoveryActive = false,
    this.groupFormed = false,
    this.isGroupOwner = false,
    this.groupOwnerAddress,
    this.groupOwnerName,
    this.groupOwnerDeviceAddress,
    this.pairingPeerAddress,
    this.groupInterface,
    this.localAddress,
    this.peers = const [],
    this.connectedPeers = const [],
    this.clientCount = 0,
    this.errorCode,
  });

  final int revision, clientCount, receiveStopRevision;
  final OfflineP2pPhase phase;
  final OfflineP2pRole role;
  final bool supported,
      wifiEnabled,
      permissionGranted,
      locationEnabled,
      notificationPermissionGranted,
      foregroundActive,
      discoveryActive,
      groupFormed,
      isGroupOwner;
  final String? groupOwnerAddress,
      groupOwnerName,
      groupOwnerDeviceAddress,
      pairingPeerAddress,
      groupInterface,
      localAddress,
      errorCode;
  final List<OfflineP2pPeer> peers, connectedPeers;

  bool get connected =>
      phase == OfflineP2pPhase.connected &&
      groupFormed &&
      groupOwnerAddress != null;
  bool get hostReady =>
      connected && role == OfflineP2pRole.host && isGroupOwner;
  bool get guestConnected =>
      connected && role == OfflineP2pRole.guest && !isGroupOwner;

  factory OfflineP2pState.fromMap(Map value) {
    String? string(String key) {
      final item = value[key];
      return item is String && item.trim().isNotEmpty ? item : null;
    }

    List<OfflineP2pPeer> peerList(String key) {
      final raw = value[key];
      if (raw is! List) return const [];
      return List.unmodifiable(
        raw.map(OfflineP2pPeer.fromMap).whereType<OfflineP2pPeer>(),
      );
    }

    var phase =
        OfflineP2pPhase.values
            .where((v) => v.name == value['phase'])
            .firstOrNull ??
        OfflineP2pPhase.error;
    final role =
        OfflineP2pRole.values
            .where((v) => v.name == value['role'])
            .firstOrNull ??
        OfflineP2pRole.none;
    final addr = string('groupOwnerAddress');
    final formed = value['groupFormed'] == true;
    final owner = value['isGroupOwner'] == true;
    String? error = string('errorCode');
    if (phase == OfflineP2pPhase.connected &&
        (!formed ||
            addr == null ||
            role == OfflineP2pRole.none ||
            owner != (role == OfflineP2pRole.host))) {
      phase = OfflineP2pPhase.error;
      error = 'invalidConnectionState';
    }
    final connected = phase == OfflineP2pPhase.connected;
    return OfflineP2pState(
      revision: value['revision'] is int ? value['revision'] as int : -1,
      receiveStopRevision: value['receiveStopRevision'] is int
          ? value['receiveStopRevision'] as int
          : 0,
      phase: phase,
      role: role,
      supported: value['supported'] == true,
      wifiEnabled: value['wifiEnabled'] == true,
      permissionGranted: value['permissionGranted'] == true,
      locationEnabled: value['locationEnabled'] == true,
      notificationPermissionGranted:
          value['notificationPermissionGranted'] == true,
      foregroundActive: value['foregroundActive'] == true,
      discoveryActive: value['discoveryActive'] == true,
      groupFormed: connected && formed,
      isGroupOwner: connected && owner,
      groupOwnerAddress: connected ? addr : null,
      groupOwnerName: connected ? string('groupOwnerName') : null,
      groupOwnerDeviceAddress: connected
          ? string('groupOwnerDeviceAddress')
          : null,
      groupInterface: connected ? string('groupInterface') : null,
      localAddress: connected ? string('localAddress') : null,
      pairingPeerAddress: string('pairingPeerAddress'),
      peers: peerList('peers'),
      connectedPeers: connected ? peerList('connectedPeers') : const [],
      clientCount: connected && owner && value['clientCount'] is int
          ? value['clientCount'] as int
          : 0,
      errorCode: error,
    );
  }
}

typedef OfflineP2pInvoke =
    Future<Object?> Function(String method, Map<String, Object?>? arguments);

/// Android Wi-Fi Direct transport only. No Internet, router, hotspot or
/// process-wide route binding. The caller must explicitly start a group,
/// discover/select a peer and disconnect on leaving the sharing feature.
class OfflineP2p {
  OfflineP2p._({
    required OfflineP2pInvoke invoke,
    required Stream<Object?> nativeEvents,
    required bool platformSupported,
  }) : _invoke = invoke,
       _nativeEvents = nativeEvents,
       _platformSupported = platformSupported,
       _state = OfflineP2pState(supported: platformSupported);

  static const _method = MethodChannel('baka/offline_p2p');
  static const _event = EventChannel('baka/offline_p2p_events');
  static final instance = OfflineP2p._(
    invoke: (method, args) => _method.invokeMethod<Object?>(method, args),
    nativeEvents: _event.receiveBroadcastStream(),
    platformSupported:
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
  );

  @visibleForTesting
  factory OfflineP2p.testing({
    required OfflineP2pInvoke invoke,
    required Stream<Object?> nativeEvents,
    bool platformSupported = true,
  }) => OfflineP2p._(
    invoke: invoke,
    nativeEvents: nativeEvents,
    platformSupported: platformSupported,
  );

  final OfflineP2pInvoke _invoke;
  final Stream<Object?> _nativeEvents;
  final bool _platformSupported;
  final _changes = StreamController<OfflineP2pState>.broadcast();
  StreamSubscription<Object?>? _subscription;
  OfflineP2pState _state;
  int _commandRevision = 0;
  bool _disposed = false;

  OfflineP2pState get state => _state;

  Stream<OfflineP2pState> get states {
    _listen();
    return _changes.stream;
  }

  void _listen() {
    if (_disposed || !_platformSupported || _subscription != null) return;
    _subscription = _nativeEvents.listen(
      _accept,
      onError: (Object _) => _failed('channelUnavailable'),
    );
  }

  void _accept(Object? value) {
    if (_disposed || value is! Map) return;
    final next = OfflineP2pState.fromMap(value);
    // A MethodChannel response may arrive after the corresponding event
    // stream has already reported a newer state. Never regress to it.
    if (next.revision < _state.revision) return;
    _state = next;
    _changes.add(next);
  }

  void _failed(String code, {bool unsupported = false}) {
    if (_disposed) return;
    _state = OfflineP2pState(
      revision: _state.revision,
      receiveStopRevision: _state.receiveStopRevision,
      phase: OfflineP2pPhase.error,
      supported: !unsupported && _state.supported,
      wifiEnabled: _state.wifiEnabled,
      permissionGranted: _state.permissionGranted,
      locationEnabled: _state.locationEnabled,
      notificationPermissionGranted: _state.notificationPermissionGranted,
      errorCode: code,
    );
    _changes.add(_state);
  }

  Future<OfflineP2pState> _command(
    String method, [
    Map<String, Object?>? args,
  ]) async {
    if (_disposed) return _state;
    if (!_platformSupported) {
      _failed('unsupported', unsupported: true);
      return _state;
    }
    _listen();
    final token = ++_commandRevision;
    try {
      _accept(await _invoke(method, args));
    } on MissingPluginException {
      if (token == _commandRevision) _failed('unsupported', unsupported: true);
    } on PlatformException catch (error) {
      if (token == _commandRevision) {
        final code = RegExp(r'^[a-zA-Z0-9_]{1,64}$').hasMatch(error.code)
            ? error.code
            : 'systemError';
        _failed(code);
      }
    } catch (_) {
      if (token == _commandRevision) _failed('systemError');
    }
    return _state;
  }

  Future<OfflineP2pState> refresh() => _command('refresh');
  Future<OfflineP2pState> requestPermissions() =>
      _command('requestPermissions');
  Future<OfflineP2pState> requestNotificationPermission() =>
      _command('requestNotificationPermission');
  Future<OfflineP2pState> createGroup() => _command('createGroup');
  Future<OfflineP2pState> advertisePairing(String nonce) =>
      _command('advertisePairing', {'pairingNonce': nonce});
  Future<OfflineP2pState> discoverPeers({String? pairingNonce}) => _command(
    'discoverPeers',
    pairingNonce == null ? null : {'pairingNonce': pairingNonce},
  );
  Future<OfflineP2pState> connect(String deviceAddress) =>
      _command('connect', {'deviceAddress': deviceAddress});
  Future<OfflineP2pState> beginReceive() => _command('beginReceive');
  Future<OfflineP2pState> endReceive() => _command('endReceive');
  Future<OfflineP2pState> beginProvide() => _command('beginProvide');
  Future<OfflineP2pState> endProvide() => _command('endProvide');
  Future<int> availableBytes(String path) async {
    if (_disposed || !_platformSupported) return -1;
    try {
      final result = await _invoke('availableBytes', {'path': path});
      return result is int && result >= 0 ? result : -1;
    } catch (_) {
      return -1;
    }
  }

  Future<OfflineP2pState> disconnect() => _command('disconnect');

  /// The singleton should live for the app lifetime. Leaving a share should
  /// call disconnect rather than destroying the singleton.
  @visibleForTesting
  Future<void> dispose({bool disconnectSession = true}) async {
    if (_disposed) return;
    if (disconnectSession) await disconnect();
    _disposed = true;
    await _subscription?.cancel();
    await _changes.close();
  }
}
