import 'dart:io';

import 'package:baka/core/network_service.dart';
import 'package:ech_http/ech_http.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  test('ordinary media fallback cannot change enabled privacy options', () {
    final original = NetworkService.settings;
    addTearDown(() => NetworkService.settings = original);
    for (final settings in [
      const NetworkSettings(dohEnabled: true),
      const NetworkSettings(echEnabled: true),
      const NetworkSettings(dohEnabled: true, echEnabled: true),
    ]) {
      NetworkService.settings = settings;
      expect(
        NetworkService.createMediaFallbackClient(
          Uri.parse('https://cdn.example.net/video'),
        ),
        isNull,
      );
    }
    NetworkService.settings = const NetworkSettings();
    expect(
      NetworkService.createMediaFallbackClient(
        Uri.parse('http://cdn.example.net/video'),
      ),
      isNull,
    );
  });

  test('native HTTP backend streams real TLS Range bytes and rejects untrusted certificate', () async {
    // Generate a disposable certificate only for this private loopback fixture.
    // Production never supplies trustedRootsPem and keeps the bundled CA checks.
    final dir = await Directory.systemTemp.createTemp('baka-native-tls-');
    addTearDown(() => dir.delete(recursive: true));
    final cert = '${dir.path}/cert.pem';
    final key = '${dir.path}/key.pem';
    final openssl = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-sha256',
      '-nodes',
      '-days',
      '2',
      '-subj',
      '/CN=localhost',
      '-addext',
      'subjectAltName=DNS:localhost,IP:127.0.0.1',
      '-keyout',
      key,
      '-out',
      cert,
    ]);
    expect(openssl.exitCode, 0);
    final context = SecurityContext()
      ..useCertificateChain(cert)
      ..usePrivateKey(key);
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    addTearDown(() => server.close(force: true));
    var received = 0;
    server.listen(
      (request) async {
        received++;
        expect(request.headers.value('range'), 'bytes=4-5');
        expect(request.headers.value('accept-encoding'), 'identity');
        expect(request.headers.value('authorization'), isNull);
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes 4-5/8');
        request.response.contentLength = 2;
        request.response.add([4, 5]);
        await request.response.close();
      },
      onError: (Object _) {
        // The intentionally untrusted handshake can be rejected by the server.
      },
    );
    final uri = Uri.parse('https://127.0.0.1:${server.port}/file');
    http.Request range() => http.Request('GET', uri)
      ..followRedirects = false
      ..headers.addAll({'Range': 'bytes=4-5', 'Accept-Encoding': 'identity'});
    final strict = NetworkService.createMediaFallbackClient(uri)!;
    expect(strict, isA<EchClient>());
    addTearDown(strict.close);
    await expectLater(strict.send(range()), throwsA(anything));
    expect(received, 0);
    final trusted = EchClient(
      trustedRootsPem: await File(cert).readAsString(),
      autoUncompress: false,
      connectTimeout: const Duration(seconds: 5),
    );
    addTearDown(trusted.close);
    final reply = await trusted.send(range());
    expect(reply.statusCode, 206);
    expect(reply.headers['content-range'], 'bytes 4-5/8');
    expect(await reply.stream.toBytes(), [4, 5]);
    expect(received, 1);
  }, timeout: const Timeout(Duration(seconds: 30)));
}
