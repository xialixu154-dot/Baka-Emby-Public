import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'shared_media_server.dart';

/// Android JCA creates a fresh local identity on demand without network calls,
/// persistent private keys, a shared secret or bundled certificates.
abstract final class AndroidSharedMediaTlsIdentity {
  static const _channel = MethodChannel('baka/shared_media_tls');
  static Future<SharedMediaTlsIdentity> generate() async {
    final result = await _channel.invokeMapMethod<String, dynamic>('generate');
    if (result == null ||
        result['certificateDer'] is! Uint8List ||
        result['privateKeyPkcs8'] is! Uint8List) {
      throw const FormatException('无法创建本机加密身份');
    }
    final key = result['privateKeyPkcs8'] as Uint8List;
    try {
      return SharedMediaTlsIdentity(
        certificateDer: result['certificateDer'] as Uint8List,
        privateKeyPkcs8: key,
      );
    } finally {
      key.fillRange(0, key.length, 0);
    }
  }
}
