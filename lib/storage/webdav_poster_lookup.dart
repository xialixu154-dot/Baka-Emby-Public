import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:baka/core/network_service.dart';
import 'package:baka/services/media/media_facets.dart';
import 'package:baka/storage/webdav_metadata_assist.dart';
import 'package:dio/dio.dart';

class PosterMatch {
  const PosterMatch(
    this.url,
    this.source,
    this.id, {
    this.title,
    this.year,
    this.imdb,
    this.tmdb,
    this.synopsis,
    this.facets,
  });
  final String url, source, id;
  final String? title, year, imdb, tmdb, synopsis;
  final MediaFacets? facets;
  static String? cleanSynopsis(Object? value) {
    if (value is! String) return null;
    final text = value.trim();
    if (text.isEmpty) return null;
    return text.length <= 4000 ? text : text.substring(0, 4000);
  }

  Map<String, dynamic> toJson() => {
    'url': url,
    'source': source,
    'id': id,
    'title': title,
    'year': year,
    'imdb': imdb,
    'tmdb': tmdb,
    if (synopsis != null) 'synopsis': synopsis,
    if (facets?.hasMetadata == true) 'facets': facets!.toJson(),
  };
  factory PosterMatch.fromJson(Map v) => PosterMatch(
    v['url'] as String,
    v['source'] as String,
    v['id'] as String,
    title: v['title'] as String?,
    year: v['year'] as String?,
    imdb: v['imdb'] as String?,
    tmdb: v['tmdb'] as String?,
    synopsis: cleanSynopsis(v['synopsis']),
    facets: MediaFacets.fromJson(v['facets']),
  );
  String? get verifiedImdb {
    final value = imdb ?? (source == 'Cinemeta' ? id : null);
    return value != null && RegExp(r'^tt\d{7,12}$').hasMatch(value)
        ? value
        : null;
  }

  String? get verifiedTmdb {
    final value = tmdb ?? (source == 'TMDB' ? id : null);
    return value != null && RegExp(r'^[1-9]\d{0,11}$').hasMatch(value)
        ? value
        : null;
  }
}

enum PosterLookupState { matched, noMatch, deferred }

class PosterLookupResult {
  const PosterLookupResult(this.state, [this.match]);
  final PosterLookupState state;
  final PosterMatch? match;
}

// A separate attempt marker for each asynchronous lookup, even when three
// requests are resolving concurrently. Never use a global last-error flag.
class _PosterAttempt {
  bool deferred = false;
}

/// This client only sees a cleaned title, year and optional public IMDb ID.
/// The WebDAV server address and credentials are never passed to it.
class WebDavPosterLookup {
  WebDavPosterLookup({Dio? client, this.tmdbToken, this.assist})
    : _dio =
          client ??
          NetworkService.createStrictDio(
            BaseOptions(
              headers: {
                'User-Agent':
                    'Baka Media Library/0.2.34 (personal media metadata)',
                'Accept': 'application/json',
              },
              connectTimeout: const Duration(seconds: 5),
              receiveTimeout: const Duration(seconds: 7),
              followRedirects: false,
              receiveDataWhenStatusError: false,
            ),
          );
  final Dio _dio;
  final String? tmdbToken;
  final DeepSeekMetadataAssist? assist;
  int _queued = 0;
  final _waiting = <String, _PosterJob>{};
  final _active = <String, Future<PosterLookupResult>>{};
  static final _attemptKey = Object();
  static void _deferAttempt() {
    final attempt = Zone.current[_attemptKey];
    if (attempt is _PosterAttempt) attempt.deferred = true;
  }

  final _cancelTokens = <CancelToken>{};
  bool _closed = false;
  final _next = <String, DateTime>{};
  final _blockedUntil = <String, DateTime>{};
  bool get busy => _queued >= 3 || _waiting.isNotEmpty;
  static final _diagnostics = <String>[];
  static List<String> get diagnostics => List.unmodifiable(_diagnostics);

  static void note(String stage, String result, {int? status, int? ms}) {
    if (_diagnostics.length >= 90) _diagnostics.removeAt(0);
    _diagnostics.add(
      '${DateTime.now().toIso8601String()} $stage $result'
      '${status == null ? "" : " HTTP $status"}${ms == null ? "" : " ${ms}ms"}',
    );
  }

  static String _error(Object error) {
    if (error is DioException) return error.type.name;
    if (error is FormatException) return 'invalidResponse';
    if (error is StateError) return 'providerCooldown';
    return 'otherError';
  }

  static String _origin(Uri uri) => switch (uri.host) {
    'v3-cinemeta.strem.io' ||
    'cinemeta-live.strem.io' ||
    'cinemeta-catalogs.strem.io' => 'Cinemeta',
    'www.wikidata.org' => 'Wikidata',
    'api.bgm.tv' => 'Bangumi',
    'images.metahub.space' || 'live.metahub.space' => 'Metahub',
    'lain.bgm.tv' || 'bgm.tv' => 'BangumiImage',
    'image.tmdb.org' => 'TMDBImage',
    'api.themoviedb.org' => 'TMDB',
    _ => 'PublicImage',
  };
  static const hosts = {
    'images.metahub.space',
    'live.metahub.space',
    'image.tmdb.org',
    'm.media-amazon.com',
    'lain.bgm.tv',
    'bgm.tv',
  };
  static bool allowedImage(String value) {
    final u = Uri.tryParse(value);
    return u != null &&
        u.scheme == 'https' &&
        hosts.contains(u.host) &&
        u.userInfo.isEmpty &&
        !u.hasFragment &&
        u.port == 443;
  }

