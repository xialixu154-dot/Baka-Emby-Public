import 'dart:convert';
import 'dart:io';

/// Checks an external signed redirect without changing the actual request URI.
/// Original authentication headers must still be stripped at origin changes.
abstract final class WebDavRedirectPolicy {
  static bool allowsExternal(Uri target, Map<String, String>? headers) {
    final host = target.host.toLowerCase();
    if (target.scheme != 'https' ||
        target.port != 443 ||
        target.userInfo.isNotEmpty ||
        target.hasFragment ||
        !RegExp(r'^[a-z0-9](?:[a-z0-9-]*\.)+[a-z](?:[a-z0-9-]*[a-z0-9])?$')
            .hasMatch(host) ||
        InternetAddress.tryParse(host) != null ||
        const [
          '.local',
          '.localhost',
          '.lan',
          '.internal',
          '.localdomain',
          '.test',
        ].any(host.endsWith)) {
      return false;
    }
    final secrets = <String>{};
    for (final e in (headers ?? const <String, String>{}).entries) {
      final name = e.key.toLowerCase();
      if (!const {
        'authorization',
        'cookie',
        'x-emby-token',
        'x-mediabrowser-token',
      }.contains(name))
        continue;
      secrets.add(e.value);
      if (e.value.toLowerCase().startsWith('basic ')) {
        final token = e.value.substring(6).trim();
        secrets.add(token);
        try {
          final decoded = utf8.decode(base64Decode(token));
          secrets.add(decoded);
          final colon = decoded.indexOf(':');
          if (colon >= 0) secrets.add(decoded.substring(colon + 1));
        } on FormatException {
          // An invalid credential cannot be parsed; retain its original bytes.
        }
      } else if (e.value.toLowerCase().startsWith('bearer ')) {
        secrets.add(e.value.substring(7).trim());
      }
      if (name == 'cookie') {
        for (final pair in e.value.split(';')) {
          final eq = pair.indexOf('=');
          if (eq >= 0) secrets.add(pair.substring(eq + 1).trim());
        }
      }
    }
    secrets.removeWhere((v) => v.length < 4);
    if (secrets.isEmpty) return true;
    var value = target.toString();
    // Decode solely for secret detection. Uri.decodeComponent throws
    // ArgumentError when a second pass encounters literal CJK or '%'.
    // Inspect valid percent triplets while preserving all other UTF-8 bytes,
    // so a literal percent or Chinese title cannot hide a nested credential.
    for (var i = 0; i <= 8; i++) {
      if (secrets.any(value.contains)) return false;
      final decoded = _decodeForInspection(value);
      if (decoded == value) return true;
      if (i == 8) return false; // Never skip inspection of deeper escapes.
      value = decoded;
    }
    return false;
  }

  static String _decodeForInspection(String input) {
    final bytes = utf8.encode(input);
    final out = <int>[];
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] == 37 && i + 2 < bytes.length) {
        final a = _hex(bytes[i + 1]);
        final b = _hex(bytes[i + 2]);
        if (a >= 0 && b >= 0) {
          out.add((a << 4) | b);
          i += 2;
          continue;
        }
      }
      out.add(bytes[i]);
    }
    return utf8.decode(out, allowMalformed: true);
  }

  static int _hex(int char) {
    if (char >= 48 && char <= 57) return char - 48;
    if (char >= 65 && char <= 70) return char - 55;
    if (char >= 97 && char <= 102) return char - 87;
    return -1;
  }
}
