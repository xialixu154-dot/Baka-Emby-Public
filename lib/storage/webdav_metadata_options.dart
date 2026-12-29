import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// User-supplied secrets never enter the Hive catalog or diagnostics.
class WebDavMetadataOptions {
  const WebDavMetadataOptions({
    this.tmdbToken = '',
    this.deepSeekKey = '',
    this.deepSeekEnabled = false,
    this.dailyLimit = 10000,
    this.background = true,
  });
  final String tmdbToken, deepSeekKey;
  final bool deepSeekEnabled, background;
  final int dailyLimit;
  static const _secure = FlutterSecureStorage();
  static const _tmdb = 'webdav_metadata_tmdb_read_token_v1',
      _deep = 'webdav_metadata_deepseek_key_v1';
  static const _enabled = 'webdav_metadata_deepseek_enabled_v1',
      _limit = 'webdav_metadata_deepseek_daily_limit_v1',
      _background = 'webdav_metadata_background_v1';

  static Future<WebDavMetadataOptions> load() async {
    final pref = await SharedPreferences.getInstance();
    return WebDavMetadataOptions(
      tmdbToken: await _secure.read(key: _tmdb) ?? '',
      deepSeekKey: await _secure.read(key: _deep) ?? '',
      deepSeekEnabled: pref.getBool(_enabled) ?? false,
      dailyLimit: (pref.getInt(_limit) ?? 10000).clamp(1000, 100000),
      background: pref.getBool(_background) ?? true,
    );
  }

  Future<void> save() async {
    final pref = await SharedPreferences.getInstance();
    Future<void> secret(String key, String value) => value.trim().isEmpty
        ? _secure.delete(key: key)
        : _secure.write(key: key, value: value.trim());
    // Disable AI first; a partial configuration write must not enable a
    // previously configured secret unexpectedly.
    if (!await pref.setBool(_enabled, false))
      throw StateError('Unable to save');
    await secret(_tmdb, tmdbToken);
    await secret(_deep, deepSeekKey);
    if (!await pref.setInt(_limit, dailyLimit.clamp(1000, 100000)) ||
        !await pref.setBool(_background, background) ||
        !await pref.setBool(
          _enabled,
          deepSeekEnabled && deepSeekKey.trim().isNotEmpty,
        ))
      throw StateError('Unable to save');
  }
}
