import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';

import 'package:baka/storage/storage_provider.dart';
import 'package:baka/services/media/media_facets.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:xml/xml.dart';

class WebDavEpisode {
  const WebDavEpisode(this.name, this.path, this.season, this.episode);
  final String name, path;
  final int? season, episode;
  Map<String, dynamic> toJson() => {
    'name': name,
    'path': path,
    'season': season,
    'episode': episode,
  };
  factory WebDavEpisode.fromJson(Map v) => WebDavEpisode(
    v['name'] as String,
    v['path'] as String,
    v['season'] as int?,
    v['episode'] as int?,
  );
}

class WebDavTitle {
  WebDavTitle(
    this.key,
    this.title,
    this.series, {
    this.poster,
    this.year,
    this.imdb,
    this.tmdb,
    this.metadataTitle,
    this.language,
    this.verifiedImdb = false,
    this.verifiedTmdb = false,
    this.facets,
  });
  final String key, title;
  final bool series;
  String? poster, year, imdb, tmdb, metadataTitle, language;
  bool verifiedImdb, verifiedTmdb;
  MediaFacets? facets;
  MediaFacets? _resolvedFacets;
  MediaFacets? _resolvedSource;
  String? _resolvedYear;
  MediaFacets get filterFacets {
    if (_resolvedFacets == null ||
        !identical(_resolvedSource, facets) ||
        _resolvedYear != year) {
      _resolvedSource = facets;
      _resolvedYear = year;
      _resolvedFacets = facets?.withYear(year) ?? MediaFacets(year: year);
    }
    return _resolvedFacets!;
  }

  bool enrichFacets(MediaFacets? next) {
    if (next == null || !next.hasMetadata) return false;
    final prior = facets;
    facets = prior?.mergeMissing(next) ?? next;
    return !identical(prior, facets);
  }

  final List<WebDavEpisode> episodes = [];
  List<WebDavEpisode> get orderedEpisodes => List.of(episodes)
    ..sort((a, b) {
      var c = (a.season ?? 0).compareTo(b.season ?? 0);
      if (c == 0) c = (a.episode ?? 0).compareTo(b.episode ?? 0);
      return c == 0 ? a.name.compareTo(b.name) : c;
    });
  Map<String, dynamic> toJson() => {
    'key': key,
    'title': title,
    'series': series,
    'poster': poster,
    'year': year,
    'imdb': imdb,
    'tmdb': tmdb,
    'metadataTitle': metadataTitle,
    'language': language,
    if (verifiedImdb) 'verifiedImdb': true,
    if (verifiedTmdb) 'verifiedTmdb': true,
    if (facets?.hasMetadata == true) 'facets': facets!.toJson(),
    'episodes': episodes.map((e) => e.toJson()).toList(),
  };
  factory WebDavTitle.fromJson(Map v) =>
      WebDavTitle(
          v['key'] as String,
          v['title'] as String,
          v['series'] as bool,
          poster: v['poster'] as String?,
          year: v['year'] as String?,
          imdb: v['imdb'] as String?,
          tmdb: v['tmdb'] as String?,
          metadataTitle: v['metadataTitle'] as String?,
          language: v['language'] as String?,
          verifiedImdb: v['verifiedImdb'] == true,
          verifiedTmdb: v['verifiedTmdb'] == true,
          facets: MediaFacets.fromJson(v['facets']),
        )
        ..episodes.addAll(
          (v['episodes'] as List).map((e) => WebDavEpisode.fromJson(e as Map)),
        );
}

class CatalogFolder {
  const CatalogFolder(
    this.path, {
    this.show,
    this.title,
    this.poster,
    this.year,
    this.imdb,
    this.tmdb,
    this.language,
    this.refresh = false,
    this.facets,
  });
  final String path;
  final String? show, title, poster, year, imdb, tmdb, language;
  final bool refresh;
  final MediaFacets? facets;
  Map<String, dynamic> toJson() => {
    'path': path,
    'show': show,
    'title': title,
    'poster': poster,
    'year': year,
    'imdb': imdb,
    'tmdb': tmdb,
    'language': language,
    if (refresh) 'refresh': true,
    if (facets?.hasMetadata == true) 'facets': facets!.toJson(),
  };
  factory CatalogFolder.fromJson(Map v) => CatalogFolder(
    v['path'] as String,
    show: v['show'] as String?,
    title: v['title'] as String?,
    poster: v['poster'] as String?,
    year: v['year'] as String?,
    imdb: v['imdb'] as String?,
    tmdb: v['tmdb'] as String?,
    language: v['language'] as String?,
    refresh: v['refresh'] == true,
    facets: MediaFacets.fromJson(v['facets']),
  );
}

