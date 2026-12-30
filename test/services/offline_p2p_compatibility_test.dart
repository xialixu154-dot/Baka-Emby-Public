import 'dart:io';
import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:baka/services/offline_share/offline_share_diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'native host gate scopes location requirement and preserves busy or unsupported',
    () async {
      final dir = await Directory.systemTemp.createTemp('baka-p2p-compat');
      try {
        final compile = await Process.run('javac', [
          '-d',
          dir.path,
          'android/app/src/main/java/ani/baka/OfflineP2pCompatibility.java',
          'tools/OfflineP2pCompatibilityFixture.java',
        ]);
        expect(
          compile.exitCode,
          0,
          reason: 'native compatibility fixture compile',
        );
        final run = await Process.run('java', [
          '-cp',
          dir.path,
          'OfflineP2pCompatibilityFixture',
        ]);
        expect(run.exitCode, 0, reason: 'native compatibility fixture');
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
  test('system group creation codes are precise, redacted, and actionable', () {
    for (final code in ['createFailed', 'createFailedLocationOff', 'busy']) {
      final state = OfflineP2pState.fromMap({
        'phase': 'error',
        'role': 'none',
        'supported': true,
        'wifiEnabled': true,
        'permissionGranted': true,
        'locationEnabled': false,
        'errorCode': code,
      });
      final diag = OfflineShareDiagnostics()..state(state);
      expect(diag.report(), contains('error=$code'));
    }
    expect(offlineP2pErrorMessage('locationDisabled'), contains('位置信息'));
    expect(offlineP2pErrorMessage('createFailedLocationOff'), contains('位置信息'));
    expect(offlineP2pErrorMessage('busy'), contains('忙'));
    expect(
      offlineP2pErrorMessage('private exception'),
      isNot(contains('private exception')),
    );
  });
}
