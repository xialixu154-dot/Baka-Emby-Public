import 'dart:io';
import 'dart:typed_data';

import 'package:baka/services/offline_share/offline_pairing_control.dart';
import 'package:baka/services/shared_media/shared_media_android.dart';
import 'package:baka/services/shared_media/shared_media_server.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// The widget binding installs a fake 400-only HttpClient globally. Restore
// the standard Dart client only inside this explicit loopback TLS test zone.
class _LoopbackOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const dedicated = MethodChannel('baka/shared_media_tls');
  const established = MethodChannel('baka/offline_p2p');
  late Directory root;
  int id = 0;

  Future<void> process(String executable, List<String> args) async {
    final r = await Process.run(executable, args);
    if (r.exitCode != 0) throw StateError('JCA fixture failed');
  }

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('baka-identity-compat');
    await process('javac', [
      '-d',
      root.path,
      'android/app/src/main/java/ani/baka/SharedMediaTlsIdentity.java',
      'tools/SharedMediaTlsIdentityFixture.java',
      'tools/SharedMediaTlsIdentityFallbackFixture.java',
    ]);
    await process('java', [
      '-cp',
      root.path,
      'ani.baka.SharedMediaTlsIdentityFallbackFixture',
    ]);
  });
  tearDownAll(() => root.delete(recursive: true));
  tearDown(() {
    messenger.setMockMethodCallHandler(dedicated, null);
    messenger.setMockMethodCallHandler(established, null);
  });

  Future<Map<String, Object>> fixture(String algorithm) async {
    final cert = File('${root.path}/${++id}.der');
    final key = File('${root.path}/$id.key');
    await process('java', [
      '-cp',
      root.path,
      'SharedMediaTlsIdentityFixture',
      cert.path,
      key.path,
      algorithm,
    ]);
    try {
      return {
        'certificateDer': await cert.readAsBytes(),
        'privateKeyPkcs8': await key.readAsBytes(),
      };
    } finally {
      await cert.delete();
      await key.delete();
    }
  }

  Future<void> join(SharedMediaTlsIdentity identity) =>
      HttpOverrides.runWithHttpOverrides(() async {
        final server = await OfflinePairingControlServer.start(
          groupOwnerAddress: InternetAddress.loopbackIPv4,
          identity: identity,
          allowLoopbackForTesting: true,
        );
        final client = OfflinePairingControlClient(
          server.invite,
          allowLoopbackForTesting: true,
        );
        try {
          final state = await client.call('join');
          expect(state['code'], server.confirmationCode);
          expect(() => identity.consume(), throwsStateError);
        } finally {
          client.close();
          await server.stop();
        }
      }, _LoopbackOverrides());

  test(
    'real EC identity through dedicated channel binds and pairs once',
    () async {
      final generated = await fixture('ec');
      messenger.setMockMethodCallHandler(dedicated, (call) async {
        expect(call.method, 'generate');
        return generated;
      });
      await join(await AndroidSharedMediaTlsIdentity.generate());
    },
  );

  test(
    'missing dedicated channel recovers via established P2P channel and real RSA',
    () async {
      final generated = await fixture('rsa');
      messenger.setMockMethodCallHandler(established, (call) async {
        expect(call.method, 'generateTlsIdentity');
        return generated;
      });
      await join(await AndroidSharedMediaTlsIdentity.generate());
    },
  );

  test(
    'invalid TLS key material retries real fresh RSA once, still pinned TLS',
    () async {
      final generated = await fixture('rsa');
      final methods = <String>[];
      messenger.setMockMethodCallHandler(dedicated, (call) async {
        methods.add(call.method);
        return call.method == 'generate'
            ? {
                'certificateDer': Uint8List.fromList([1, 2, 3]),
                'privateKeyPkcs8': Uint8List.fromList([4, 5, 6]),
              }
            : generated;
      });
      await join(await AndroidSharedMediaTlsIdentity.generate());
      expect(methods, ['generate', 'generateRsa']);
    },
  );

  test(
    'native failure classifications are bounded and no retry loops',
    () async {
      final methods = <String>[];
      messenger.setMockMethodCallHandler(dedicated, (call) async {
        methods.add(call.method);
        throw PlatformException(
          code: 'identity_failed',
          message: 'private raw string',
          details: {
            'primary': 'keyGeneration',
            'fallback': 'private raw string',
          },
        );
      });
      await expectLater(
        AndroidSharedMediaTlsIdentity.generate(),
        throwsA(
          isA<SharedMediaIdentityException>()
              .having(
                (e) => e.primary,
                'primary',
                SharedIdentityFault.keyGeneration,
              )
              .having(
                (e) => e.fallback,
                'fallback',
                SharedIdentityFault.platformFailure,
              ),
        ),
      );
      expect(methods, ['generate']);
    },
  );
}