class WebDavCatalog {
  WebDavCatalog(this.root) : pending = Queue.of([CatalogFolder(root)]);
  final String root;
  final _incrementalSeen = <String>{};
  final _knownMedia = <String, WebDavTitle>{};
  final _metadataCache = <String, Future<StorageDirectory>>{};
  // Keep a sorted, stable view across scan ticks. Updating one card is O(log n)
  // instead of sorting all titles whenever the UI rebuilds.
  final _sortKeys = <String, (int, String, String)>{};
  final _ordered = SplayTreeMap<(int, String, String), WebDavTitle>((a, b) {
    var c = a.$1.compareTo(b.$1);
    if (c == 0) c = a.$2.compareTo(b.$2);
    if (c == 0) c = a.$3.compareTo(b.$3);
    return c;
  });
  int titleRevision = 0;
  Iterable<WebDavTitle> get sortedTitles => _ordered.values;
  void noteMetadataChanged(WebDavTitle title, {bool facetsChanged = false}) {
    final nextKey = (
      -(title.poster != null ? 4 : 0) -
          (title.imdb != null || title.tmdb != null ? 2 : 0) -
          (title.year != null ? 1 : 0),
      title.metadataTitle ?? title.title,
      title.key,
    );
    final old = _sortKeys[title.key];
    if (old == nextKey) {
      if (facetsChanged) titleRevision++;
      return;
    }
    if (old != null) _ordered.remove(old);
    _ordered[nextKey] = title;
    _sortKeys[title.key] = nextKey;
    titleRevision++;
  }

  /// IDs from work-level NFOs or confirmed metadata must not compete with
  /// episode-level or old unverified IDs. A manual verified match wins.
  void _applyVerifiedIds(WebDavTitle title, String? imdb, String? tmdb) {
    if (!title.verifiedImdb && imdb != null && _imdbId.hasMatch(imdb)) {
      title.imdb = _imdbId.firstMatch(imdb)?.group(0)?.toLowerCase();
      title.verifiedImdb = true;
    }
    if (!title.verifiedTmdb &&
        tmdb != null &&
        RegExp(r'^\d{1,12}$').hasMatch(tmdb)) {
      title.tmdb = tmdb;
      title.verifiedTmdb = true;
    }
  }

  /// Explicit incremental scan traverses by listing directories only. Existing
  /// cards, episode URLs and metadata remain available throughout.
  void queueIncremental() {
    if (pending.isNotEmpty) return;
    _incrementalSeen.clear();
    _metadataCache.clear();
    pending.add(CatalogFolder(root, refresh: true));
  }

  Future<StorageDirectory> _metadataDirectory(
    WebDavStorageProvider provider,
    String path,
  ) {
    final cached = _metadataCache.remove(path);
    final result = cached ?? provider.listMetadataDirectory(path);
    _metadataCache[path] = result;
    if (_metadataCache.length > 64)
      _metadataCache.remove(_metadataCache.keys.first);
    return result;
  }

