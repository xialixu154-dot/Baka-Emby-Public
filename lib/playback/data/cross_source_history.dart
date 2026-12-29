import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:hive/hive.dart';
import 'package:synchronized/synchronized.dart';

import 'package:baka/core/app_storage.dart';
import 'package:baka/playback/domain/playback_request.dart';

/// A confirmed external media identity, not a title-based match. A series
/// identifier must describe the series (never an episode's own IMDb ID).
class CrossSourceIdentity {
  CrossSourceIdentity._(this.workIds, this.episode, this.edition);

  final List<String> workIds;
  final String episode;
  final String edition;

  static final _idPattern = RegExp(
    r'^(imdb:(?:movie|series):tt[0-9]{7,12}|tmdb:(?:movie|series):[1-9][0-9]{0,11}|bgm:series:[1-9][0-9]{0,11})$',
  );
  static final _episodePattern = RegExp(r'^s([0-9]{1,4})e([1-9][0-9]{0,3})$');
  static final _editionPattern = RegExp(
    r'^[\p{L}\p{N} ._()-]{0,80}$',
    unicode: true,
  );

  static String? _editionOf(Object? value) {
    if (value == null) return '';
    if (value is! String) return null;
    final result = value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    return _editionPattern.hasMatch(result) ? result : null;
  }

  /// Each provider's identity must be unique, and all aliases must point to
  /// the same kind of work. An ambiguous/conflicting ID set is never shared.
  static List<String>? _workIdsOf(Map metadata) {
    final supplied = metadata['historyWorkId'];
    final aliases = metadata['historyWorkIds'];
    final candidates = <Object?>[
      if (supplied != null) supplied,
      if (aliases is List) ...aliases,
    ];
    if (candidates.isEmpty) {
      // An explicit provider subject ID from request metadata is safe.
      // A fuzzy display-only BGM lookup is deliberately not accepted here.
      final raw = metadata['bgmId'];
      final id = raw is int ? raw : int.tryParse(raw?.toString() ?? '');
      if (id != null && id > 0) candidates.add('bgm:series:$id');
    }
    final collected = <String, String>{};
    String? kind;
    for (final value in candidates) {
      if (value is! String || !_idPattern.hasMatch(value)) return null;
      final fields = value.split(':');
      if (kind != null && kind != fields[1]) return null;
      kind = fields[1];
      final other = collected[fields[0]];
      if (other != null && other != value) return null;
      collected[fields[0]] = value;
    }
    // A Bangumi subject normally describes one season, whereas TMDB/IMDb
    // series ids describe the complete show. Never assert this bridge merely
    // because both ids appear in metadata.
    if (collected.containsKey('bgm') && collected.length > 1) return null;
    if (collected.isEmpty) return null;
    return List.unmodifiable(collected.values.toList()..sort());
  }

  static String? episodeKey(
    PlaybackRequest request,
    int index, {
    int? explicitEpisodeNumber,
  }) {
    final ids = _workIdsOf(request.metadata);
    if (ids == null) return null;
    if (ids.first.contains(':movie:'))
      return request.episodes.length <= 1 ? 'movie' : null;
    final keys = request.metadata['historyEpisodeKeys'];
    if (keys is List) {
      if (keys.length != request.episodes.length ||
          index < 0 ||
          index >= keys.length)
        return null;
      final value = keys[index];
      if (value is! String || !_episodePattern.hasMatch(value)) return null;
      // Duplicate season/episode keys can be multiple edits/versions. Never
      // auto-select one of them or share their progress.
      if (keys.where((item) => item == value).length != 1) return null;
      return value;
    }
    if (ids.first.startsWith('bgm:')) {
      final number = explicitEpisodeNumber ?? request.numbering.numberAt(index);
      if (number != null && number > 0 && number <= 9999) return 's1e$number';
    }
    return null;
  }

  static CrossSourceIdentity? fromRequest(
    PlaybackRequest request, {
    int? episodeNumber,
    int? episodeIndex,
  }) {
    final ids = _workIdsOf(request.metadata);
    final edition = _editionOf(request.metadata['historyEdition']);
    final ep = episodeKey(
      request,
      episodeIndex ?? request.selection.episodeIndex,
      explicitEpisodeNumber: episodeNumber,
    );
    if (ids == null || edition == null || ep == null) return null;
    return CrossSourceIdentity._(ids, ep, edition);
  }

  static List<String>? workIdsFor(PlaybackRequest request) =>
      _workIdsOf(request.metadata);
  static String? editionFor(PlaybackRequest request) =>
      _editionOf(request.metadata['historyEdition']);