  static final _imdb = RegExp(r'^tt\d{7,12}$');
  static final _cleanYear = RegExp(
    r'[\s(\[]+(19\d{2}|20\d{2})[\s)\]]*$',
    caseSensitive: false,
  );
  static String queryTitle(String input) {
    final value = input
        .trim()
        .replaceFirst(_cleanYear, '')
        .replaceAll(RegExp(r'\{(?:imdb|tmdb)[^}]*\}', caseSensitive: false), '')
        .replaceAll(
          RegExp(r'\[(?:imdb|tmdb)[^\]]*\]', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return value;
  }

  static String normalize(String input) => queryTitle(input)
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\-\.,:;_\[\]\(\){}!?"‘’“”·，。！？：、（）【】《》]+'), '');
  static bool validTitle(String value) {
    final cleaned = queryTitle(value);
    return safeMediaTitle(cleaned) &&
        !RegExp(
          r'^(?:\d{1,4}|导读|预告片|试看|sample|trailer|电影|剧集|电视剧|纪录片|全集|动漫|movies|tv|series)$',
          caseSensitive: false,
        ).hasMatch(cleaned) &&
        !RegExp(
          r'公众号|扫码|加微信|资源分享|https?://',
          caseSensitive: false,
        ).hasMatch(cleaned);
  }

  static String? yearOf(dynamic value) => RegExp(
    r'(19\d{2}|20\d{2})',
  ).firstMatch(value?.toString() ?? '')?.group(1);

  static PosterMatch? selectCinemeta(
    List<dynamic> rows, {
    required String title,
    required bool series,
    String? year,
    String? imdb,
    bool trustedAlias = false,
  }) {
    final matches = <String, PosterMatch>{};
    for (final item in rows.whereType<Map>()) {
      final id = (item['imdb_id'] ?? item['id'])?.toString() ?? '';
      final poster = item['poster']?.toString() ?? '';
      final name = item['name']?.toString() ?? '';
      if (!_imdb.hasMatch(id) ||
          !allowedImage(poster) ||
          item['type'] != (series ? 'series' : 'movie'))
        continue;
      if (imdb != null && id != imdb) continue;
      if (imdb == null && !trustedAlias && normalize(name) != normalize(title))
        continue;
      if (year != null && yearOf(item['releaseInfo'] ?? item['year']) != year)
        continue;
      matches[id] = PosterMatch(
        poster,
        'Cinemeta',
        id,
        title: name,
        year: yearOf(item['releaseInfo'] ?? item['year']),
        imdb: id,
        synopsis: PosterMatch.cleanSynopsis(item['description']),
        facets: item['genres'] is List
            ? MediaFacets(genreNames: item['genres'] as List)
            : null,
      );
    }
    return matches.length == 1 ? matches.values.single : null;
  }

  static PosterMatch? selectBangumi(
    List<dynamic> rows, {
    required String title,
    String? year,
    bool? series,
  }) {
    final matches = <String, PosterMatch>{};
    for (final row in rows.whereType<Map>()) {
      if (row['nsfw'] == true || row['type'] != 2) continue;
      final platform = (row['platform'] ?? '').toString().toLowerCase();
      final movie =
          platform.contains('剧场') ||
          platform.contains('劇場') ||
          platform.contains('movie');
      if ((series == true && movie) || (series == false && !movie)) continue;
      final names = [
        row['name']?.toString() ?? '',
        row['name_cn']?.toString() ?? '',
      ];
      if (!names.any((v) => normalize(v) == normalize(title))) continue;
      if (year != null && yearOf(row['date']) != year) continue;
      final images = row['images'];
      if (images is! Map) continue;
      final url =
          (images['medium'] ?? images['large'] ?? images['common'])
              ?.toString() ??
          '';
      final id = row['id']?.toString() ?? '';
      if (RegExp(r'^\d+$').hasMatch(id) && allowedImage(url))
        matches[id] = PosterMatch(
          url,
          'Bangumi',
          id,
          title: names.firstWhere(
            (n) => normalize(n) == normalize(title),
            orElse: () => title,
          ),
          year: yearOf(row['date']),
          synopsis: PosterMatch.cleanSynopsis(row['summary']),
        );
    }
    return matches.length == 1 ? matches.values.single : null;
  }

  Future<Map> _json(
    Uri uri, {
    Map<String, dynamic>? post,
    String? bearer,
  }) async {
    if (_closed) {
      _deferAttempt();
      throw StateError('closed');
    }
    final host = uri.host;
    if (bearer != null &&
        (uri.scheme != 'https' ||
            host != 'api.themoviedb.org' ||
            uri.port != 443))
      throw const FormatException('unsafe metadata origin');
    final now = DateTime.now();
    final blocked = _blockedUntil[host];
    if (blocked != null && now.isBefore(blocked)) {
      note(_origin(uri), 'cooldown');
      _deferAttempt();
      throw StateError('metadata cooldown');
    }
    final previous = _next[host] ?? now;
    final reserved = now.isBefore(previous) ? previous : now;
    _next[host] = reserved.add(
      Duration(milliseconds: host == 'www.wikidata.org' ? 2200 : 750),
    );
    if (now.isBefore(reserved))
      await Future<void>.delayed(reserved.difference(now));
    if (_closed) {
      _deferAttempt();
      throw StateError('closed');
    }
    // A request that was queued before a 429 must respect the new cooldown.
    final delayedBlock = _blockedUntil[host];
    if (delayedBlock != null && DateTime.now().isBefore(delayedBlock)) {
      note(_origin(uri), 'cooldown');
      _deferAttempt();
      throw StateError('metadata cooldown');
    }
    final sw = Stopwatch()..start();
    final cancel = CancelToken();
    _cancelTokens.add(cancel);
    try {
      final options = Options(
        followRedirects: false,
        headers: {if (bearer != null) 'Authorization': 'Bearer $bearer'},
        contentType: post == null ? null : 'application/json',
      );
      late Response<dynamic> res;
      if (post == null && bearer == null && host == 'v3-cinemeta.strem.io') {
        var current = uri;
        for (var hop = 0; ; hop++) {
          res = await _dio.getUri<dynamic>(
            current,
            cancelToken: cancel,
            options: options.copyWith(
              validateStatus: (code) =>
                  code != null &&
                  ((code >= 200 && code < 300) ||
                      const [301, 302, 303, 307, 308].contains(code)),
            ),
          );
          final code = res.statusCode ?? 0;
          if (code < 300) break;
          final location = res.headers.value('location');
          final next = location == null ? null : current.resolve(location);
          if (hop >= 2 ||
              next == null ||
              next.scheme != 'https' ||
              !const {
                'v3-cinemeta.strem.io',
                'cinemeta-live.strem.io',
                'cinemeta-catalogs.strem.io',
              }.contains(next.host) ||
              (next.host != current.host && next.path != current.path) ||
              next.port != 443 ||
              next.userInfo.isNotEmpty ||
              next.hasFragment ||
              !(next.path.startsWith('/meta/') ||
                  next.path.startsWith('/catalog/'))) {
            note('Cinemeta', 'metadataRedirectRejected', status: code);
            throw const FormatException('unsafe metadata redirect');
          }
          note('Cinemeta', 'metadataRedirectFollowed', status: code);
          current = next;
        }
      } else {
        res = post == null
            ? await _dio.getUri<dynamic>(
                uri,
                cancelToken: cancel,
                options: options,
              )
            : await _dio.postUri<dynamic>(
                uri,
                data: post,
                cancelToken: cancel,
                options: options,
              );
      }
      final value = res.data is String
          ? jsonDecode(res.data as String)
          : res.data;
      if (value is! Map)
        throw const FormatException('invalid metadata response');
      note(
        _origin(uri),
        'complete',
        status: res.statusCode,
        ms: sw.elapsedMilliseconds,
      );
      return value;
    } catch (error) {
      final status = error is DioException ? error.response?.statusCode : null;
      // A verified absent ID (404) is a real result. Every other failure
      // leaves the identification incomplete; do not negative-cache it.
      if (status != 404) _deferAttempt();
      note(
        _origin(uri),
        _error(error),
        status: status,
        ms: sw.elapsedMilliseconds,
      );
      if (host == 'api.themoviedb.org' && status == 401) {
        _blockedUntil[host] = DateTime.now().add(const Duration(days: 365));
        note('TMDB', 'authenticationFailed', status: 401);
      } else if (status == 429) {
        final raw = (error as DioException).response?.headers.value(
          'retry-after',
        );
        final seconds = int.tryParse(raw ?? '');
        final delay = Duration(seconds: (seconds ?? 60).clamp(60, 3600));
        _blockedUntil[host] = DateTime.now().add(delay);
      } else if (error is DioException &&
          status == null &&
          error.type != DioExceptionType.cancel) {
        _blockedUntil[host] = DateTime.now().add(const Duration(seconds: 20));
      }
      rethrow;
    } finally {
      _cancelTokens.remove(cancel);
    }
  }

  Future<PosterMatch?> _byId(String id, bool series, String? year) async {
    if (!_imdb.hasMatch(id)) return null;
    final mode = series ? 'series' : 'movie';
    final uri = Uri.https(
      'v3-cinemeta.strem.io',
      '/meta/' + mode + '/' + id + '.json',
    );
    try {
      final body = await _json(uri);
      return selectCinemeta(
        [body['meta']],
        title: '',
        series: series,
        year: year,
        imdb: id,
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// A Chinese title can map to a public IMDb ID via Wikidata; only exact labels
  /// or aliases are accepted and ambiguous matches remain unassigned.
  Future<PosterMatch?> _wikidata(
    String title,
    bool series,
    String? year, {
    String? originalTitle,
  }) async {
    final language = RegExp(r'[\u3400-\u9fff]').hasMatch(title) ? 'zh' : 'en';
    final search = await _json(
      Uri.https('www.wikidata.org', '/w/api.php', {
        'action': 'wbsearchentities',
        'search': title,
        'language': language,
        'uselang': language,
        'type': 'item',
        'limit': '5',
        'format': 'json',
      }),
    );
    final qids = <String>[];
    for (final item in (search['search'] as List? ?? []).whereType<Map>()) {
      final label = item['label']?.toString() ?? '';
      final match = item['match'];
      final matchedText = match is Map ? match['text']?.toString() ?? '' : '';
      final qid = item['id']?.toString() ?? '';
      if (RegExp(r'^Q\d+$').hasMatch(qid) &&
          (normalize(label) == normalize(title) ||
              normalize(matchedText) == normalize(title)))
        qids.add(qid);
    }
    if (qids.isEmpty) return null;
    final entities = await _json(
      Uri.https('www.wikidata.org', '/w/api.php', {
        'action': 'wbgetentities',
        'ids': qids.join('|'),
        'props': originalTitle == null ? 'claims' : 'claims|labels|aliases',
        'format': 'json',
      }),
    );
    final ids = <String>{};
    final e = entities['entities'];
    if (e is Map) {
      for (final row in e.values.whereType<Map>()) {
        if (originalTitle != null) {
          final values = <String>[];
          final labels = row['labels'];
          if (labels is Map) {
            for (final label in labels.values.whereType<Map>()) {
              if (label['value'] is String)
                values.add(label['value'] as String);
            }
          }
          final aliases = row['aliases'];
          if (aliases is Map) {
            for (final group in aliases.values.whereType<List>()) {
              for (final alias in group.whereType<Map>()) {
                if (alias['value'] is String)
                  values.add(alias['value'] as String);
              }
            }
          }
          if (!values.any((v) => normalize(v) == normalize(originalTitle))) {
            continue;
          }
        }
        final claims = row['claims'];
        if (claims is! Map) continue;
        for (final claim in (claims['P345'] as List? ?? []).whereType<Map>()) {
          final snak = claim['mainsnak'];
          final dv = snak is Map ? snak['datavalue'] : null;
          final id = dv is Map ? dv['value']?.toString() ?? '' : '';
          if (_imdb.hasMatch(id)) ids.add(id);
        }
      }
    }
    final valid = <String, PosterMatch>{};
    for (final id in ids.take(4)) {
      final m = await _byId(id, series, year);
      if (m != null) valid[id] = m;
    }
    return valid.length == 1 ? valid.values.single : null;
  }

  static final _tmdbId = RegExp(r'^[1-9]\d{0,11}$');
  static bool validTmdbId(String? value) =>
      value != null && _tmdbId.hasMatch(value);
  static bool validImdbId(String? value) =>
      value != null && _imdb.hasMatch(value);

  static String? _tmdbPoster(dynamic path) {
    if (path is! String ||
        !RegExp(
          r'^/[a-zA-Z0-9_.-]+\.(?:jpg|jpeg|png|webp)$',
          caseSensitive: false,
        ).hasMatch(path))
      return null;
    return 'https://image.tmdb.org/t/p/w342' + path;
  }

  static PosterMatch? selectTmdb(
    List<dynamic> rows, {
    required String title,
    required bool series,
    String? year,
    String? tmdb,
    bool externalIdMatch = false,
  }) {
    final matches = <String, PosterMatch>{};
    for (final row in rows.whereType<Map>()) {
      if (row['adult'] == true) continue;
      final id = row['id']?.toString();
      if (!validTmdbId(id) || (tmdb != null && id != tmdb)) continue;
      final poster = _tmdbPoster(row['poster_path']);
      if (poster == null) continue;
      final name = (row[series ? 'name' : 'title'] ?? '').toString();
      final original = (row[series ? 'original_name' : 'original_title'] ?? '')
          .toString();
      // Search endpoints separate movies/TV, and explicit media type is checked.
      if (row['media_type'] != null &&
          row['media_type'] != (series ? 'tv' : 'movie'))
        continue;
      if (name.isEmpty ||
          row[series ? 'title' : 'name'] != null &&
              row[series ? 'name' : 'title'] == null)
        continue;
      if (tmdb == null &&
          !externalIdMatch &&
          normalize(name) != normalize(title) &&
          normalize(original) != normalize(title))
        continue;
      final release = yearOf(row[series ? 'first_air_date' : 'release_date']);
      if (year != null && release != year) continue;
      final external = row['external_ids'];
      final imdb = (external is Map ? external['imdb_id'] : row['imdb_id'])
          ?.toString();
      matches[id!] = PosterMatch(
        poster,
        'TMDB',
        id,
        title: name,
        year: release,
        tmdb: id,
        imdb: validImdbId(imdb) ? imdb : null,
        synopsis: PosterMatch.cleanSynopsis(row['overview']),
        facets: MediaFacets.fromTmdb(row),
      );
    }
    return matches.length == 1 ? matches.values.single : null;
  }

  /// A single explicitly opened title may lazily request its verified ID's
  /// description. No filename/title search, AI, sidecar read or poster fetch.
  Future<String?> verifiedSynopsis({
    required bool series,
    required String title,
    String? year,
    String? imdb,
    String? tmdb,
  }) async => (await verifiedDetails(
    series: series,
    title: title,
    year: year,
    imdb: imdb,
    tmdb: tmdb,
  ))?.synopsis;

  Future<PosterMatch?> verifiedDetails({
    required bool series,
    required String title,
    String? year,
    String? imdb,
    String? tmdb,
  }) async {
    if (tmdbToken?.isNotEmpty != true ||
        (!validTmdbId(tmdb) && !validImdbId(imdb)))
      return null;
    try {
      return await _tmdb(title, series, year, imdb, tmdb);
    } catch (_) {
      return null;
    }
  }

  Future<PosterMatch?> _tmdb(
    String title,
    bool series,
    String? year,
    String? imdb,
    String? tmdb,
  ) async {
    final token = tmdbToken;
    if (token == null || token.isEmpty) return null;
    final mode = series ? 'tv' : 'movie';
    Future<Map> get(String path, Map<String, String> query) => _json(
      Uri.https('api.themoviedb.org', '/3' + path, query),
      bearer: token,
    );
    if (validTmdbId(tmdb)) {
      final row = await get('/$mode/$tmdb', {
        'language': 'zh-CN',
        'append_to_response': 'external_ids',
      });
      final match = selectTmdb(
        [row],
        title: title,
        series: series,
        year: year,
        tmdb: tmdb,
      );
      if (match != null && imdb != null && match.imdb != imdb) return null;
      return match;
    }
    if (validImdbId(imdb)) {
      final found = await get('/find/$imdb', {
        'external_source': 'imdb_id',
        'language': 'zh-CN',
      });
      final match = selectTmdb(
        found[series ? 'tv_results' : 'movie_results'] as List? ?? [],
        title: title,
        series: series,
        year: year,
        externalIdMatch: true,
      );
      if (match == null) return null;
      // The official find endpoint already verifies this external IMDb ID.
      return PosterMatch(
        match.url,
        match.source,
        match.id,
        title: match.title,
        year: match.year,
        tmdb: match.tmdb,
        imdb: imdb,
        synopsis: match.synopsis,
        facets: match.facets,
      );
    }
    final result = await get('/search/$mode', {
      'query': title,
      'language': 'zh-CN',
      'include_adult': 'false',
      if (year != null) (series ? 'first_air_date_year' : 'year'): year,
    });
    if (result['results'] is! List)
      throw const FormatException('invalid TMDB search');
    final rows = result['results'] as List;
    // With unknown year, don't select from an incomplete first page.
    if ((result['total_pages'] as num? ?? 1) > 1) return null;
    final match = selectTmdb(rows, title: title, series: series, year: year);
    if (match == null && year != null && rows.length <= 5) {
      final aliases = <String, PosterMatch>{};
      for (final row in rows.whereType<Map>()) {
        final id = row['id']?.toString();
        if (!validTmdbId(id) ||
            row['adult'] == true ||
            yearOf(row[series ? 'first_air_date' : 'release_date']) != year)
          continue;
        try {
          final details = await get('/$mode/$id', {
            'language': 'zh-CN',
            'append_to_response':
                'external_ids,alternative_titles,translations',
          });
          final names = <String>[];
          final alternate = details['alternative_titles'];
          if (alternate is Map) {
            for (final item
                in (alternate[series ? 'results' : 'titles'] as List? ?? [])
                    .whereType<Map>()) {
              if (item['title'] is String) names.add(item['title'] as String);
            }
          }
          final translations = details['translations'];
          if (translations is Map) {
            for (final item
                in (translations['translations'] as List? ?? [])
                    .whereType<Map>()) {
              final data = item['data'];
              if (data is Map && data[series ? 'name' : 'title'] is String) {
                names.add(data[series ? 'name' : 'title'] as String);
              }
            }
          }
          if (!names.any((v) => normalize(v) == normalize(title))) continue;
          final verified = selectTmdb(
            [details],
            title: title,
            series: series,
            year: year,
            tmdb: id,
          );
          if (verified != null) aliases[verified.id] = verified;
        } catch (_) {}
      }
      if (aliases.length == 1) return aliases.values.single;
      return null;
    }
    if (match == null) return null;
    // Optional authoritative cross-provider id; retain the verified search
    // result if the detail endpoint is temporarily unavailable.
    try {
      final details = await get('/$mode/${match.id}', {
        'language': 'zh-CN',
        'append_to_response': 'external_ids',
      });
      return selectTmdb(
            [details],
            title: title,
            series: series,
            year: year,
            tmdb: match.id,
          ) ??
          match;
    } catch (_) {
      return match;
    }
  }

  /// TMDB identifies a series rather than a particular season. When the input
  /// has an explicit season suffix, validate that season's own release year
  /// before associating the series ID and season poster.
  static (String, int)? seasonalName(String title) {
    final match = RegExp(
      r'^(.*?)\s*(?:第\s*([0-9一二三四五六七八九十两兩]{1,3})\s*季|(?:season\s*|[ ._-]s)(\d{1,2}))$',
      caseSensitive: false,
    ).firstMatch(title.trim());
    if (match == null) return null;
    final base = match.group(1)!.trim(),
        raw = match.group(2) ?? match.group(3)!;
    int? number = int.tryParse(raw);
    if (number == null) {
      const digits = {
        '一': 1,
        '二': 2,
        '两': 2,
        '兩': 2,
        '三': 3,
        '四': 4,
        '五': 5,
        '六': 6,
        '七': 7,
        '八': 8,
        '九': 9,
      };
      if (raw == '十')
        number = 10;
      else if (raw.startsWith('十') && raw.length == 2 && digits[raw[1]] != null)
        number = 10 + digits[raw[1]]!;
      else if (raw.length >= 2 && raw[1] == '十' && digits[raw[0]] != null) {
        final unit = raw.length == 3 ? digits[raw[2]] : 0;
        if (unit != null) number = digits[raw[0]]! * 10 + unit;
      } else
        number = digits[raw];
    }
    return number != null && number > 0 && number <= 99 && validTitle(base)
        ? (base, number)
        : null;
  }

  Future<PosterMatch?> _tmdbSeasonal(
    String title,
    String? year,
    String? imdb,
    String? tmdb,
  ) async {
    final token = tmdbToken;
    final seasonal = seasonalName(title);
    if (token == null || token.isEmpty || seasonal == null) return null;
    final series = await _tmdb(seasonal.$1, true, null, imdb, tmdb);
    if (series == null) return null;
    final season = await _json(
      Uri.https(
        'api.themoviedb.org',
        '/3/tv/${series.id}/season/${seasonal.$2}',
        {'language': 'zh-CN'},
      ),
      bearer: token,
    );
    if (season['season_number'] != seasonal.$2) return null;
    final air = yearOf(season['air_date']);
    if (year != null && air != year) return null;
    final localPoster = _tmdbPoster(season['poster_path']);
    return PosterMatch(
      localPoster ?? series.url,
      'TMDB',
      series.id,
      title: title,
      year: air ?? year,
      imdb: series.verifiedImdb,
      tmdb: series.verifiedTmdb,
      synopsis:
          PosterMatch.cleanSynopsis(season['overview']) ?? series.synopsis,
      facets: series.facets,
    );
  }

  Future<PosterMatch?> _resolve(
    String title,
    bool series,
    String? year,
    String? imdb,
    String? tmdb, {
    bool allowAi = true,
    bool onlyId = false,
    Set<String> excludedSources = const {},
  }) async {
    final canTmdb =
        tmdbToken?.isNotEmpty == true && !excludedSources.contains('TMDB');
    final canCinemeta = !excludedSources.contains('Cinemeta');
    if (validImdbId(imdb)) {
      if (validTmdbId(tmdb) && canTmdb) {
        try {
          return (series
                  ? await _tmdbSeasonal(title, year, imdb, tmdb)
                  : null) ??
              await _tmdb(title, series, year, imdb, tmdb);
        } catch (error) {
          _deferAttempt();
          // Both identifiers were already verified by the caller. A TMDB
          // transport failure must not block a lookup by that exact IMDb ID.
          // A successful but conflicting TMDB response above still returns
          // null, never falls through to a different title.
          final status = error is DioException
              ? error.response?.statusCode
              : null;
          final unavailable =
              error is StateError ||
              (error is DioException &&
                  error.type != DioExceptionType.cancel &&
                  (status == null ||
                      status == 401 ||
                      status == 429 ||
                      status >= 500));
          if (!unavailable || !canCinemeta || _closed) return null;
          try {
            final alternate = await _byId(imdb!, series, year);
            if (alternate != null) note('Cinemeta', 'verifiedIdFallback');
            return alternate;
          } catch (_) {
            _deferAttempt();
            return null;
          }
        }
      }
      if (canCinemeta)
        try {
          final direct = await _byId(imdb!, series, year);
          if (direct != null) return direct;
        } catch (_) {
          _deferAttempt();
        }
      if (canTmdb) {
        try {
          final direct =
              (series ? await _tmdbSeasonal(title, year, imdb, tmdb) : null) ??
              await _tmdb(title, series, year, imdb, tmdb);
          if (direct != null) return direct;
        } catch (_) {
          _deferAttempt();
        }
      }
      // A trusted identifier must never be replaced by an unrelated title hit.
      return null;
    }
    if (validTmdbId(tmdb)) {
      if (canTmdb) {
        try {
          return (series
                  ? await _tmdbSeasonal(title, year, null, tmdb)
                  : null) ??
              await _tmdb(title, series, year, null, tmdb);
        } catch (_) {
          _deferAttempt();
          return null;
        }
      }
      if (onlyId) return null;
    }
    if (onlyId || !validTitle(title)) return null;
    // These explicit release labels identify the Netflix adaptation, not
    // the 2023 Chinese adaptation. Verify its real canonical identifier.
    final alias = normalize(title);
    if (series &&
        (year == null || year == '2024') &&
        canCinemeta &&
        const {'三体奈飞版', '三体netflix版', '奈飞版三体', 'netflix版三体'}.contains(alias)) {
      try {
        final match = await _byId('tt13016388', true, '2024');
        if (match != null) return match;
      } catch (_) {
        _deferAttempt();
      }
    }
    // Exact title/year pairs verified with IMDb release information.
    // These cached identities complement general lookup, never replace it.
    const verifiedAliases = {
      ('你永远比那些家伙年轻', '2021'): 'tt20752228',
      ('佩小姐的奇幻城堡', '2016'): 'tt1935859',
      ('倩女幽魂', '1960'): 'tt0059029',
    };
    final verifiedAlias = !series && year != null
        ? verifiedAliases[(alias, year)]
        : null;
    if (canCinemeta && verifiedAlias != null) {
      try {
        final direct = await _byId(verifiedAlias, false, year);
        if (direct != null) return direct;
      } catch (_) {
        _deferAttempt();
      }
      if (canTmdb) {
        try {
          final direct = await _tmdb(title, false, year, verifiedAlias, null);
          if (direct != null) return direct;
        } catch (_) {
          _deferAttempt();
        }
      }
    }
    final mode = series ? 'series' : 'movie';
    final query = queryTitle(title);
    var received = false;
    // The official TMDB endpoint understands localized names, when configured.
    if (canTmdb) {
      try {
        final match =
            await _tmdb(query, series, year, null, null) ??
            (series ? await _tmdbSeasonal(query, year, null, null) : null);
        received = true;
        if (match != null) return match;
      } catch (_) {
        _deferAttempt();
      }
    }
    final uri = Uri.parse(
      'https://v3-cinemeta.strem.io/catalog/' +
          mode +
          '/top/search=' +
          Uri.encodeComponent(query) +
          '.json',
    );
    if (canCinemeta)
      try {
        final body = await _json(uri);
        if (body['metas'] is! List)
          throw const FormatException('invalid Cinemeta catalog');
        received = true;
        final direct = selectCinemeta(
          body['metas'] as List? ?? [],
          title: query,
          series: series,
          year: year,
        );
        if (direct != null) return direct;
      } catch (_) {
        _deferAttempt();
      }
    if (canCinemeta && RegExp(r'[\u3400-\u9fff]').hasMatch(query)) {
      try {
        final translated = await _wikidata(query, series, year);
        received = true;
        if (translated != null) return translated;
      } catch (_) {
        _deferAttempt();
      }
    }
    if (!excludedSources.contains('Bangumi'))
      try {
        final bgm = await _json(
          Uri.https('api.bgm.tv', '/v0/search/subjects', {
            'limit': '10',
            'offset': '0',
          }),
          post: {
            'keyword': query,
            'sort': 'match',
            'filter': {
              'type': [2],
              'nsfw': false,
            },
          },
        );
        if (bgm['data'] is! List)
          throw const FormatException('invalid Bangumi response');
        received = true;
        final match = selectBangumi(
          bgm['data'] as List? ?? [],
          title: query,
          year: year,
          series: series,
        );
        if (match != null) return match;
      } catch (_) {
        _deferAttempt();
      }
    // A network outage isn't an identification failure and doesn't spend AI.
    if (received &&
        !(Zone.current[_attemptKey] is _PosterAttempt &&
            (Zone.current[_attemptKey] as _PosterAttempt).deferred) &&
        allowAi &&
        assist != null &&
        !_closed &&
        DeepSeekMetadataAssist.needsCleanup(
          MetadataCandidate(query, year, series),
        )) {
      final candidate = await assist!.suggest(
        MetadataCandidate(query, year, series),
      );
      if (!_closed &&
          candidate != null &&
          normalize(candidate) != normalize(query)) {
        if (DeepSeekMetadataAssist.alternateLanguage(
          MetadataCandidate(query, year, series),
          candidate,
        )) {
          // AI proposes an alternate name; independently prove that both
          // names belong to the same entity before assigning a poster.
          if (canCinemeta) {
            try {
              final verified = await _wikidata(
                candidate,
                series,
                year,
                originalTitle: query,
              );
              if (verified != null) return verified;
            } catch (_) {
              _deferAttempt();
            }
          }
          if (canTmdb) {
            try {
              final verified = await _tmdb(candidate, series, year, null, null);
              if (verified != null &&
                  normalize(verified.title ?? '') == normalize(query)) {
                return verified;
              }
            } catch (_) {
              _deferAttempt();
            }
          }
          return null;
        }
        return _resolve(
          candidate,
          series,
          year,
          null,
          null,
          allowAi: false,
          excludedSources: excludedSources,
        );
      }
    }
    return null;
  }

  Future<PosterMatch?> lookup({
    required String title,
    required bool series,
    String? year,
    String? imdb,
    String? tmdb,
    bool visible = true,
    bool onlyId = false,
    bool allowAi = true,
    Set<String> excludedSources = const {},
  }) async => (await lookupResult(
    title: title,
    series: series,
    year: year,
    imdb: imdb,
    tmdb: tmdb,
    visible: visible,
    onlyId: onlyId,
    allowAi: allowAi,
    excludedSources: excludedSources,
  )).match;

  Future<PosterLookupResult> lookupResult({
    required String title,
    required bool series,
    String? year,
    String? imdb,
    String? tmdb,
    bool visible = true,
    bool onlyId = false,
    bool allowAi = true,
    Set<String> excludedSources = const {},
  }) {
    if (_closed)
      return Future.value(const PosterLookupResult(PosterLookupState.deferred));
    final clean = queryTitle(title);
    final safeYear = RegExp(r'^(19|20)\d{2}$').hasMatch(year ?? '')
        ? year
        : null;
    final safeImdb = validImdbId(imdb) ? imdb : null;
    final safeTmdb = validTmdbId(tmdb) ? tmdb : null;
    // Do not let queue dedup leak aliases from a different work/identifier.
    final key = jsonEncode([
      normalize(clean),
      series,
      safeYear,
      safeImdb,
      safeTmdb,
      onlyId,
      allowAi,
      excludedSources.toList()..sort(),
    ]);
    final active = _active[key];
    if (active != null) return active;
    final waiting = _waiting[key];
    if (waiting != null) {
      if (visible) waiting.visible = true;
      return waiting.result.future;
    }
    if (_waiting.length >= 64) {
      return Future.value(const PosterLookupResult(PosterLookupState.deferred));
    }
    final job = _PosterJob(
      visible,
      () => _resolve(
        clean,
        series,
        safeYear,
        safeImdb,
        safeTmdb,
        onlyId: onlyId,
        allowAi: allowAi,
        excludedSources: Set.unmodifiable(excludedSources),
      ),
    );
    _waiting[key] = job;
    _pump();
    return job.result.future;
  }

  void _pump() {
    while (!_closed && _queued < 3 && _waiting.isNotEmpty) {
      final first =
          _waiting.entries.where((e) => e.value.visible).firstOrNull ??
          _waiting.entries.first;
      final job = first.value, key = first.key;
      _waiting.remove(key);
      _queued++;
      _active[key] = job.result.future;
      unawaited(() async {
        PosterMatch? match;
        final attempt = _PosterAttempt();
        try {
          match = await runZoned(
            job.resolve,
            zoneValues: {_attemptKey: attempt},
          );
        } catch (_) {
          attempt.deferred = true;
        } finally {
          final state = _closed || (match == null && attempt.deferred)
              ? PosterLookupState.deferred
              : match == null
              ? PosterLookupState.noMatch
              : PosterLookupState.matched;
          if (!_closed) note('match', state.name);
          _queued--;
          _active.remove(key);
          if (!job.result.isCompleted) {
            job.result.complete(
              PosterLookupResult(state, _closed ? null : match),
            );
          }
          _pump();
        }
      }());
    }
  }

  /// A fixed public title isolates metadata and artwork reachability from
  /// the user's own camera/library filenames and account.
  Future<Uint8List?> testKnownPoster() async {
    try {
      final match = await _resolve(
        '',
        false,
        '2014',
        'tt0816692',
        null,
        allowAi: false,
        onlyId: true,
      );
      if (match == null) {
        note('selfTest', 'noMatch');
        return null;
      }
      final bytes = await image(match.url);
      note('selfTest', bytes == null ? 'imageFailed' : 'complete');
      return bytes;
    } catch (_) {
      note('selfTest', 'failed');
      return null;
    }
  }

  Future<Uint8List?> image(String url) async {
    final primary = await _imageOnce(url);
    if (primary != null || _closed || !allowedImage(url)) return primary;
    final uri = Uri.parse(url);
    if (!const {
          'images.metahub.space',
          'live.metahub.space',
        }.contains(uri.host) ||
        uri.hasQuery)
      return null;
    final match = RegExp(
      r'^/poster/(small|medium|large)/(tt\d{7,12})/img$',
    ).firstMatch(uri.path);
    if (match == null) return null;
    final alternative = match[1] == 'medium' ? 'small' : 'medium';
    note('Metahub', 'alternateSize');
    return _imageOnce(
      uri.replace(path: '/poster/$alternative/${match[2]}/img').toString(),
    );
  }

  Future<Uint8List?> _imageOnce(String url) async {
    if (_closed || !allowedImage(url)) return null;
    final cancel = CancelToken();
    final bytes = BytesBuilder(copy: false);
    final sw = Stopwatch()..start();
    final stage = _origin(Uri.parse(url));
    try {
      var uri = Uri.parse(url);
      late Response<ResponseBody> res;
      for (var hop = 0; ; hop++) {
        res = await _dio.getUri<ResponseBody>(
          uri,
          cancelToken: cancel,
          options: Options(
            responseType: ResponseType.stream,
            followRedirects: false,
            validateStatus: (code) => code != null && code >= 200 && code < 400,
            headers: {'Accept': 'image/*'},
          ),
        );
        if ((res.statusCode ?? 0) < 300) break;
        final location = res.headers.value('location');
        final next = location == null ? null : uri.resolve(location);
        if (hop >= 2 || next == null || !allowedImage(next.toString())) {
          final reason = hop >= 2
              ? 'redirectLimit'
              : next == null
              ? 'redirectMissingLocation'
              : next.scheme != 'https'
              ? 'redirectInsecure'
              : !hosts.contains(next.host)
              ? 'redirectUnrecognizedHost'
              : 'redirectInvalidTarget';
          note(stage, reason, status: res.statusCode);
          return null;
        }
        // Cancel this response stream before following a verified public image URL.
        final sub = res.data?.stream.listen((_) {});
        await sub?.cancel();
        uri = next;
      }
      if (!(res.headers.value('content-type') ?? '').toLowerCase().startsWith(
        'image/',
      )) {
        note(stage, 'invalidImageType', status: res.statusCode);
        return null;
      }
      await for (final part in res.data!.stream) {
        if (bytes.length + part.length > 2 * 1024 * 1024) {
          note(stage, 'imageTooLarge');
          return null;
        }
        bytes.add(part);
      }
      final result = bytes.takeBytes();
      note(
        stage,
        result.isEmpty ? 'emptyImage' : 'complete',
        status: res.statusCode,
        ms: sw.elapsedMilliseconds,
      );
      return result.isEmpty ? null : result;
    } catch (error) {
      note(
        stage,
        _error(error),
        status: error is DioException ? error.response?.statusCode : null,
        ms: sw.elapsedMilliseconds,
      );
      return null;
    } finally {
      cancel.cancel();
    }
  }

  void dispose() {
    _closed = true;
    for (final pending in _waiting.values) {
      if (!pending.result.isCompleted)
        pending.result.complete(
          const PosterLookupResult(PosterLookupState.deferred),
        );
    }
    _waiting.clear();
    for (final token in _cancelTokens.toList()) {
      token.cancel();
    }
    _cancelTokens.clear();
    assist?.dispose();
    _dio.close(force: true);
  }
}

class _PosterJob {
  _PosterJob(this.visible, this.resolve);
  bool visible;
  final Future<PosterMatch?> Function() resolve;
  final result = Completer<PosterLookupResult>();
}
