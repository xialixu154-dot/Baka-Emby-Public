import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'shared_media_server.dart';
import 'shared_media_local_identity.dart';

/// Android JCA produces a fresh EC identity, with RSA compatibility fallback.
/// No stored private key, external network or plaintext transport is used.
abstract final class AndroidSharedMediaTlsIdentity {
  static const _channel = MethodChannel('baka/shared_media_tls');
  static const _control = MethodChannel('baka/offline_p2p');

  static SharedIdentityFault _fault(Object? value) => value == null
      ? SharedIdentityFault.notAttempted
      : SharedIdentityFault.values.where((f) => f.name == value).firstOrNull ??
            SharedIdentityFault.platformFailure;

  static SharedMediaIdentityException _failure(Object error) {
    if (error is SharedMediaIdentityException) return error;
    if (error is MissingPluginException) {
      return const SharedMediaIdentityException(
        SharedIdentityFault.platformUnavailable,
        SharedIdentityFault.notAttempted,
      );
    }
    if (error is PlatformException && error.details is Map) {
      final details = error.details as Map;
      return SharedMediaIdentityException(
        _fault(details['primary']),
        _fault(details['fallback']),
      );
    }
    return const SharedMediaIdentityException(
      SharedIdentityFault.platformFailure,
      SharedIdentityFault.notAttempted,
    );
  }

  static Future<Map<String, dynamic>?> _native(bool rsaOnly) async {
    try {
      return await _channel.invokeMapMethod<String, dynamic>(
        rsaOnly ? 'generateRsa' : 'generate',
      );
    } on MissingPluginException {
      // The existing P2P method channel uses the same secure native generator.
      // This only addresses Flutter engine registration, not radio setup.
      return _control.invokeMapMethod<String, dynamic>(
        rsaOnly ? 'generateTlsIdentityRsa' : 'generateTlsIdentity',
      );
    }
  }

  static Future<SharedMediaTlsIdentity> _attempt(bool rsaOnly) async {
    final result = await _native(rsaOnly);
    final key = result?['privateKeyPkcs8'];
    SharedMediaTlsIdentity? identity;
    try {
      if (result?['certificateDer'] is! Uint8List || key is! Uint8List) {
        throw const SharedMediaIdentityException(
          SharedIdentityFault.invalidPayload,
          SharedIdentityFault.notAttempted,
        );
      }
      try {
        identity = SharedMediaTlsIdentity(
          certificateDer: result!['certificateDer'] as Uint8List,
          privateKeyPkcs8: key,
        );
      } catch (_) {
        throw const SharedMediaIdentityException(
          SharedIdentityFault.invalidPayload,
          SharedIdentityFault.notAttempted,
        );
      }
      try {
        identity.prepare();
      } catch (_) {
        identity.discard();
        throw const SharedMediaIdentityException(
          SharedIdentityFault.tlsContext,
          SharedIdentityFault.notAttempted,
        );
      }
      return identity;
    } finally {
      if (key is Uint8List) key.fillRange(0, key.length, 0);
    }
  }

  // Bound a possibly unresponsive MethodChannel. Dispose an identity if a
  // delayed reply arrives after the timeout; it must not be reused.
  static Future<SharedMediaTlsIdentity> _boundedNative(bool rsaOnly) {
    var expired = false;
    final pending = _attempt(rsaOnly);
    unawaited(
      pending.then<void>((identity) {
        if (expired) identity.discard();
      }, onError: (Object _, StackTrace _) {}),
    );
    return pending.timeout(
      const Duration(seconds: 4),
      onTimeout: () {
        expired = true;
        throw const SharedMediaIdentityException(
          SharedIdentityFault.platformTimeout,
          SharedIdentityFault.notAttempted,
        );
      },
    );
  }

  static Future<SharedMediaTlsIdentity> generate() async {
    SharedMediaIdentityException first;
    try {
      return await _boundedNative(false);
    } catch (error) {
      first = _failure(error);
    }
    // Native Java normally already tries EC and RSA. A malformed payload or
    // TLS parse failure can be retried as explicit native RSA once.
    if (first.primary == SharedIdentityFault.invalidPayload ||
        first.primary == SharedIdentityFault.tlsContext) {
      try {
        return await _boundedNative(true);
      } catch (error) {
        final second = _failure(error);
        first = SharedMediaIdentityException(
          first.primary,
          second.fallback == SharedIdentityFault.notAttempted
              ? second.primary
              : second.fallback,
        );
      }
    }
    // Real device 0.2.47: platformFailure/notAttempted despite a valid group.
    // A completely independent ephemeral P-256 implementation avoids both
    // the MethodChannel and Android provider. Still fail closed on TLS error.
    try {
      return await LocalSharedMediaTlsIdentity.generate();
    } catch (_) {
      throw SharedMediaIdentityException(
        first.primary,
        SharedIdentityFault.localCrypto,
      );
    }
  }
}