  static bool workMatches(List<String> left, List<String> right) {
    if (!left.any(right.contains)) return false;
    final byProvider = <String, String>{};
    for (final id in [...left, ...right]) {
      if (!_idPattern.hasMatch(id)) return false;
      final provider = id.split(':').first;
      if (byProvider[provider] case final existing? when existing != id)
        return false;
      byProvider[provider] = id;
    }
    return true;
  }

  static bool equivalentWork(PlaybackRequest a, PlaybackRequest b) {
    final left = workIdsFor(a), right = workIdsFor(b);
    final aa = editionFor(a), bb = editionFor(b);
    return left != null &&
        right != null &&
        aa != null &&
        aa == bb &&
        workMatches(left, right);
  }

  String routeHash(PlaybackRequest request, String videoKey) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            request.source,
            request.metadata['historyRouteScope'] ?? '',
            videoKey,
          ]),
        ),
      )
      .toString();

  static String _hash(String value) =>
      sha256.convert(utf8.encode(value)).toString();
  String progressKey(String id) =>
      'crossResume.v1.pos.${_hash('$id|$episode|$edition')}';
  String latestKey(String id) =>
      'crossResume.v1.latest.${_hash('$id|$edition')}';

  bool matchesRecord(Map row) {
    final raw = row['workIds'];
    return row['edition'] == edition &&
        raw is List &&
        raw.every((item) => item is String) &&
        workMatches(workIds, raw.cast<String>());
  }
}

/// A cross-source record carries the old duration. Calling code must obtain
/// the ACTUAL newly opened media duration before using positionFor.
class CrossSourcePosition {
  const CrossSourcePosition(this.positionMs, this.durationMs, this.updatedAt);
  final int positionMs, durationMs, updatedAt;
}

class CrossSourceResume {
  CrossSourceResume(Iterable<CrossSourcePosition> positions)
    : _positions = List.of(positions)
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  final List<CrossSourcePosition> _positions;
  bool get isEmpty => _positions.isEmpty;

  Duration? positionFor(Duration currentDuration) {
    final length = currentDuration.inMilliseconds;
    if (length <= 0) return null;
    for (final item in _positions) {
      // Different edits are independent, even if the title/episode match.
      // 2s tolerates container rounding but not extra scenes or intros.
      if (item.durationMs <= 0 ||
          (item.durationMs - length).abs() > 2000 ||
          item.positionMs < 0)
        continue;
      if (item.positionMs >= item.durationMs) return Duration.zero;
      if (item.positionMs >= length) continue;
      return Duration(milliseconds: item.positionMs);
    }
    return null;
  }
}

class CrossSourceHistory {
  const CrossSourceHistory();
  static final _writes = Lock();
  static const _maxRoutes = 12;
  static Box<Map>? get _box => Hive.isBoxOpen(AppStorage.videoProgressBoxName)
      ? AppStorage.videoProgressBox
      : null;

  static List<Map> _rows(Map? record) {
    final items = record?['rows'];
    return items is List ? items.whereType<Map>().toList() : const [];
  }

  static int _time(Map row) =>
      row['updatedAt'] is int ? row['updatedAt'] as int : 0;
  static String _signature(Map row) =>
      '${row['routeHash']}:${row['updatedAt']}';
  static int? _indexFor(PlaybackRequest request, String key) {
    final keys = request.metadata['historyEpisodeKeys'];
    if (keys is List) {
      final index = keys.indexOf(key);
      return index >= 0 && CrossSourceIdentity.episodeKey(request, index) == key
          ? index
          : null;
    }
    if (key == 'movie') return request.episodes.length == 1 ? 0 : null;
    final matches = [
      for (var i = 0; i < request.episodes.length; i++)
        if (CrossSourceIdentity.episodeKey(request, i) == key) i,
    ];
    return matches.length == 1 ? matches.single : null;
  }

  int? getResumeIndex(PlaybackRequest request) {
    final ids = CrossSourceIdentity.workIdsFor(request);
    final edition = CrossSourceIdentity.editionFor(request);
    final box = _box;
    if (ids == null ||
        edition == null ||
        box == null ||
        request.episodes.isEmpty)
      return null;
    final identity = CrossSourceIdentity._(ids, '', edition);
    final found = <Map>[];
    for (final id in ids) {
      for (final row in _rows(box.get(identity.latestKey(id)))) {
        if (identity.matchesRecord(row)) found.add(row);
      }
    }
    found.sort((a, b) => _time(b).compareTo(_time(a)));
    if (found.isEmpty) return null;
    final key = found.first['episode'];
    return key is String ? _indexFor(request, key) : null;
  }

