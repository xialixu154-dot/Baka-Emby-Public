/// Transport role is independent from the Wi-Fi Direct group owner: the
/// phone which displays the QR can also be the receiver.
enum OfflineMediaRole { provide, receive }

enum OfflineRolePhase {
  waiting,
  conflict,
  confirming,
  ready,
  cancelled,
  expired,
}

/// State for a single already-authenticated two-device session. No IP, device
/// ID, media path, fingerprint or bearer secret is persisted here. The outer
/// pinned TLS control channel must admit exactly one peer. A fresh session
/// creates a fresh controller; there is no re-use after termination.
class OfflineRoleSession {
  OfflineRoleSession({
    required Duration Function() elapsed,
    this.validFor = const Duration(minutes: 3),
  }) : _elapsed = elapsed,
       _startedAt = elapsed() {
    if (validFor <= Duration.zero) throw ArgumentError('invalid lifetime');
  }

  final Duration Function() _elapsed;
  final Duration _startedAt;
  final Duration validFor;
  OfflineMediaRole? _local, _remote;
  bool _localConfirmed = false, _remoteConfirmed = false, _cancelled = false;
  bool _agreementCommitted = false;
  bool _expired = false;
  int _revision = 0;

  /// Every actual choice change invalidates both confirmations. Wire messages
  /// must carry the current revision; stale confirms never authorize media.
  int get revision => _revision;
  OfflineMediaRole? get local => _local;
  OfflineMediaRole? get remote => _remote;
  bool get hasLocalConfirmation => _localConfirmed;
  bool get hasRemoteConfirmation => _remoteConfirmed;

  OfflineRolePhase get phase {
    if (_cancelled) return OfflineRolePhase.cancelled;
    if (!_agreementCommitted &&
        (_expired || _elapsed() - _startedAt >= validFor)) {
      _expired = true;
      return OfflineRolePhase.expired;
    }
    if (_local == null || _remote == null) return OfflineRolePhase.waiting;
    if (_local == _remote) return OfflineRolePhase.conflict;
    if (_localConfirmed && _remoteConfirmed) return OfflineRolePhase.ready;
    return OfflineRolePhase.confirming;
  }

  bool get canProvide =>
      phase == OfflineRolePhase.ready && local == OfflineMediaRole.provide;
  bool get canReceive =>
      phase == OfflineRolePhase.ready && local == OfflineMediaRole.receive;

  bool _changeAllowed() {
    final current = phase;
    return current != OfflineRolePhase.cancelled &&
        current != OfflineRolePhase.expired &&
        current != OfflineRolePhase.ready;
  }

  bool chooseLocal(OfflineMediaRole value) {
    if (!_changeAllowed()) return false;
    if (_local == value) return true;
    _local = value;
    _invalidate();
    return true;
  }

  /// Called by the QR-owner's control channel only after TLS pin/token,
  /// single-peer and request-size checks. Session revisions are authoritative
  /// on that one endpoint and must be echoed by the second device.
  bool chooseRemote(OfflineMediaRole value, {required int expectedRevision}) {
    if (!_changeAllowed() || expectedRevision != _revision) return false;
    if (_remote == value) return true;
    _remote = value;
    _invalidate();
    return true;
  }

  void _invalidate() {
    _revision++;
    _localConfirmed = false;
    _remoteConfirmed = false;
  }

  bool confirmLocal({required int expectedRevision}) =>
      _confirm(localSide: true, expectedRevision: expectedRevision);
  bool confirmRemote({required int expectedRevision}) =>
      _confirm(localSide: false, expectedRevision: expectedRevision);

  bool _confirm({required bool localSide, required int expectedRevision}) {
    if (expectedRevision != _revision) return false;
    final state = phase;
    if (state == OfflineRolePhase.ready) return true; // idempotent retransmit
    if (state != OfflineRolePhase.confirming) return false;
    if (localSide) {
      _localConfirmed = true;
    } else {
      _remoteConfirmed = true;
    }
    if (_localConfirmed && _remoteConfirmed) _agreementCommitted = true;
    return true;
  }

  void cancel() {
    _cancelled = true;
    _invalidate();
  }

  /// Fixed low-information status safe for UI; never serialize transport data.
  Map<String, Object?> status() => {
    'state': phase.name,
    'revision': revision,
    'local': local?.name,
    'remote': remote?.name,
    'localConfirmed': hasLocalConfirmation,
    'remoteConfirmed': hasRemoteConfirmation,
  };
}
