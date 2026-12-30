import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:baka/services/shared_media/shared_media_local_certificate.dart';

List<int> pem(String label, List<int> bytes) {
  final b = base64Encode(bytes);
  return utf8.encode(
    '-----BEGIN $label-----\n${[for (var i = 0; i < b.length; i += 64) b.substring(i, (i + 64 > b.length) ? b.length : i + 64)].join('\n')}\n-----END $label-----\n',
  );
}

Future<void> main() async {
  // Independent real TLS transport on loopback, no platform/Dart plugin bridge.
  final fingerprints = <String>{};
  for (var i = 0; i < 12; i++) {
    final (cert, key) = await Isolate.run(generateLocalIdentityBytes);
    final pin = sha256.convert(cert).toString();
    if (!fingerprints.add(pin)) throw StateError('repeated identity');
    final secret = pem("PRIVATE KEY", key);
    final context = SecurityContext(withTrustedRoots: false);
    try {
      context.minimumTlsProtocolVersion = TlsProtocolVersion.tls1_2;
      context.useCertificateChainBytes(pem("CERTIFICATE", cert));
      context.usePrivateKeyBytes(secret);
    } finally {
      key.fillRange(0, key.length, 0);
      secret.fillRange(0, secret.length, 0);
    }
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    final sub = server.listen((r) async {
      r.response.write('ready');
      await r.response.close();
    });
    HttpClient client() =>
        HttpClient(context: SecurityContext(withTrustedRoots: false));
    try {
      final valid = client()
        ..badCertificateCallback = (c, h, p) =>
            sha256.convert(c.der).toString() == pin;
      try {
        final res = await (await valid.getUrl(
          Uri.parse('https://127.0.0.1:${server.port}/'),
        )).close();
        if (await utf8.decoder.bind(res).join() != 'ready')
          throw StateError('bad body');
      } finally {
        valid.close(force: true);
      }
      final invalid = client()
        ..badCertificateCallback = (c, h, p) =>
            sha256.convert(c.der).toString() == List.filled(64, '0').join();
      try {
        var denied = false;
        try {
          await (await invalid.getUrl(
            Uri.parse('https://127.0.0.1:${server.port}/'),
          )).close();
        } on HandshakeException {
          denied = true;
        }
        if (!denied) throw StateError('wrong pin accepted');
      } finally {
        invalid.close(force: true);
      }
    } finally {
      await server.close(force: true);
      await sub.cancel();
    }
  }
  print(
    '12 fresh identities, 12 pinned TLS handshakes, 12 wrong-pin rejected.',
  );
}
