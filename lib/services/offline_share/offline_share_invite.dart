import 'dart:convert';
import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:baka/sharing/shared_library_client.dart';

/// The Wi-Fi device address and DNS-SD instance are ephemeral routing hints.
/// Only the scanned TLS certificate pin and bearer token authorize the host.
class OfflineShareInvite {
  OfflineShareInvite._(this.pairing, this.peerHint);
  final SharedLibraryPairing pairing;
  final String? peerHint;
  String get nonce => pairing.fingerprint.substring(0, 32);
  static String? validPeerAddress(Object? value) {
    if (value is! String ||
        !RegExp(r'^[a-f0-9]{2}(:[a-f0-9]{2}){5}$', caseSensitive: false).hasMatch(value)) return null;
    final address = value.toLowerCase();
    if (const {'02:00:00:00:00:00','00:00:00:00:00:00','ff:ff:ff:ff:ff:ff'}.contains(address) ||
        int.parse(address.substring(0,2),radix:16).isOdd) return null;
    return address;
  }
  factory OfflineShareInvite.parse(String value) {
    if (value.length > 4096) throw const FormatException('无效配对码');
    final decoded = jsonDecode(value);
    if (decoded is! Map) throw const FormatException('无效配对码');
    return OfflineShareInvite._(SharedLibraryPairing.fromJson(decoded),validPeerAddress(decoded['peerHint']));
  }
  static String encode(Map<String,dynamic> pairing,String? peerAddress) =>
      jsonEncode({...pairing,if(validPeerAddress(peerAddress) case final hint?) 'peerHint':hint});
  OfflineP2pPeer? selectPeer(OfflineP2pState state) {
    if(state.phase != OfflineP2pPhase.discovering) return null;
    final advertised=validPeerAddress(state.pairingPeerAddress);
    for(final candidate in [advertised,peerHint]){
      if(candidate==null)continue;
      final matches=state.peers.where((peer)=>validPeerAddress(peer.address)==candidate);
      if(matches.length==1)return matches.single;
    }
    return null;
  }
  bool acceptsConnectedGroup(OfflineP2pState state)=>state.guestConnected && state.groupOwnerAddress==pairing.host;
  @override String toString()=>'OfflineShareInvite(保密)';
}
