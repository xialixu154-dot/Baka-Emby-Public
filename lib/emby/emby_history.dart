import 'dart:convert';
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:baka/playback/data/cross_source_history.dart';
import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';

import 'emby_client.dart';

enum RouteConsent { once, remember }

class EmbyHistory {
  EmbyHistory(this.prefs, EmbyAccount account)
    : scope = jsonEncode([account.server.toString(), account.user]),
      routes = 'emby.routes.${account.server}';
  final SharedPreferences prefs;
  final String scope, routes;
  final _lastCanonicalWrite = <String, ({int time, int position})>{};

  /// Propagate a series' official IDs only through its already authorized
  /// children. Episode IDs are never substituted for show IDs. A conflicting
  /// explicit SeriesId fails closed instead of guessing.
  static EmbyItem withSeriesParent(EmbyItem item, EmbyItem? parent) {
    if (parent == null || !const {'Season', 'Episode'}.contains(item.type))
      return item;
    final isSeries = parent.type == 'Series';
    final isSeason = parent.type == 'Season';
    if (!isSeries && !isSeason) return item;
    final ids = parent.raw[isSeries ? 'ProviderIds' : 'SeriesProviderIds'];
    if (ids is! Map || ids.isEmpty) return item;
    final seriesId = isSeries
        ? parent.id
        : parent.raw['SeriesProviderItemId'] ?? parent.raw['SeriesId'];
    if (seriesId == null || seriesId.toString().isEmpty) return item;
    final childSeries = item.raw['SeriesId'];
    if (childSeries != null && childSeries.toString() != seriesId.toString()) {
      return EmbyItem({...item.raw, 'SeriesProviderIds': null});
    }
    return EmbyItem({
      ...item.raw,
      'SeriesProviderIds': Map.of(ids),
      'SeriesProviderItemId': seriesId,
    });
  }

  /// The Emby item provider IDs are official metadata. For a TV episode,
  /// only SERIES provider IDs can match other providers' season/episode keys;
  /// an episode IMDb ID is not a show IMDb ID.
  PlaybackRequest? canonicalRequest(EmbyItem item, EmbySource source) {
    final movie = item.type == 'Movie';
    if (!movie && item.type != 'Episode') return null;
    final ids = item.raw[movie ? 'ProviderIds' : 'SeriesProviderIds'];
    if (ids is! Map) return null;
    final kind = movie ? 'movie' : 'series';
    final work = <String>[];
    for (final entry in ids.entries) {
      final name = entry.key.toString().toLowerCase();
      final id = entry.value.toString().trim();
      if (name == 'imdb' && RegExp(r'^tt[0-9]{7,12}$').hasMatch(id))
        work.add('imdb:$kind:$id');
      if (name == 'tmdb' && RegExp(r'^[1-9][0-9]{0,11}$').hasMatch(id))
        work.add('tmdb:$kind:$id');
    }
    if (work.isEmpty) return null;
    final season = item.season;
    final number = item.episode;
    if (!movie &&
        (season == null || season < 0 || number == null || number <= 0))
      return null;
    final key = movie ? 'movie' : 's${season}e$number';
    return PlaybackRequest(
      source: 'emby',
      episodes: [
        PlaybackEpisode(title: key, lines: [source.id]),
      ],
      metadata: {
        'historyWorkId': work.first,
        'historyWorkIds': work,
        'historyEpisodeKeys': [key],
        'historyEdition': source.edition,
        'historyRouteScope': scope,
      },
    );
  }

  EmbyItem? resumeEpisode(List<EmbyItem> items) {
    // Only episodes that have verified series IDs from their own parent.
    final episodes = <EmbyItem>[];
    final keys = <String>[];
    List<String>? firstIds;
    for (final item in items) {
      if (item.type != 'Episode') continue;
      // Build an identity using an item-id placeholder only in a selection
      // request; no media address or credentials is persisted or requested.
      final request = canonicalRequest(
        item,
        EmbySource({'Id': item.id}, '', null),
      );
      if (request == null) continue;
      final ids = CrossSourceIdentity.workIdsFor(request);
      final key = CrossSourceIdentity.episodeKey(request, 0);
      if (ids == null || key == null) continue;
      if (firstIds != null && !CrossSourceIdentity.workMatches(firstIds, ids))
        return null;
      firstIds ??= ids;
      episodes.add(item);
      keys.add(key);
    }
    if (firstIds == null || episodes.isEmpty) return null;
    final request = PlaybackRequest(
      source: 'emby',
      episodes: [
        for (final item in episodes)
          PlaybackEpisode(title: item.label, lines: [item.id]),
      ],
      metadata: {
        'historyWorkId': firstIds.first,
        'historyWorkIds': firstIds,
        'historyEpisodeKeys': keys,
      },
    );
    final index = const CrossSourceHistory().getResumeIndex(request);
    return index == null ? null : episodes[index];
  }

  String canonicalVideoKey(EmbyItem item, EmbySource source) =>
      jsonEncode([item.id, source.id]);

