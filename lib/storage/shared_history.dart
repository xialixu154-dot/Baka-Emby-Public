import 'package:baka/core/app_storage.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:hive/hive.dart';

String? _label(Object? value, int limit) {
  if (value is! String) return null;
  final t = value.trim();
  if (t.isEmpty ||
      t.length > limit ||
      t.contains(RegExp(r'[\x00-\x1f\x7f]')) ||
      t.contains(RegExp(r'https?://|file://|content://', caseSensitive: false)))
    return null;
  return t;
}

bool _id(Object? value) =>
    value is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(value);

class SharedWatchRecord {
  const SharedWatchRecord({
    required this.identity,
    required this.title,
    required this.episode,
    required this.positionMs,
    required this.durationMs,
    required this.updatedAt,
  });
  final String identity, title, episode;
  final int positionMs, durationMs, updatedAt;
  static SharedWatchRecord? decode(Object? raw) {
    if (raw is! Map || !_id(raw['identity'])) return null;
    final title = _label(raw['title'], 512);
    final episode = raw['episode'] == '' ? '' : _label(raw['episode'], 256);
    final p = raw['positionMs'], d = raw['durationMs'], t = raw['updatedAt'];
    if (title == null ||
        episode == null ||
        p is! int ||
        d is! int ||
        t is! int ||
        p < 0 ||
        d <= 0 ||
        p > d ||
        t < 0)
      return null;
    return SharedWatchRecord(
      identity: raw['identity'] as String,
      title: title,
      episode: episode,
      positionMs: p,
      durationMs: d,
      updatedAt: t,
    );
  }

  Map<String, Object?> toJson() => {
    'identity': identity,
    'title': title,
    'episode': episode,
    'positionMs': positionMs,
    'durationMs': durationMs,
    'updatedAt': updatedAt,
  };
}

/// Local-only history, separate keys from WebDAV and ordinary/cloud history.
/// The SHA identity is scoped to an authenticated file revision when offered;
/// older peers use their session-scoped key. No row can reconstruct an expired
/// URL or grant access: playback still resolves an item from the live library.
class SharedHistoryStore {
  const SharedHistoryStore();
  static const searchKey = 'shared-local-v1:search',
      watchKey = 'shared-local-v1:watch';
  Box<List>? get _box => Hive.isBoxOpen(AppStorage.playHistoryBoxName)
      ? AppStorage.playHistoryBox
      : null;
  List<String> get searches => {
    for (final raw in _box?.get(searchKey) ?? const [])
      if (_label(raw, 160) case final String s) s,
  }.take(15).toList();
  Future<void> recordSearch(String term) async {
    final safe = _label(term, 160);
    if (safe == null) return;
    await _box?.put(searchKey, [
      safe,
      ...searches.where((v) => v != safe).take(14),
    ]);
  }

  Future<void> removeSearch(String term) async {
    await _box?.put(searchKey, searches.where((x) => x != term).toList());
  }

  Future<void> clearSearches() async {
    await _box?.delete(searchKey);
  }

  List<SharedWatchRecord> get watches => [
    for (final raw in _box?.get(watchKey) ?? const [])
      if (SharedWatchRecord.decode(raw) case final SharedWatchRecord row) row,
  ].take(100).toList();
  Future<void> removeWatch(String id) async {
    await _box?.put(
      watchKey,
      watches.where((r) => r.identity != id).map((r) => r.toJson()).toList(),
    );
  }

  Future<void> clearWatches() async {
    await _box?.delete(watchKey);
  }

  SharedWatchRecord? find(String id) =>
      watches.where((r) => r.identity == id).firstOrNull;

  static Map? _episodeHistory(PlaybackRequest request) {
    final rows = request.metadata['sharedEpisodeHistory'];
    final index = request.selection.episodeIndex;
    if (rows is List &&
        rows.length == request.episodes.length &&
        index >= 0 &&
        index < rows.length &&
        rows[index] is Map) {
      return rows[index] as Map;
    }
    // Compatibility with single-entry playback requests from previous builds.
    // A multi-entry request without an exact identity is never saved.
    if (!request.metadata.containsKey('sharedEpisodeHistory') &&
        request.episodes.length == 1) {
      return {
        'identity': request.metadata['sharedIdentity'],
        'title': request.metadata['title'],
        'episode': request.metadata['episodeTitle'],
      };
    }
    return null;
  }

  static String? requestIdentity(PlaybackRequest request) {
    if (request.source != '_shared') return null;
    final identity = _episodeHistory(request)?['identity'];
    if (!_id(identity)) return null;
    final line = request
        .episodeAt(request.selection.episodeIndex)
        ?.lineAt(request.selection.lineIndex);
    final uri = line == null ? null : Uri.tryParse(line);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        !uri.hasPort ||
        uri.pathSegments.length != 2 ||
        uri.pathSegments.last != 'media' ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment)
      return null;
    return identity as String;
  }

  Duration resumeFor(PlaybackRequest request, {bool honorStartOver = true}) {
    final id = requestIdentity(request);
    if (id == null ||
        (honorStartOver &&
            request.metadata['sharedStartOver'] == true &&
            id == request.metadata['sharedIdentity']))
      return Duration.zero;
    final row = find(id);
    if (row == null ||
        row.positionMs <= 0 ||
        row.durationMs - row.positionMs <= 10000)
      return Duration.zero;
    return Duration(milliseconds: row.positionMs);
  }

  Future<void> record(
    PlaybackRequest request,
    Duration position,
    Duration duration, {
    required bool rememberPosition,
  }) async {
    final id = requestIdentity(request);
    final episodeHistory = _episodeHistory(request);
    final title = _label(episodeHistory?['title'], 512);
    final rawEpisode = episodeHistory?['episode'];
    final episode = rawEpisode == null || rawEpisode == ''
        ? ''
        : _label(rawEpisode, 256);
    if (id == null ||
        title == null ||
        episode == null ||
        duration <= Duration.zero ||
        position < Duration.zero)
      return;
    final row = SharedWatchRecord(
      identity: id,
      title: title,
      episode: episode,
      positionMs: rememberPosition
          ? position.inMilliseconds.clamp(0, duration.inMilliseconds).toInt()
          : 0,
      durationMs: duration.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await _box?.put(watchKey, [
      row.toJson(),
      ...watches.where((r) => r.identity != id).take(99).map((r) => r.toJson()),
    ]);
  }
}