  /// Upgrade metadata of old cards on demand without reindexing their media.
  Future<bool> repairTitle(
    WebDavStorageProvider provider,
    WebDavTitle t, {
    void Function()? onRetry,
  }) async {
    if (t.episodes.isEmpty) return false;
    final media = t.orderedEpisodes.first;
    if (!provider.isAuthorizedMediaPath(media.path)) return false;
    var folder = parentFolder(media.path);
    if (t.series && _standaloneSeason(folderName(folder)) != null) {
      folder = parentFolder(folder);
    }
    final before = (
      t.imdb,
      t.tmdb,
      t.poster,
      t.year,
      t.metadataTitle,
      t.language,
      t.verifiedImdb,
      t.verifiedTmdb,
      t.facets,
    );
    final cleaned = normalTitle(t.title);
    if (titleUsable(cleaned) && cleaned != t.title) t.metadataTitle ??= cleaned;
    try {
      final listing = await _metadataDirectory(provider, folder);
      final side = listing.sidecars;
      final videos = listing.items.where((e) => !e.isDirectory).toList();
      final raw = stem(media.name);
      final nfo = t.series
          ? _named(side, ['tvshow.nfo'])
          : _named(side, ['$raw.nfo']) ??
                (videos.length == 1 ? _named(side, ['movie.nfo']) : null);
      if (nfo != null) {
        try {
          final meta = parseNfo(
            utf8.decode(
              await provider.readSidecar(nfo.path, maxBytes: 256 * 1024),
              allowMalformed: true,
            ),
          );
          // An episode or a group NFO is not an authoritative work identity.
          if (meta.series == t.series &&
              (t.series || meta.movie) &&
              !(t.verifiedImdb && meta.imdb != null && t.imdb != meta.imdb) &&
              !(t.verifiedTmdb && meta.tmdb != null && t.tmdb != meta.tmdb)) {
            _applyVerifiedIds(t, meta.imdb, meta.tmdb);
            t.enrichFacets(meta.facets);
            t.year ??= meta.year;
            t.language ??= meta.language;
            if (meta.title != null && titleUsable(meta.title!))
              t.metadataTitle = meta.title;
          }
        } catch (_) {
          onRetry?.call();
        }
      }
      if (t.series || videos.length == 1) {
        _applyVerifiedIds(
          t,
          _imdbId.firstMatch(folderName(folder))?.group(0),
          _tmdbId.firstMatch(folderName(folder))?.group(1),
        );
      }
      if (!t.series)
        _applyVerifiedIds(
          t,
          _imdbId.firstMatch(raw)?.group(0),
          _tmdbId.firstMatch(raw)?.group(1),
        );
      t.poster ??= _poster(
        side,
        video: t.series ? null : raw,
        folder: t.series || videos.length == 1,
      );
    } catch (_) {
      _metadataCache.remove(folder);
      onRetry?.call();
    }
    final changed =
        before !=
        (
          t.imdb,
          t.tmdb,
          t.poster,
          t.year,
          t.metadataTitle,
          t.language,
          t.verifiedImdb,
          t.verifiedTmdb,
          t.facets,
        );
    if (changed) noteMetadataChanged(t, facetsChanged: true);
    return changed;
  }

  final Queue<CatalogFolder> pending;
  final Map<String, WebDavTitle> titles = {};
  final Set<String> visited = {};
  final List<CatalogFolder> failed = [];
  int get errors => failed.length;
  void retryFailed() {
    pending.addAll(failed);
    failed.clear();
  }

  int fileCount = 0;
  int get scanned => visited.length;
  bool get complete => pending.isEmpty && errors == 0;
  Map<String, dynamic> toJson() => {
    'version': 2,
    'pending': pending.map((v) => v.toJson()).toList(),
    'titles': titles.values.map((v) => v.toJson()).toList(),
    'visited': visited.toList(),
    'failed': failed.map((f) => f.toJson()).toList(),
    if (_incrementalSeen.isNotEmpty)
      'incrementalSeen': _incrementalSeen.toList(),
  };

  /// Only immutable data/records travel to the worker. Never capture the
  /// provider, active futures or the page state.
  Future<String> encodeJson() => _encodeSnapshot(toJson());

  static Future<String> _encodeSnapshot(Map<String, dynamic> snapshot) async {
    // Only plain serializable records cross the isolate boundary. In
    // particular, never capture a catalog/provider with pending Futures.
    try {
      return await Isolate.run(() => jsonEncode(snapshot));
    } on UnsupportedError {
      return jsonEncode(snapshot);
    } on ArgumentError {
      return jsonEncode(snapshot);
    }
  }

  static Future<WebDavCatalog> restoreJson(String root, String data) async {
    // Decode plain JSON on the worker; construct the live SplayTreeMap,
    // comparator and catalog state on the receiving isolate (Android AOT
    // may reject transferring a live object with captured callbacks).
    Object? decoded;
    try {
      decoded = await Isolate.run(() => jsonDecode(data));
    } on UnsupportedError {
      decoded = jsonDecode(data);
    } on ArgumentError {
      decoded = jsonDecode(data);
    }
    if (decoded is! Map ||
        decoded['version'] != 2 ||
        decoded['titles'] is! List ||
        decoded['pending'] is! List ||
        decoded['visited'] is! List) {
      throw const FormatException('Unsupported WebDAV index format');
    }
    final catalog = WebDavCatalog.fromJson(root, decoded);
    if (catalog.fileCount == 0 &&
        (decoded['titles'] as List).isNotEmpty &&
        catalog.recoveredDiscarded > 0) {
      throw const FormatException('No valid entries in old WebDAV index');
    }
    return catalog;
  }