  Future<void> remember(PlaybackRequest request, {int? episodeNumber}) async {
    final identity = CrossSourceIdentity.fromRequest(
      request,
      episodeNumber: episodeNumber,
    );
    if (identity == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await _writes.synchronized(() => _remember(identity, now));
  }

  Future<void> _remember(CrossSourceIdentity identity, int now) async {
    final box = _box;
    if (box == null) return;
    final row = <String, dynamic>{
      'workIds': identity.workIds,
      'episode': identity.episode,
      'edition': identity.edition,
      'updatedAt': now,
    };
    for (final id in identity.workIds) {
      final key = identity.latestKey(id);
      final previous = _rows(box.get(key));
      if (previous.any((r) => identity.matchesRecord(r) && _time(r) > now))
        continue;
      final records = [
        row,
        ...previous.where((r) => !identity.matchesRecord(r)),
      ]..sort((a, b) => _time(b).compareTo(_time(a)));
      await box.put(key, {'rows': records.take(_maxRoutes).toList()});
    }
  }

  Future<void> save({
    required PlaybackRequest request,
    required String videoKey,
    required Duration position,
    required Duration duration,
    int? episodeNumber,
    int? updatedAt,
  }) async {
    final identity = CrossSourceIdentity.fromRequest(
      request,
      episodeNumber: episodeNumber,
    );
    if (identity == null ||
        videoKey.isEmpty ||
        duration <= Duration.zero ||
        position < Duration.zero)
      return;
    final now = updatedAt ?? DateTime.now().millisecondsSinceEpoch;
    final route = identity.routeHash(request, videoKey);
    final row = <String, dynamic>{
      'workIds': identity.workIds,
      'episode': identity.episode,
      'edition': identity.edition,
      'routeHash': route,
      'position': position.inMilliseconds,
      'duration': duration.inMilliseconds,
      'updatedAt': now,
    };
    await _writes.synchronized(() async {
      final box = _box;
      if (box == null) return;
      for (final id in identity.workIds) {
        final key = identity.progressKey(id);
        final previous = _rows(box.get(key));
        if (previous.any(
          (r) =>
              identity.matchesRecord(r) &&
              r['routeHash'] == route &&
              _time(r) > now,
        ))
          continue;
        final records = [
          row,
          ...previous.where(
            (r) => !(identity.matchesRecord(r) && r['routeHash'] == route),
          ),
        ]..sort((a, b) => _time(b).compareTo(_time(a)));
        await box.put(key, {'rows': records.take(_maxRoutes).toList()});
      }
      await _remember(identity, now);
    });
  }

  CrossSourcePosition? exact({
    required PlaybackRequest request,
    required String videoKey,
    int? episodeNumber,
  }) {
    final identity = CrossSourceIdentity.fromRequest(
      request,
      episodeNumber: episodeNumber,
    );
    final box = _box;
    if (identity == null || box == null || videoKey.isEmpty) return null;
    final route = identity.routeHash(request, videoKey);
    Map? best;
    for (final id in identity.workIds) {
      for (final row in _rows(box.get(identity.progressKey(id)))) {
        if (row['routeHash'] != route ||
            row['episode'] != identity.episode ||
            !identity.matchesRecord(row) ||
            row['position'] is! int ||
            row['duration'] is! int)
          continue;
        if (best == null || _time(row) > _time(best)) best = row;
      }
    }
    return best == null
        ? null
        : CrossSourcePosition(
            best['position'] as int,
            best['duration'] as int,
            _time(best),
          );
  }

  CrossSourceResume? resume({
    required PlaybackRequest request,
    required String videoKey,
    int? episodeNumber,
    int exactUpdatedAt = 0,
    Iterable<CrossSourcePosition> legacy = const [],
  }) {
    final identity = CrossSourceIdentity.fromRequest(
      request,
      episodeNumber: episodeNumber,
    );
    final box = _box;
    if (identity == null || videoKey.isEmpty || box == null) return null;
    final route = identity.routeHash(request, videoKey);
    final rows = <Map>[];
    final seen = <String>{};
    for (final id in identity.workIds) {
      for (final row in _rows(box.get(identity.progressKey(id)))) {
        if (!identity.matchesRecord(row) || row['episode'] != identity.episode)
          continue;
        if (!seen.add(_signature(row))) continue;
        if (row['routeHash'] == route) {
          final updated = _time(row);
          if (updated > exactUpdatedAt) exactUpdatedAt = updated;
        } else {
          rows.add(row);
        }
      }
    }
    final positions = <CrossSourcePosition>[
      for (final row in rows)
        if (_time(row) > exactUpdatedAt &&
            row['position'] is int &&
            row['duration'] is int)
          CrossSourcePosition(
            row['position'] as int,
            row['duration'] as int,
            _time(row),
          ),
      for (final candidate in legacy)
        if (candidate.updatedAt > exactUpdatedAt) candidate,
    ];
    return positions.isEmpty ? null : CrossSourceResume(positions);
  }
}