  CrossSourceResume? crossResumeFor(EmbyItem item, EmbySource source) {
    final saved = get(item.id);
    final exact = resumePosition(item, source, saved);
    // Old records had no timestamp. Keep a known existing selection rather
    // than guessing whether another provider's record is newer.
    if (saved != null &&
        saved['updatedAt'] == null &&
        (exact > 0 || saved['done'] == true))
      return null;
    final request = canonicalRequest(item, source);
    if (request == null) return null;
    return const CrossSourceHistory().resume(
      request: request,
      videoKey: canonicalVideoKey(item, source),
      exactUpdatedAt:
          saved?['updatedAt'] is int &&
              ((saved?['edition'] ?? '') == source.edition) &&
              (saved?['source'] == source.id ||
                  (saved?['duration'] is int &&
                      source.duration > 0 &&
                      ((saved!['duration'] as int) - source.duration).abs() <=
                          2000))
          ? saved!['updatedAt'] as int
          : 0,
    );
  }

  /// Source duration can inform the detail label; the playback session will
  /// check actual runtime duration again before seeking to cross-source data.
  int resumeFor(EmbyItem item, EmbySource source) {
    final candidate = crossResumeFor(item, source);
    final resume = candidate?.positionFor(
      Duration(milliseconds: source.duration),
    );
    return resume?.inMilliseconds ?? resumePosition(item, source, get(item.id));
  }

  List<String> get approved => prefs.getStringList(routes) ?? [];
  Future<bool> authorize(
    Uri origin,
    Future<RouteConsent?> Function() ask,
  ) async {
    if (origin.scheme != 'https' ||
        origin.host.isEmpty ||
        origin.userInfo.isNotEmpty) {
      return false;
    }
    if (approved.contains(origin.origin)) return true;
    final choice = await ask();
    if (choice == RouteConsent.remember) {
      try {
        if (await remember(origin)) return true;
      } catch (_) {
        // The preference cache changes before the platform write completes.
      }
      await revoke(origin.origin);
      return false;
    }
    return choice == RouteConsent.once;
  }

  Future<bool> remember(Uri origin) =>
      prefs.setStringList(routes, {...approved, origin.origin}.toList());
  Future<bool> revoke(String origin) =>
      prefs.setStringList(routes, approved..remove(origin));

  List<String> get terms => prefs.getStringList('emby.search.$scope') ?? [];
  Future<bool> saveTerms(Iterable<String> values) => prefs.setStringList(
    'emby.search.$scope',
    values.toSet().take(20).toList(),
  );
  Future<bool> submit(String term) =>
      saveTerms([if (term.trim().isNotEmpty) term.trim(), ...terms]);

  List<String> get recent => prefs.getStringList('emby.recent.$scope') ?? [];
  Future<bool> hide(String id) =>
      prefs.setStringList('emby.recent.$scope', recent..remove(id));
  Map? get(String id) =>
      jsonDecode(prefs.getString('emby.position.$scope.$id') ?? 'null');
  void record(
    EmbyItem item,
    EmbySource source,
    int position,
    int duration,
    bool done, {
    bool forceCanonical = false,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    prefs.setString(
      'emby.position.$scope.${item.id}',
      jsonEncode({
        for (final key in [
          'Id',
          'Name',
          'Type',
          'SeriesName',
          'ParentIndexNumber',
          'IndexNumber',
          'ImageTags',
          'ProviderIds',
          'SeriesProviderIds',
          'SeriesProviderItemId',
        ])
          key: item.raw[key],
        'source': source.id,
        'edition': source.edition,
        'position': position,
        'duration': duration,
        'done': done,
        'updatedAt': now,
      }),
    );
    final key = canonicalVideoKey(item, source);
    final previous = _lastCanonicalWrite[key];
    final shouldWrite =
        forceCanonical ||
        done ||
        previous == null ||
        now - previous.time >= 5000 ||
        (position - previous.position).abs() >= 10000;
    final request = shouldWrite ? canonicalRequest(item, source) : null;
    if (request != null) {
      _lastCanonicalWrite[key] = (time: now, position: position);
      if (_lastCanonicalWrite.length > 40) {
        _lastCanonicalWrite.remove(_lastCanonicalWrite.keys.first);
      }
      unawaited(
        const CrossSourceHistory()
            .save(
              request: request,
              videoKey: canonicalVideoKey(item, source),
              position: Duration(
                milliseconds: done && duration > 0 ? duration : position,
              ),
              duration: Duration(milliseconds: duration),
              updatedAt: now,
            )
            .catchError((Object _) {}),
      );
    }
    if (recent.firstOrNull != item.id) {
      prefs.setStringList('emby.recent.$scope', [
        item.id,
        ...(recent..remove(item.id)),
      ]);
    }
  }
}

int resumePosition(EmbyItem item, EmbySource source, Map? saved) {
  if (saved?['done'] == true) return 0;
  final int position = saved?['position'] ?? item.position;
  final int previous = saved?['duration'] ?? item.duration;
  final length = source.duration;
  if (position <= 0 || position >= (length > 0 ? length : previous)) return 0;
  if (saved?['source'] != source.id) {
    if (previous <= 0 ||
        length <= 0 ||
        (previous - length).abs() > 2000 ||
        (saved?['edition'] ?? '') != source.edition) {
      return 0;
    }
  }
  return position;
}