  /// Restoring the old index should tolerate a damaged single record rather
  /// than discarding a previously scanned 60k-file catalog. Reject paths
  /// outside this source before exposing them as cards or scan work.
  static bool _withinRoot(String root, String value) {
    final base = Uri.tryParse(root);
    final uri = Uri.tryParse(value);
    if (base == null || uri == null) return false;
    if (base.scheme != uri.scheme ||
        base.host != uri.host ||
        base.port != uri.port ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment)
      return false;
    final basePath = base.path.endsWith('/') ? base.path : '${base.path}/';
    if (uri.path != base.path && !uri.path.startsWith(basePath)) return false;
    return !uri.pathSegments.any(
      (v) => v == '.' || v == '..' || v.contains('/') || v.contains('\\'),
    );
  }

  int recoveredDiscarded = 0;
  factory WebDavCatalog.fromJson(String root, Map data) {
    if (data['version'] != 2) return WebDavCatalog(root);
    final c = WebDavCatalog(root);
    Iterable<Object?> values(dynamic input) => input is List ? input : const [];
    c.pending.clear();
    for (final v in values(data['visited'])) {
      if (v is String && _withinRoot(root, v)) {
        c.visited.add(v);
      } else {
        c.recoveredDiscarded++;
      }
    }
    final pendingPaths = <String>{};
    for (final v in values(data['pending'])) {
      try {
        final f = CatalogFolder.fromJson(v as Map);
        if (!_withinRoot(root, f.path)) throw const FormatException();
        if (pendingPaths.add(f.path)) c.pending.add(f);
      } catch (_) {
        c.recoveredDiscarded++;
      }
    }
    for (final value in values(data['titles'])) {
      try {
        final t = WebDavTitle.fromJson(value as Map);
        if (c.titles.containsKey(t.key)) {
          c.recoveredDiscarded++;
          continue;
        }
        t.episodes.removeWhere((episode) {
          if (!_withinRoot(root, episode.path) ||
              c._knownMedia.containsKey(episode.path)) {
            c.recoveredDiscarded++;
            return true;
          }
          c._knownMedia[episode.path] = t;
          return false;
        });
        if (t.episodes.isEmpty) {
          c.recoveredDiscarded++;
          continue;
        }
        if (t.poster != null && !_withinRoot(root, t.poster!)) t.poster = null;
        c.titles[t.key] = t;
        c.noteMetadataChanged(t);
        c.fileCount += t.episodes.length;
      } catch (_) {
        c.recoveredDiscarded++;
      }
    }
    for (final v in values(data['incrementalSeen'])) {
      if (v is String && _withinRoot(root, v)) c._incrementalSeen.add(v);
    }
    for (final v in values(data['failed'])) {
      try {
        final f = CatalogFolder.fromJson(v as Map);
        if (!_withinRoot(root, f.path)) throw const FormatException();
        if (pendingPaths.add(f.path)) c.failed.add(f);
      } catch (_) {
        c.recoveredDiscarded++;
      }
    }
    // An empty brand-new/corrupt snapshot can safely start discovery. Never
    // force a rescan just because one saved card or pending record is bad.
    if (c.titles.isEmpty && c.visited.isEmpty && c.pending.isEmpty) {
      c.pending.add(CatalogFolder(root));
    }
    return c;
  }
  static final _se = RegExp(
    r'(^|[ ._\-\[\(])S(\d{1,3})[ ._-]*E(\d{1,4})',
    caseSensitive: false,
  );
  static final _ep = RegExp(
    r'(?:第\s*([\d一二三四五六七八九十零〇]{1,4})\s*[集话話回]|(?:^|[ ._\-\[])EP(?:ISODE)?[ ._-]*(\d{1,4})(?:\D|$))',
    caseSensitive: false,
  );
  static final _season = RegExp(
    r'^(?:season[ ._-]*|s|第\s*)([\d一二三四五六七八九十零〇]{1,4})(?:\s*季)?$',
    caseSensitive: false,
  );
  static final _year = RegExp(
    r'(?:^|[\s.(\[（【])(19\d{2}|20\d{2})(?:$|[\s.)\]）】])',
  );
  static final _quality = RegExp(
    r'(?:^|[ ._\-])(2160p|1080p|720p|4k|bluray|blu-ray|webrip|web-dl|hdtv|x264|x265|hevc|avc|hdr|dv|aac|remux)(?:[ ._\-]|$)',
    caseSensitive: false,
  );
  static final _numbered = RegExp(r'^\s*(\d{1,4})(?:[ ._\-]+(.*))?$');
  static final _junk = RegExp(
    r'^(?:\d{1,4}[ ._\-]*)?(?:导读|预告片?|宣传片|试看|试播|sample|trailer|广告)(?:$|[ ._\-])|公众号|扫码关注|加微信|资源分享',
    caseSensitive: false,
  );
  static final _tmdbId = RegExp(
    r'(?:\{|\[|\b)tmdb(?:id)?[\s:=_-]+(\d{1,12})',
    caseSensitive: false,
  );
  static final _imdbId = RegExp(r'\btt\d{7,12}\b', caseSensitive: false);
  static final _embeddedSeason = RegExp(
    r'(?:第\s*([\d一二三四五六七八九十零〇]{1,4})\s*季|(?:^|[ ._-])season[ ._-]*(\d{1,3}))\s*$',
    caseSensitive: false,
  );
  static final _specialFolder = RegExp(
    r'^(specials?|ova|特别篇|特別篇|番外|特典)$',
    caseSensitive: false,
  );
  static int? _number(String? input) {
    if (input == null) return null;
    final arabic = int.tryParse(input);
    if (arabic != null) return arabic;
    const digits = '零一二三四五六七八九';
    final value = input.replaceAll('〇', '零');
    if (value == '十') return 10;
    if (value.contains('十')) {
      final parts = value.split('十');
      if (parts.length != 2 || parts[0].length > 1 || parts[1].length > 1)
        return null;
      final tens = parts[0].isEmpty ? 1 : digits.indexOf(parts[0]);
      final ones = parts[1].isEmpty ? 0 : digits.indexOf(parts[1]);
      return tens < 0 || ones < 0 ? null : tens * 10 + ones;
    }
    if (value.isEmpty || value.length > 4) return null;
    var result = 0;
    for (final char in value.split('')) {
      final digit = digits.indexOf(char);
      if (digit < 0) return null;
      result = result * 10 + digit;
    }
    return result;
  }

