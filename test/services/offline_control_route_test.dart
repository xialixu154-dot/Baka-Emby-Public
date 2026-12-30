import 'dart:convert';

import 'package:baka/services/offline_share/offline_control_route.dart';
import 'package:baka/services/offline_share/offline_pairing_control.dart';
import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final pin = List.filled(64, 'a').join();
  final token = List.filled(43, 'b').join();
  final payload = {
    'v': 2,
    'kind': 'baka-local-pair-v2',
    'host': '192.168.49.1',
    'port': 43211,
    'fingerprint': pin,
    'token': token,
  };
  const first = OfflineP2pPeer(
    name: 'same',
    address: '02:11:22:33:44:55',
    status: 3,
  );
  const second = OfflineP2pPeer(
    name: 'same',
    address: '02:22:33:44:55:66',
    status: 3,
  );

  test(
    'control QR preserves only valid hints and keeps secrets out of text',
    () {
      final invite = OfflineControlInvite.parse(payload);
      final route = OfflineControlRoute.parse(
        OfflineControlRoute.encode(invite, first.address),
      );
      expect(route.peerHint, first.address);
      expect(route.nonce, pin.substring(0, 32));
      expect(route.toString(), isNot(contains(token)));
      expect(route.toString(), isNot(contains(pin)));
      expect(
        OfflineControlRoute.parse(
          OfflineControlRoute.encode(invite, '02:00:00:00:00:00'),
        ).peerHint,
        isNull,
      );
    },
  );
  test(
    'legacy media QR and invalid public or oversized addresses are rejected',
    () {
      for (final value in [
        jsonEncode({...payload, 'v': 1}),
        jsonEncode({...payload, 'host': '8.8.8.8'}),
        List.filled(4097, 'x').join(),
      ]) {
        expect(
          () => OfflineControlRoute.parse(value),
          throwsA(isA<OfflinePairingException>()),
        );
      }
    },
  );
  test(
    'discovery prefers advertised route, ambiguity requires manual selection',
    () {
      final invite = OfflineControlInvite.parse(payload);
      final route = OfflineControlRoute.parse(
        OfflineControlRoute.encode(invite, first.address),
      );
      expect(
        route.selectPeer(
          const OfflineP2pState(
            phase: OfflineP2pPhase.discovering,
            pairingPeerAddress: '02:22:33:44:55:66',
            peers: [first, second],
          ),
        ),
        second,
      );
      expect(
        route.selectPeer(
          const OfflineP2pState(
            phase: OfflineP2pPhase.discovering,
            peers: [first, first],
          ),
        ),
        isNull,
      );
      expect(route.selectPeer(const OfflineP2pState(peers: [first])), isNull);
    },
  );
  test(
    'correct Wi-Fi Direct owner address is necessary but not authentication',
    () {
      final route = OfflineControlRoute.parse(jsonEncode(payload));
      OfflineP2pState connected(String address, {bool owner = false}) =>
          OfflineP2pState(
            phase: OfflineP2pPhase.connected,
            groupFormed: true,
            isGroupOwner: owner,
            role: owner ? OfflineP2pRole.host : OfflineP2pRole.guest,
            groupOwnerAddress: address,
          );
      expect(route.acceptsConnectedGroup(connected('192.168.49.1')), isTrue);
      expect(route.acceptsConnectedGroup(connected('192.168.49.2')), isFalse);
      expect(
        route.acceptsConnectedGroup(connected('192.168.49.1', owner: true)),
        isFalse,
      );
    },
  );
}
