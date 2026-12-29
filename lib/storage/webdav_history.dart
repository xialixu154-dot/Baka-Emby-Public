import 'dart:convert';

import 'package:baka/core/app_storage.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';

String webDavHistoryId(String value) =>
    sha256.convert(utf8.encode(value)).toString();

bool _opaque(Object? value) =>
    value is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(value);

/// Keep labels and search terms, never a playable URL, headers or credentials.
String? _safeLabel(Object? value, {int maxLength = 200}) {
  if (value is! String) return null;
  final text = value.trim();
  if (text.isEmpty ||
      text.length > maxLength ||
      RegExp(
        r'://|www\.|authorization\s*:|(?:password|token|api_key)\s*=',
        caseSensitive: false,
      ).hasMatch(text))
    return null;
  return text;
}

class WebDavWatchRecord {
  const WebDavWatchRecord({
    required this.titleId,
    required this.episodeId,
    required this.title,
    required this.episode,
    required this.positionMs,
    required this.durationMs,
    required this.updatedAt,
  });

  final String titleId, episodeId, title, episode;
  final int positionMs, durationMs, updatedAt;

  static WebDavWatchRecord? decode(Object? value) {
    if (value is! Map ||
        !_opaque(value['titleId']) ||
        !_opaque(value['episodeId']))
      return null;
    final title = _safeLabel(value['title']);
    final episode = _safeLabel(value['episode']);
    final position = value['positionMs'];
    final duration = value['durationMs'];
    final updated = value['updatedAt'];
    if (title == null ||
        episode == null ||
        position is! int ||
        duration is! int ||
        updated is! int ||
        duration <= 0 ||
        position < 0 ||
        position > duration ||
        updated <= 0) {
      return null;
    }
    return WebDavWatchRecord(
      titleId: value['titleId'] as String,
      episodeId: value['episodeId'] as String,
      title: title,
      episode: episode,
      positionMs: position,
      durationMs: duration,
      updatedAt: updated,
    );
  }

  Map<String, Object> toJson() => {
    'titleId': titleId,
    'episodeId': episodeId,
    'title': title,
    'episode': episode,
    'positionMs': positionMs,
    'durationMs': durationMs,
    'updatedAt': updatedAt,
  };
}

/// Separate local-only keys in the existing history box; does not change
/// the anime/Emby history schema or cloud sync, or touch the WebDAV index.
class WebDavHistoryStore {
  const WebDavHistoryStore();
  Box<List>? get _box => Hive.isBoxOpen(AppStorage.playHistoryBoxName)
      ? AppStorage.playHistoryBox
      : null;

  static String? _key(String scope, String kind) =>
      _opaque(scope) ? 'webdav-history-v1:$kind:$scope' : null;

  List<String> searches(String scope) {
    final key = _key(scope, 'search');
    if (key == null) return const [];
    return <String>{
      for (final value in _box?.get(key) ?? const [])
        if (_safeLabel(value, maxLength: 160) case final label?) label,
    }.take(15).toList();
  }

  Future<void> recordSearch(String scope, String query) async {
    final key = _key(scope, 'search');
    final term = _safeLabel(query, maxLength: 160);
    if (key == null || term == null) return;
    final old = searches(scope);
    await _box?.put(key, [term, ...old.where((e) => e != term).take(14)]);
  }

  Future<void> removeSearch(String scope, String query) async {
    final key = _key(scope, 'search');
    if (key == null) return;
    await _box?.put(key, searches(scope).where((e) => e != query).toList());
  }

  Future<void> clearSearches(String scope) async {
    final key = _key(scope, 'search');
    if (key != null) await _box?.delete(key);
  }

  List<WebDavWatchRecord> watches(String scope) {
    final key = _key(scope, 'watch');
    if (key == null) return const [];
    return [
      for (final value in _box?.get(key) ?? const [])
        if (WebDavWatchRecord.decode(value) case final row?) row,
    ].take(100).toList();
  }

  Future<void> recordWatch(
    PlaybackRequest request,
    Duration position,
    Duration duration,
  ) async {
    // Only requests constructed by the authorized WebDAV catalog are eligible.
    // The temporary offline sharing capability and local files are excluded.
    if (request.source != '_local') return;
    final scope = request.metadata['webdavHistoryScope'];
    final titleId = request.metadata['seriesId'];
    if (!_opaque(scope) || !_opaque(titleId)) return;
    final key = _key(scope as String, 'watch')!;
    final index = request.selection.episodeIndex;
    final ids = request.metadata['webdavHistoryEpisodeIds'];
    final episode = request.episodeAt(index);
    final path = episode?.lineAt(request.selection.lineIndex);
    final uri = path == null ? null : Uri.tryParse(path);
    if (ids is! List ||
        index < 0 ||
        index >= ids.length ||
        !_opaque(ids[index]) ||
        uri == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        webDavHistoryId(path!) != ids[index] ||
        duration.inMilliseconds <= 0 ||
        position < Duration.zero)
      return;
    final before = watches(scope);
    final episodeId = ids[index] as String;
    final existing = before.any(
      (r) => r.titleId == titleId && r.episodeId == episodeId,
    );
    // A seek to zero may update an existing record, but opening a file and
    // immediately closing it without watching does not create fake history.
    if (!existing && position < const Duration(seconds: 1)) return;
    final row = WebDavWatchRecord(
      titleId: titleId as String,
      episodeId: episodeId,
      title: _safeLabel(request.metadata['title']) ?? '影视',
      episode: _safeLabel(episode?.title) ?? '视频',
      positionMs: position.inMilliseconds
          .clamp(0, duration.inMilliseconds)
          .toInt(),
      durationMs: duration.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await _box?.put(key, [
      row.toJson(),
      ...before
          .where((r) => r.titleId != titleId || r.episodeId != episodeId)
          .take(99)
          .map((r) => r.toJson()),
    ]);
  }

  Future<void> removeWatch(String scope, WebDavWatchRecord row) async {
    final key = _key(scope, 'watch');
    if (key == null) return;
    await _box?.put(
      key,
      watches(scope)
          .where(
            (r) => r.titleId != row.titleId || r.episodeId != row.episodeId,
          )
          .map((r) => r.toJson())
          .toList(),
    );
  }

  Future<void> clearWatches(String scope) async {
    final key = _key(scope, 'watch');
    if (key != null) await _box?.delete(key);
  }
}