  static int? _standaloneSeason(String name) {
    if (_specialFolder.hasMatch(name.trim())) return 0;
    return _number(_season.firstMatch(name.trim())?.group(1));
  }

  static int? _folderSeason(String name) {
    final match = _embeddedSeason.firstMatch(name);
    return _standaloneSeason(name) ??
        _number(match?.group(1) ?? match?.group(2));
  }

  static final _tag = RegExp(
    r'[\[【(（](?:4k|8k|2160p|1080p|720p|hdr10\+?|hdr|dovi|dolby[ ._-]*vision|杜比视界|蓝光|国语中字|中字|双语字幕|简繁字幕|国英双语|内嵌字幕|高清|超清|完结|全集)[\]】)）]',
    caseSensitive: false,
  );
  static final _generic = RegExp(
    r'^(?:\d{1,4}|电影|剧集|电视剧|纪录片|动画|动漫|合集|合集资源|资源|视频|4k|1080p|(?:国产|欧美|日韩|经典|热门|高清|4k|科幻|动作|喜剧|恐怖|精选|最新|院线)(?:电影|影片|电视剧|剧集|资源|合集)|movies?|tv|series|documentary|anime)$',
    caseSensitive: false,
  );
  static bool isJunk(String name) => _junk.hasMatch(name.trim());
  static bool titleUsable(String name) =>
      name.trim().isNotEmpty &&
      !isJunk(name) &&
      !_generic.hasMatch(name.trim());
  static String normalTitle(String s) {
    var value = clean(s.replaceAll(_tag, ' ').trim());
    value = value
        .replaceAll(
          RegExp(
            r'\{(?:imdb|tmdb)[^}]*\}|\[(?:imdb|tmdb)[^\]]*\]',
            caseSensitive: false,
          ),
          '',
        )
        .trim();
    final year = RegExp(
      r'[\s(\[（【]+(19\d{2}|20\d{2})[\s)\]）】]*$',
    ).firstMatch(value);
    if (year != null && year.start > 0)
      value = value.substring(0, year.start).trim();
    return value;
  }

