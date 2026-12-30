import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:baka/services/offline_share/offline_share_diagnostics.dart';
import 'package:baka/services/shared_media/shared_media_server.dart';
import 'package:baka/sharing/shared_library_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'session diagnostics are bounded, deduplicated and redact every peer identity',
    () {
      int time = 0;
      final d = OfflineShareDiagnostics(elapsedMs: () => ++time);
      const state = OfflineP2pState(
        phase: OfflineP2pPhase.connected,
        role: OfflineP2pRole.host,
        groupFormed: true,
        isGroupOwner: true,
        groupOwnerName: 'PRIVATE_PEER',
        groupOwnerAddress: '192.168.49.1',
        groupOwnerDeviceAddress: '02:11:22:33:44:55',
        localAddress: '192.168.49.1',
        errorCode: 'Bearer PRIVATE_TOKEN',
        peers: [
          OfflineP2pPeer(
            name: 'PRIVATE_NAME',
            address: '00:11:22:33:44:66',
            status: 1,
          ),
        ],
      );
      d.state(state);
      d.state(state);
      d.event(
        ShareDiagnosticEvent.controlFailure,
        stage: SharedMediaStartStage.identity,
        identityPrimary: SharedIdentityFault.keyGeneration,
        identityFallback: SharedIdentityFault.certificateParse,
      );
      d.event(
        ShareDiagnosticEvent.receiveFailure,
        fault: SharedLibraryFault.sourceDigest,
        receivedBytes: 4096,
        totalBytes: 8192,
      );
      final report = d.report();
      for (final s in [
        'PRIVATE',
        '192.168.49.1',
        '02:11:22:33:44:55',
        '00:11:22:33:44:66',
        'Bearer',
      ]) {
        expect(report, isNot(contains(s)));
      }
      expect(RegExp(r'\bp2p connected\b').allMatches(report).length, 1);
      expect(report, contains('localAddressReady=true'));
      expect(report, contains('error=other'));
      expect(
        report,
        contains(
          'stage=identity identityPrimary=keyGeneration identityFallback=certificateParse',
        ),
      );
      expect(report, contains('fault=sourceDigest received=4096 total=8192'));
      for (var i = 0; i < 100; i++) {
        d.event(ShareDiagnosticEvent.libraryReady, count: i);
      }
      expect(d.report().split('\n').length, 82);
      expect(d.report(), isNot(contains('controlFailure')));
    },
  );
}
