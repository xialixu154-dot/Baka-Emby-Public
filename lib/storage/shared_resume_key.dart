import 'dart:convert';
import 'dart:math';
import 'package:shared_preferences/shared_preferences.dart';

/// A local random namespace for opaque resume identifiers. It is not an
/// authentication key and is never sent to a peer. Failure to persist it
/// disables cross-session resume, without disabling ordinary sharing.
class SharedResumeKey {
  static const _key = 'offlineSharedResumeNamespaceV1';
  static Future<List<int>?> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_key);
      if (saved != null) {
        final bytes = base64Decode(saved);
        return bytes.length == 32 ? bytes : null;
      }
      final random = Random.secure();
      final bytes = List<int>.generate(32, (_) => random.nextInt(256));
      if (!await prefs.setString(_key, base64Encode(bytes))) return null;
      return bytes;
    } catch (_) {
      return null;
    }
  }
}