  static String stem(String name) => name.replaceFirst(RegExp(r'\.[^.]+$'), '');
  static String clean(String value) {
    final m = _quality.firstMatch(value);
    if (m != null) value = value.substring(0, m.start);
    return value
        .replaceAll(RegExp(r'[._]+'), ' ')
        .replaceAll(RegExp(r'[\s\-]+$'), '')
        .trim();
  }

  static String folderName(String path) =>
      Uri.parse(path).pathSegments.where((p) => p.isNotEmpty).lastOrNull ?? '';
  static String parentFolder(String path) {
    final uri = Uri.parse(path);
    final segments = uri.pathSegments.where((p) => p.isNotEmpty).toList();
    if (segments.isNotEmpty) segments.removeLast();
    return uri.replace(pathSegments: [...segments, '']).toString();
  }

  static StorageItem? _named(List<StorageItem> files, List<String> names) {
    for (final name in names) {
      for (final file in files) {
        if (file.name.toLowerCase() == name.toLowerCase()) return file;
      }
    }
    return null;
  }

  static String? _poster(
    List<StorageItem> files, {
    String? video,
    bool folder = true,
  }) {
    final names = <String>[];
    for (final ext in ['jpg', 'jpeg', 'png', 'webp']) {
      if (video != null) names.addAll(['$video-poster.$ext', '$video.$ext']);
      if (folder)
        names.addAll([
          'poster.$ext',
          'folder.$ext',
          'cover.$ext',
          'season-poster.$ext',
        ]);
    }
    return _named(files, names)?.path;
  }

  static ({
    String? title,
    String? year,
    bool series,
    bool movie,
    String? imdb,
    String? tmdb,
    String? language,
    MediaFacets? facets,
  })
  parseNfo(String source) {
    final root = XmlDocument.parse(source).rootElement;
    String? field(String name) {
      final v = root.getElement(name)?.innerText.trim();
      return v == null || v.isEmpty ? null : v;
    }

    String? unique(String type) =>
        field('${type}id') ??
        root
            .findElements('uniqueid')
            .where((e) => e.getAttribute('type')?.toLowerCase() == type)
            .firstOrNull
            ?.innerText
            .trim();
    final imdb = unique('imdb');
    final tmdb = unique('tmdb');
    final year = field('year') ?? field('premiered')?.split('-').first;
    final language = field('language');
    final facets = MediaFacets(
      genreNames: root.findElements('genre').map((e) => e.innerText),
      explicitCategories: root.findElements('tag').map((e) => e.innerText),
      productionCountries: root.findElements('country').map((e) => e.innerText),
    );
    return (
      facets: facets.hasMetadata ? facets : null,
      imdb: imdb == null
          ? null
          : _imdbId.firstMatch(imdb)?.group(0)?.toLowerCase(),
      tmdb: tmdb != null && RegExp(r'^\d{1,12}$').hasMatch(tmdb) ? tmdb : null,
      title: field('title'),
      year: year != null && RegExp(r'^(19|20)\d{2}$').hasMatch(year)
          ? year
          : null,
      language:
          language != null &&
              RegExp(r'^[a-zA-Z]{2,3}(?:-[a-zA-Z]{2,8})?$').hasMatch(language)
          ? language
          : null,
      series: root.name.local == 'tvshow',
      movie: root.name.local == 'movie',
    );
  }

