import 'dart:convert';

import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_history.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:crypto/crypto.dart';

/// Keep the selected title's complete, authorized episode list in the player.
PlaybackRequest? createWebDavPlaybackRequest(
  WebDavStorageProvider provider,
  WebDavTitle title,
  WebDavEpisode selectedEpisode,
) {
  final entries = title.orderedEpisodes
      .where((entry) => provider.isAuthorizedMediaPath(entry.path))
      .toList(growable: false);
  final selected = entries.indexWhere(
    (entry) => entry.path == selectedEpisode.path,
  );
  if (selected < 0) return null;
  final multipleSeasons =
      entries.map((entry) => entry.season ?? 1).toSet().length > 1;
  // Multi-season labels intentionally avoid the single-season number parser.
  // The input catalog is already sorted by season and episode.
  final episodes = entries
      .map((entry) {
        final label = entry.episode == null
            ? entry.name
            : multipleSeasons
            ? '季 ${entry.season ?? 1} · 集 ${entry.episode}'
            : '第 ${entry.episode} 集';
        return PlaybackEpisode(title: label, lines: [entry.path]);
      })
      .toList(growable: false);
  final type = title.series ? 'series' : 'movie';
  final ids = <String>[
    if (title.verifiedImdb &&
        RegExp(r'^tt\d{7,12}$').hasMatch(title.imdb ?? ''))
      'imdb:$type:${title.imdb}',
    if (title.verifiedTmdb && RegExp(r'^\d{1,12}$').hasMatch(title.tmdb ?? ''))
      'tmdb:$type:${title.tmdb}',
  ];
  String? edition(String name) {
    final normalized = name.toLowerCase();
    if (RegExp(r'director.?s? cut|导演剪辑').hasMatch(normalized))
      return 'director-cut';
    if (RegExp(r'extended|加长').hasMatch(normalized)) return 'extended';
    if (RegExp(r'theatrical|院线').hasMatch(normalized)) return 'theatrical';
    if (RegExp(r'unrated|未分级').hasMatch(normalized)) return 'unrated';
    if (RegExp(r'final cut|最终剪辑').hasMatch(normalized)) return 'final-cut';
    return null;
  }

  final knownEditions = entries.map((e) => edition(e.name)).toSet();
  final editionLabel = knownEditions.length == 1 ? knownEditions.single : null;
  return PlaybackRequest(
    source: '_local',
    episodes: episodes,
    episodeIndex: selected,
    httpHeaders: provider.httpHeaders,
    metadata: {
      'title': title.metadataTitle ?? title.title,
      'episodeSeries': title.series,
      if (title.series)
        'episodeSeasons': entries.map((e) => e.season ?? 1).toList(growable: false),
      if (ids.isNotEmpty) 'historyWorkId': ids.first,
      if (ids.isNotEmpty) 'historyWorkIds': ids,
      'historyRouteScope': provider.routeScope,
      'webdavHistoryScope': provider.routeScope,
      'webdavHistoryEpisodeIds': entries
          .map((entry) => webDavHistoryId(entry.path))
          .toList(growable: false),
      if (editionLabel != null) 'historyEdition': editionLabel,
      'historyEpisodeKeys': entries
          .map(
            (e) => !title.series
                ? 'movie'
                : e.season != null &&
                      e.season! >= 0 &&
                      e.episode != null &&
                      e.episode! > 0
                ? 's${e.season}e${e.episode}'
                : null,
          )
          .toList(growable: false),
      'episodeTitle': selectedEpisode.name,
      'localFilePath': selectedEpisode.path,
      'id': 0,
      'seriesId': sha256.convert(utf8.encode(title.key)).toString(),
    },
  );
}
