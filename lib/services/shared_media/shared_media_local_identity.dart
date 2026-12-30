import 'dart:isolate';
import 'shared_media_server.dart';
import 'shared_media_local_certificate.dart';

/// Independent in-process cryptographic identity provider. No platform
/// channel, network, installed CA, static key, or persisted credential.
/// Pointy Castle supplies P-256 key generation and ECDSA; only DER framing
/// of the short-lived X.509 certificate and PKCS#8 key is performed here.
abstract final class LocalSharedMediaTlsIdentity {
  static Future<SharedMediaTlsIdentity> generate() async {
    final bytes = await Isolate.run(generateLocalIdentityBytes);
    try {
      final identity = SharedMediaTlsIdentity(
        certificateDer: bytes.$1,
        privateKeyPkcs8: bytes.$2,
        backend: SharedIdentityBackend.localDart,
      );
      try {
        identity.prepare();
        return identity;
      } catch (_) {
        identity.discard();
        rethrow;
      }
    } finally {
      bytes.$2.fillRange(0, bytes.$2.length, 0);
    }
  }
}