  Future<void> step(
    WebDavStorageProvider provider, {
    bool Function()? cancelled,
  }) async {
    if (pending.isEmpty) return;
    // Do not remove the in-flight folder from a durable checkpoint until
    // all of its asynchronous reads are complete. Pausing retains it.
    final f = pending.first;
    if (f.refresh
        ? _incrementalSeen.contains(f.path)
        : visited.contains(f.path)) {
      pending.removeFirst();
      return;
    }
    StorageDirectory listing;
    try {
      listing = await provider.listDirectory(f.path);
    } catch (_) {
      if (!(cancelled?.call() ?? false)) {
        pending.removeFirst();
        failed.add(f);
      }
      return;
    }
    if (cancelled?.call() ?? false) return;
    final side = listing.sidecars;
    final videos = listing.items.where((v) => !v.isDirectory).toList();
    final preferred =
        _named(side, ['tvshow.nfo']) ??
        (videos.length == 1 ? _named(side, ['movie.nfo']) : null);
    String? title = f.title,
        year = f.year,
        imdb = f.imdb,
        tmdb = f.tmdb,
        language = f.language;
    var show = f.show;
    var facets = f.facets;
    final poster = f.poster ?? _poster(side);
    if (preferred != null) {
      try {
        final nfo = parseNfo(
          utf8.decode(
            await provider.readSidecar(preferred.path, maxBytes: 256 * 1024),
            allowMalformed: true,
          ),
        );
        if (nfo.series || (nfo.movie && show == null)) {
          title = nfo.title ?? title;
          year = nfo.year ?? year;
          imdb = nfo.imdb ?? imdb;
          tmdb = nfo.tmdb ?? tmdb;
          language = nfo.language ?? language;
          facets = nfo.facets ?? facets;
          if (nfo.series) show = f.path;
        }
      } catch (_) {}
    }
    if (cancelled?.call() ?? false) return;
    pending.removeFirst();
    visited.add(f.path);
    if (f.refresh) _incrementalSeen.add(f.path);
    final folder = folderName(f.path);
    final baseFolderTitle = normalTitle(folder);
    final numberedCount = videos
        .where((v) => !isJunk(stem(v.name)) && _numbered.hasMatch(stem(v.name)))
        .length;
    final standaloneSeason = _standaloneSeason(folder);
    final season = _folderSeason(folder);
    final seriesParent = standaloneSeason != null
        ? parentFolder(f.path)
        : f.path;
    for (final d in listing.items.where((i) => i.isDirectory)) {
      if (!(f.refresh
          ? _incrementalSeen.contains(d.path)
          : visited.contains(d.path)))
        pending.add(
          CatalogFolder(
            d.path,
            show: show ?? (season != null ? seriesParent : null),
            title: show != null ? title ?? folder : null,
            refresh: f.refresh,
            facets: show != null || _standaloneSeason(d.name) != null
                ? facets
                : null,
            poster: show != null || _standaloneSeason(d.name) != null
                ? poster
                : null,
            year: show != null || _standaloneSeason(d.name) != null
                ? year ?? _year.firstMatch(folder)?.group(1)
                : null,
            imdb: show != null || _standaloneSeason(d.name) != null
                ? imdb ?? _imdbId.firstMatch(folder)?.group(0)
                : null,
            tmdb: show != null || _standaloneSeason(d.name) != null
                ? tmdb ?? _tmdbId.firstMatch(folder)?.group(1)
                : null,
            language: show != null || _standaloneSeason(d.name) != null
                ? language
                : null,
          ),
        );
    }
    for (final video in videos) {
      final raw = stem(video.name);
      if (isJunk(raw)) continue;
      final known = _knownMedia[video.path];
      if (known != null) {
        var facetsChanged = false;
        if ((known.series && (show != null || season != null)) ||
            (!known.series && show == null && videos.length == 1)) {
          _applyVerifiedIds(known, imdb, tmdb);
          known.year ??= year;
          known.language ??= language;
          if (!(known.verifiedImdb && imdb != null && known.imdb != imdb) &&
              !(known.verifiedTmdb && tmdb != null && known.tmdb != tmdb)) {
            facetsChanged = known.enrichFacets(facets);
          }
          known.poster ??= known.series
              ? poster
              : _poster(side, video: raw, folder: videos.length == 1);
        }
        noteMetadataChanged(known, facetsChanged: facetsChanged);
        continue;
      }
      final numbered = _numbered.firstMatch(raw);
      final numberSeries =
          numbered != null &&
          numberedCount >= 2 &&
          titleUsable(baseFolderTitle);
      final se = _se.firstMatch(raw),
          ep = _ep.firstMatch(raw),
          number = RegExp(r'^\s*(\d{1,4})\s*$').firstMatch(raw);
      final isSeries =
          show != null ||
          se != null ||
          ep != null ||
          (season != null && (number != null || numbered != null)) ||
          numberSeries;
      if (isSeries) {
        final prefix = se != null
            ? clean(raw.substring(0, se.start))
            : ep != null
            ? clean(raw.substring(0, ep.start))
            : '';
        final display = normalTitle(
          title ??
              (season != null
                  ? folderName(seriesParent)
                  : numberSeries
                  ? baseFolderTitle
                  : prefix.isNotEmpty
                  ? prefix
                  : folderName(show ?? seriesParent)),
        );
        if (!titleUsable(display)) continue;
        final key =
            'tv:' + (show ?? seriesParent) + ':' + display.toLowerCase();
        final workFolder = folderName(show ?? seriesParent);
        final workImdb = imdb ?? _imdbId.firstMatch(workFolder)?.group(0);
        final workTmdb = tmdb ?? _tmdbId.firstMatch(workFolder)?.group(1);
        final t = titles.putIfAbsent(
          key,
          () => WebDavTitle(
            key,
            display,
            true,
            poster: poster,
            year: year ?? _year.firstMatch(folder)?.group(1),
            imdb: workImdb,
            tmdb: workTmdb,
            verifiedImdb: workImdb != null,
            verifiedTmdb: workTmdb != null,
            language: language,
            facets: facets,
          ),
        );
        t.poster ??= poster;
        t.year ??= year;
        _applyVerifiedIds(t, workImdb, workTmdb);
        t.language ??= language;
        final identityCompatible =
            !(t.verifiedImdb && workImdb != null && t.imdb != workImdb) &&
            !(t.verifiedTmdb && workTmdb != null && t.tmdb != workTmdb);
        noteMetadataChanged(
          t,
          facetsChanged: identityCompatible && t.enrichFacets(facets),
        );
        final s = se != null ? int.tryParse(se.group(2)!) : season ?? 1;
        final e = se != null
            ? int.tryParse(se.group(3)!)
            : ep != null
            ? _number(ep.group(1) ?? ep.group(2))
            : number != null
            ? int.tryParse(number.group(1)!)
            : numbered != null
            ? int.tryParse(numbered.group(1)!)
            : null;
        if (!t.episodes.any((x) => x.path == video.path)) {
          t.episodes.add(WebDavEpisode(video.name, video.path, s, e));
          _knownMedia[video.path] = t;
          fileCount++;
        }
      } else {
        var movieTitle = videos.length == 1
            ? title ?? normalTitle(raw)
            : normalTitle(raw);
        if (numbered != null && title == null) {
          final name = numbered.group(2)?.trim() ?? '';
          if (name.isNotEmpty) {
            movieTitle = normalTitle(name);
          } else if (videos.length == 1 && titleUsable(baseFolderTitle)) {
            movieTitle = baseFolderTitle;
          }
        }
        var movieYear = videos.length == 1 ? year : null;
        var movieFacets = videos.length == 1 ? facets : null;
        String? movieTmdb =
            tmdb ??
            _tmdbId.firstMatch(raw)?.group(1) ??
            (videos.length == 1 ? _tmdbId.firstMatch(folder)?.group(1) : null);
        String? movieLanguage = language;
        String? movieImdb =
            imdb ??
            _imdbId.firstMatch(raw)?.group(0) ??
            (videos.length == 1 ? _imdbId.firstMatch(folder)?.group(0) : null);
        final individual = _named(side, ['$raw.nfo']);
        if (individual != null && individual.path != preferred?.path) {
          try {
            final nfo = parseNfo(
              utf8.decode(
                await provider.readSidecar(
                  individual.path,
                  maxBytes: 256 * 1024,
                ),
                allowMalformed: true,
              ),
            );
            if (nfo.movie) {
              movieTitle = nfo.title ?? movieTitle;
              movieYear = nfo.year ?? movieYear;
              movieImdb = nfo.imdb ?? movieImdb;
              movieTmdb = nfo.tmdb ?? movieTmdb;
              movieLanguage = nfo.language ?? movieLanguage;
              movieFacets = nfo.facets ?? movieFacets;
            }
          } catch (_) {}
        }
        movieYear ??=
            _year.firstMatch(raw)?.group(1) ??
            (videos.length == 1 ? _year.firstMatch(folder)?.group(1) : null);
        if (!titleUsable(movieTitle) &&
            movieImdb == null &&
            movieTmdb == null &&
            title == null &&
            individual == null)
          continue;
        final key = 'movie:' + video.path;
        final t = titles.putIfAbsent(
          key,
          () => WebDavTitle(
            key,
            movieTitle.isEmpty ? video.name : movieTitle,
            false,
            poster: _poster(side, video: raw, folder: videos.length == 1),
            year: movieYear,
            imdb: movieImdb,
            tmdb: movieTmdb,
            verifiedImdb: movieImdb != null,
            verifiedTmdb: movieTmdb != null,
            language: movieLanguage,
            facets: movieFacets,
          ),
        );
        _applyVerifiedIds(t, movieImdb, movieTmdb);
        noteMetadataChanged(t);
        if (t.episodes.isEmpty) {
          t.episodes.add(WebDavEpisode(video.name, video.path, null, null));
          _knownMedia[video.path] = t;
          fileCount++;
        }
      }
    }
  }
}
