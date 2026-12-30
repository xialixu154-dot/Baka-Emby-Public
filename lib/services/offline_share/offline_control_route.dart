import 'dart:convert';

import 'offline_pairing_control.dart';
import 'offline_p2p.dart';
import 'offline_share_invite.dart';

/// Native Wi-Fi Direct discovery hints are never used as authentication.
class OfflineControlRoute {
  const OfflineControlRoute._(this.invite, this.peerHint);

  final OfflineControlInvite invite;
  final String? peerHint;
  String get nonce => invite.fingerprint.substring(0, 32);

  factory OfflineControlRoute.parse(String value) {
    if (value.length > 4096) throw const OfflinePairingException();
    try {
      final raw = jsonDecode(value);
      if (raw is! Map) throw const OfflinePairingException();
      return OfflineControlRoute._(
        OfflineControlInvite.parse(raw),
        OfflineShareInvite.validPeerAddress(raw['peerHint']),
      );
    } catch (_) {
      throw const OfflinePairingException();
    }
  }

  static String encode(OfflineControlInvite invite, String? peerAddress) =>
      jsonEncode({
        ...invite.toJson(),
        if (OfflineShareInvite.validPeerAddress(peerAddress) case final hint?)
          'peerHint': hint,
      });

  OfflineP2pPeer? selectPeer(OfflineP2pState state) {
    if (state.phase != OfflineP2pPhase.discovering) return null;
    for (final candidate in [
      OfflineShareInvite.validPeerAddress(state.pairingPeerAddress),
      peerHint,
    ]) {
      if (candidate == null) continue;
      final matches = state.peers.where(
        (peer) =>
            OfflineShareInvite.validPeerAddress(peer.address) == candidate,
      );
      if (matches.length == 1) return matches.single;
    }
    return null;
  }

  bool acceptsConnectedGroup(OfflineP2pState state) =>
      state.guestConnected && state.groupOwnerAddress == invite.host;

  @override
  String toString() => 'OfflineControlRoute(保密)';
}
