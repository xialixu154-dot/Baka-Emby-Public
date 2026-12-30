import 'dart:convert';
import 'dart:io';

import 'package:baka/services/offline_share/offline_pairing_control.dart';
import 'package:baka/services/offline_share/offline_pairing_roles.dart';
import 'package:baka/services/shared_media/shared_media_server.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory fixture;
  final token = base64Url.encode(List.filled(32, 1)).replaceAll('=', '');
  Future<void> process(String cmd, List<String> arguments) async {
    final r = await Process.run(cmd, arguments);
    if (r.exitCode != 0) throw StateError('fixture generation failed');
  }

  setUpAll(() async {
    fixture = await Directory.systemTemp.createTemp('baka-control-test');
    await process('javac', [
      '-d',
      fixture.path,
      'android/app/src/main/java/ani/baka/SharedMediaTlsIdentity.java',
      'tools/SharedMediaTlsIdentityFixture.java',
    ]);
  });
  tearDownAll(() => fixture.delete(recursive: true));
  Future<SharedMediaTlsIdentity> identity() async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final cert = File('${fixture.path}/$stamp.der');
    final key = File('${fixture.path}/$stamp.key');
    await process('java', [
      '-cp',
      fixture.path,
      'SharedMediaTlsIdentityFixture',
      cert.path,
      key.path,
    ]);
    try {
      return SharedMediaTlsIdentity(
        certificateDer: await cert.readAsBytes(),
        privateKeyPkcs8: await key.readAsBytes(),
      );
    } finally {
      await cert.delete();
      await key.delete();
    }
  }

  Future<OfflinePairingControlServer> start() async {
    final s = await OfflinePairingControlServer.start(
      groupOwnerAddress: InternetAddress.loopbackIPv4,
      identity: await identity(),
      allowLoopbackForTesting: true,
    );
    addTearDown(s.stop);
    return s;
  }

  OfflinePairingControlClient peer(OfflineControlInvite invite) {
    final client = OfflinePairingControlClient(
      invite,
      allowLoopbackForTesting: true,
    );
    addTearDown(client.close);
    return client;
  }

  SharedMediaPairing descriptor({
    String host = '127.0.0.1',
    int port = 32124,
  }) => SharedMediaPairing(
    host: host,
    port: port,
    fingerprint: List.filled(64, 'b').join(),
    token: token,
    allowLoopbackForTesting: true,
  );

  test(
    'TLS control starts without files, owner provides only after mutual confirmation',
    () async {
      final server = await start();
      final client = peer(server.invite);
      final joined = await client.call('join');
      expect(joined['code'], server.confirmationCode);
      expect(joined['media'], isNull);
      expect(
        server.invite.toString(),
        isNot(contains(server.invite.toJson()['token']!)),
      );
      expect(
        () => OfflineControlInvite.parse({
          ...server.invite.toJson(),
          'v': 1,
        }, allowLoopbackForTesting: true),
        throwsA(isA<OfflinePairingException>()),
      );
      server.chooseLocal(OfflineMediaRole.provide);
      var state = await client.call('status');
      state = await client.call(
        'choose',
        revision: state['revision'] as int,
        role: OfflineMediaRole.receive,
      );
      final rev = state['revision'] as int;
      expect(server.publishLocalMedia(descriptor()), false);
      state = await client.call('confirm', revision: rev);
      expect(client.canReceive, false);
      expect(client.receivedMedia(state), isNull);
      expect(server.confirmLocal(rev), true);
      expect(server.publishLocalMedia(descriptor()), true);
      state = await client.call('status');
      expect(client.canReceive, true);
      expect(client.receivedMedia(state)?.port, 32124);
      final second = peer(server.invite);
      await expectLater(
        second.call('join'),
        throwsA(isA<OfflinePairingException>()),
      );
      final incorrect = OfflineControlInvite.parse({
        ...server.invite.toJson(),
        'fingerprint': List.filled(64, 'f').join(),
      }, allowLoopbackForTesting: true);
      await expectLater(
        peer(incorrect).call('join'),
        throwsA(isA<OfflinePairingException>()),
      );
    },
  );

  test(
    'QR scanner provides, conflict and spoofed address denied, cancellation revokes',
    () async {
      final server = await start();
      final client = peer(server.invite);
      await client.call('join');
      server.chooseLocal(OfflineMediaRole.receive);
      var state = await client.call('status');
      state = await client.call(
        'choose',
        revision: state['revision'] as int,
        role: OfflineMediaRole.receive,
      );
      expect(state['state'], 'conflict');
      state = await client.call(
        'choose',
        revision: state['revision'] as int,
        role: OfflineMediaRole.provide,
      );
      final rev = state['revision'] as int;
      await expectLater(
        client.call('media', revision: rev, descriptor: descriptor()),
        throwsA(isA<OfflinePairingException>()),
      );
      server.confirmLocal(rev);
      await client.call('confirm', revision: rev);
      expect(client.canProvide, true);
      final rejected = await client.call(
        'media',
        revision: rev,
        descriptor: descriptor(host: '192.168.49.99'),
      );
      expect(rejected['mediaAccepted'], false);
      expect(server.remoteMedia, isNull);
      final accepted = await client.call(
        'media',
        revision: rev,
        descriptor: descriptor(),
      );
      expect(accepted['mediaAccepted'], true);
      expect(server.remoteMedia?.port, 32124);
      await client.call('cancel');
      expect(server.remoteMedia, isNull);
    },
  );
}
