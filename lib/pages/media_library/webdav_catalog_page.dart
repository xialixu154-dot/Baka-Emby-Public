import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:baka/app/navigation.dart';
import 'package:baka/pages/media_library/webdav_detail_page.dart';
import 'package:baka/pages/media_library/media_facet_sheet.dart';
import 'package:baka/services/media/media_facets.dart';
import 'package:baka/models/bgm.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:baka/services/source/source_repository.dart';
import 'package:baka/pages/media_library/storage_browser_page.dart';
import 'package:baka/storage/webdav_playback_request.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/playback/data/history_repository.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_catalog_store.dart';
import 'package:baka/storage/webdav_history.dart';
import 'package:baka/storage/webdav_diagnostics.dart';
import 'package:baka/storage/webdav_poster_lookup.dart';
import 'package:baka/storage/webdav_metadata_assist.dart';
import 'package:baka/storage/webdav_metadata_options.dart';
import 'package:baka/storage/webdav_poster_disk_cache.dart';
import 'package:baka/storage/webdav_poster_thumbnail.dart';
import 'package:baka/pages/media_library/webdav_metadata_settings.dart';
import 'package:path_provider/path_provider.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:baka/pages/media_library/webdav_diagnostic_button.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';

class WebDavCatalogPage extends StatefulWidget {
  const WebDavCatalogPage({
    required this.config,
    this.inHome = false,
    this.providerOverride,
    this.lookupFactory,
    this.catalogDirectoryOverride,
    this.onPlaybackRequested,
    this.onDownloadRequested,
    super.key,
  });
  final StorageConfig config;
  final bool inHome;
  // Dependency injection enables UI regression with a real local catalog and
  // fixture clients, without contacting a private server or billable service.
  final WebDavStorageProvider? providerOverride;
  final WebDavPosterLookup Function()? lookupFactory;
  final Directory? catalogDirectoryOverride;
  final ValueChanged<PlaybackRequest>? onPlaybackRequested;
  final Future<void> Function(PlaybackRequest, List<int>)? onDownloadRequested;
  @override
  WebDavCatalogPageState createState() => WebDavCatalogPageState();
}

// A page is not the owner of the index. Route changes (including Downloads)
// must share the same live checkpoint and never race an older writer.
class _CatalogSession {
  WebDavCatalog? catalog;
  WebDavCatalogStore? store;
  Future<void> saving = Future.value();
  Future<void>? scanFlight;
  Future<CatalogLoadResult>? loadFlight;
  int users = 0, writes = 0;
  bool online = true;
}

class WebDavCatalogPageState extends State<WebDavCatalogPage>
    with WidgetsBindingObserver {
  bool _searchOpen = false;
  final _history = const WebDavHistoryStore();
  void openSearch() => unawaited(_showSearchHistory());
  late final _provider =
      widget.providerOverride ?? WebDavStorageProvider(widget.config);
  late final _key = sha256
      .convert(utf8.encode(_provider.rootPath + '\n' + widget.config.username))
      .toString();
  late WebDavCatalog _catalog = WebDavCatalog(_provider.rootPath);
  Box<String>? _posterCache;
  static final _sessions = <String, _CatalogSession>{};
  _CatalogSession? _session;
  bool _loadFailure = false;
  bool _migrated = false;
  static void _pruneSessions() {
    // Keep the latest idle index, not one giant in-memory library per account.
    for (final key in _sessions.keys.toList()) {
      if (_sessions.length <= 2) break;
      final s = _sessions[key]!;
      if (s.users == 0 &&
          s.writes == 0 &&
          s.scanFlight == null &&
          s.loadFlight == null) {
        _sessions.remove(key);
      }
    }
  }

  bool _explicitRepair = false;
  bool _checkpointFailed = false;
  WebDavPosterLookup _posterLookup = WebDavPosterLookup();
  WebDavMetadataOptions _metadataOptions = const WebDavMetadataOptions();
  WebDavPosterDiskCache? _disk;
  final _artWaiting = <String, _ArtworkJob>{};
  final _artActive = <String, Future<Uint8List?>>{};
  int _artRunning = 0, _artEpoch = 0;
  Timer? _backgroundTimer, _saveTimer, _metadataUiTimer;
  bool _backgroundActive = false, _visible = true, _scrolling = false;
  bool _appForeground = true;
  int _segmentSteps = 0;
  List<String> _backgroundKeys = const [];
  int _backgroundCursor = 0, _backgroundCount = -1;
  final _repairDone = <String>{};
  final _repairRetryAfter = <String, DateTime>{};
  final _localArtworkRetryAfter = <String, DateTime>{};
  int _retryAfter = 0;
  bool _onlinePosters = true;
  int _folderLimit = 10000, _videoLimit = 60000;
  bool get _atLimit =>
      _segmentSteps >= 10000 ||
      _catalog.scanned >= _folderLimit ||
      _catalog.fileCount >= _videoLimit;
  bool _loading = true, _running = false, _pause = true, _closed = false;
  String _query = '';
  int _filter = 0;
  MediaFacetFilter _facetFilter = const MediaFacetFilter();
  MediaFacetFilter? _sortedFacetFilter;
  List<WebDavTitle> _visibleCards = const [];
  WebDavCatalog? _sortedCatalog;
  int _sortedRevision = -1, _sortedFiles = -1, _sortedFilter = -1;
  String? _sortedQuery;
  final _images = <String, Future<Uint8List?>>{};
  final _retryAt = <String, DateTime>{};
  Timer? _artTimer;
  bool _checkingPoster = false;
  DateTime _saved = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _appForeground =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _load();
    _backgroundTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _prefetch(),
    );
    _artTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted ||
          _closed ||
          !_onlinePosters ||
          !_appForeground ||
          !_visible)
        return;
      final now = DateTime.now();
      final expired = _retryAt.entries
          .where((e) => !now.isBefore(e.value))
          .map((e) => e.key)
          .toList();
      if (expired.isNotEmpty) {
        setState(() {
          for (final key in expired) {
            _images.remove(key);
            _retryAt.remove(key);
          }
        });
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible =
        TickerMode.of(context) && (ModalRoute.of(context)?.isCurrent ?? true);
    if (_visible && _appForeground) {
      _resumeWhenVisible();
    } else if (_running && !_pause) {
      _pause = true;
      unawaited(_save());
    }
  }

  void _resumeWhenVisible() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _closed || !_visible || !_appForeground) return;
      _pumpArt();
      // Showing the wall never starts a directory scan. Only an explicit
      // Start/Continue/Check new button can do that.
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appForeground = state == AppLifecycleState.resumed;
    if (_appForeground) {
      _resumeWhenVisible();
    } else if (!_loading) {
      if (mounted) setState(() => _pause = true);
      unawaited(_save());
    }
  }

  Future<void> _setPaused(bool paused) async {
    if (!mounted || _closed) return;
    setState(() => _pause = paused);
    if (paused) await _save();
  }

  String? _metadataRead(String key) => _posterCache?.get(key);
  Future<void> _metadataWrite(String key, String value) async {
    final cache = _posterCache;
    if (cache == null) throw StateError('metadata cache unavailable');
    await cache.put(key, value);
  }

  void _configureLookup() {
    _artEpoch++;
    _posterLookup.dispose();
    for (final job in _artWaiting.values) {
      if (!job.result.isCompleted) job.result.complete(null);
    }
    _artWaiting.clear();
    _artActive.clear();
    _images.clear();
    _retryAt.clear();
    _posterLookup =
        widget.lookupFactory?.call() ??
        WebDavPosterLookup(
          tmdbToken: _metadataOptions.tmdbToken,
          assist:
              _metadataOptions.deepSeekEnabled &&
                  _metadataOptions.deepSeekKey.isNotEmpty &&
                  _posterCache != null
              ? DeepSeekMetadataAssist(
                  token: _metadataOptions.deepSeekKey,
                  readCache: _metadataRead,
                  writeCache: _metadataWrite,
                  diagnostic: WebDavPosterLookup.note,
                  dailyLimit: _metadataOptions.dailyLimit,
                )
              : null,
        );
  }

  Future<void> _openMetadataSettings() async {
    final updated = await showWebDavMetadataSettings(
      context,
      _metadataOptions,
      DeepSeekMetadataAssist.usageOf(_metadataRead),
      online: _onlinePosters,
      onOnlineChanged: _toggleOnline,
      onTestPoster: _testPoster,
      onRetryPoster: _retryArtwork,
    );
    if (updated == null || !mounted) return;
    try {
      await updated.save();
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法安全保存配置，请重试')));
      return;
    }
    if (!mounted) return;
    setState(() {
      _metadataOptions = updated;
      _retryAfter = DateTime.now().millisecondsSinceEpoch;
      _backgroundCursor = 0;
      _configureLookup();
    });
  }

  Future<void> _load() async {
    try {
      final dir =
          widget.catalogDirectoryOverride ??
          await getApplicationDocumentsDirectory();
      if (!mounted || _closed) return;
      final desktop =
          Platform.isLinux || Platform.isWindows || Platform.isMacOS;
      final legacy = widget.catalogDirectoryOverride == null && desktop
          ? Directory.fromUri(dir.uri.resolve('baka/hive/'))
          : dir;
      final proposed = WebDavCatalogStore(dir, _key, legacyDirectory: legacy);
      final old = _session;
      final session =
          old ?? (_sessions[proposed.sessionKey] ??= _CatalogSession());
      if (old == null) {
        session.users++;
        _session = session;
      }
      session.store ??= proposed;
      _pruneSessions();
      // No opening the legacy Hive append log in memory; read this exact
      // user's snapshot only. A damaged legacy file is never overwritten.
      _pause = true;
      await session.scanFlight;
      await session.saving;
      if (!mounted || _closed) return;
      final existing = session.catalog;
      if (existing != null) {
        _catalog = existing;
        _onlinePosters = session.online;
      } else {
        final flight = session.loadFlight ??= session.store!.load(
          _provider.rootPath,
        );
        late final CatalogLoadResult result;
        try {
          result = await flight;
        } finally {
          if (identical(session.loadFlight, flight)) session.loadFlight = null;
        }
        if (!mounted || _closed) return;
        _catalog = session.catalog ?? result.catalog;
        session.catalog ??= _catalog;
        _catalog = session.catalog!;
        _onlinePosters = session.online = result.online;
        _migrated = result.migrated;
        WebDavDiagnostics.recordIndex(
          'restore',
          result.migrated
              ? 'recovered'
              : _catalog.fileCount > 0
              ? 'complete'
              : 'empty',
          videos: _catalog.fileCount,
        );
      }
      _checkpointFailed = false;
      _loadFailure = false;
    } catch (error) {
      WebDavDiagnostics.recordIndex('restore', 'failed', error: error);
      _checkpointFailed = true;
      _loadFailure = true;
      _pause = true;
    }
    try {
      _posterCache = await Hive.openBox<String>('webdav_metadata_poster_v1');
    } catch (_) {}
    try {
      _metadataOptions = await WebDavMetadataOptions.load();
    } catch (_) {}
    try {
      final dir =
          widget.catalogDirectoryOverride ??
          await getApplicationDocumentsDirectory();
      Directory? legacy;
      try {
        final temporary = await getTemporaryDirectory();
        legacy = Directory('${temporary.path}/baka_webdav_posters_v1');
      } catch (_) {}
      _disk = WebDavPosterDiskCache(
        Directory('${dir.path}/baka_webdav_posters_v2'),
        legacyDirectory: legacy,
        byteLimit: null,
        fileLimit: null,
        thumbnailEncoder: WebDavPosterThumbnail.encode,
      );
      unawaited(_disk!.migrateLegacy());
    } catch (_) {}
    if (!mounted) return;
    _configureLookup();
    _folderLimit = _catalog.scanned + 10000;
    _videoLimit = _catalog.fileCount + 60000;
    setState(() => _loading = false);
    _resumeWhenVisible();
    // Show recovered cards first. A failed migration write must not hide
    // the existing in-memory index or modify the original legacy file.
    if (_migrated && !_loadFailure) {
      _migrated = false;
      unawaited(_save());
    }
  }

  Future<void> _retryIndex() async {
    if (_loading || _running || _session?.scanFlight != null) return;
    if (_loadFailure) {
      setState(() {
        _loading = true;
        _checkpointFailed = false;
      });
      await _load();
    } else {
      setState(() => _checkpointFailed = false);
      await _save();
    }
  }

  Future<void> _startNewIndex() async {
    if (!_loadFailure || _loading || _session?.scanFlight != null) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('保留旧缓存并新建索引？'),
        content: const Text('当前无法读取原索引。新建会从目录开始扫描，但不会删除原索引文件、已下载影片或账号。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('新建索引'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted || _closed) return;
    final session = _session;
    if (session == null || session.store == null) return;
    try {
      await session.store!.preserveFailedSnapshots();
      if (!mounted || _closed) return;
      setState(() {
        _catalog = WebDavCatalog(_provider.rootPath);
        session.catalog = _catalog;
        _loadFailure = false;
        _checkpointFailed = false;
        _pause = true;
      });
    } catch (error) {
      WebDavDiagnostics.recordIndex('retry', 'failed', error: error);
    }
  }

  Future<void> _save() {
    final session = _session;
    final store = session?.store;
    if (session == null ||
        store == null ||
        session.catalog == null ||
        _checkpointFailed ||
        _loadFailure)
      return Future.value();
    final catalog = session.catalog!;
    session.writes++;
    return session.saving = session.saving.then((_) async {
      try {
        final savedCount = await store.save(catalog);
        try {
          await store.setOnline(session.online);
        } catch (_) {}
        _saved = DateTime.now();
        WebDavDiagnostics.recordIndex('save', 'complete', videos: savedCount);
      } catch (error) {
        WebDavDiagnostics.recordIndex(
          'save',
          'failed',
          error: error,
          videos: catalog.fileCount,
        );
        if (mounted && !_closed)
          setState(() {
            _checkpointFailed = true;
            _pause = true;
          });
      } finally {
        session.writes--;
        _pruneSessions();
      }
    });
  }

  void _scheduleSave() {
    // Avoid persisting the whole 60k-video catalog on every poster result.
    _saveTimer ??= Timer(const Duration(seconds: 15), () {
      _saveTimer = null;
      unawaited(_save());
    });
  }

  Future<void> _scan() async {
    final session = _session;
    if (_running ||
        _closed ||
        _loading ||
        _checkpointFailed ||
        _pause ||
        !_visible ||
        !_appForeground ||
        session == null ||
        session.scanFlight != null)
      return;
    final flight = Completer<void>();
    session.scanFlight = flight.future;
    setState(() => _running = true);
    var ticks = 0;
    try {
      while (!_pause &&
          !_checkpointFailed &&
          !_closed &&
          _visible &&
          _appForeground &&
          _catalog.pending.isNotEmpty &&
          !_atLimit) {
        await _catalog.step(_provider, cancelled: () => _closed);
        // Finish only the directory already in flight on Pause. Its result
        // and child queue are committed; no previously read folder is lost.
        ticks++;
        _segmentSteps++;
        if (!_closed && mounted && (ticks < 6 || ticks % 12 == 0))
          setState(() {});
        if (DateTime.now().difference(_saved).inSeconds >= 30) await _save();
        // Yield and avoid flooding a shared WebDAV host.
        await Future<void>.delayed(const Duration(milliseconds: 65));
      }
    } finally {
      // Pause is sticky across route and lifecycle changes. No auto-resume.
      if (mounted && !_closed) {
        setState(() {
          _running = false;
          _pause = true;
        });
      }
      try {
        await _save();
      } finally {
        session.scanFlight = null;
        flight.complete();
        if (mounted && !_closed) setState(() {});
      }
    }
  }

  Future<void> _incremental() async {
    if (_running ||
        _closed ||
        _loading ||
        _checkpointFailed ||
        _session?.scanFlight != null)
      return;
    if (_catalog.pending.isEmpty) _catalog.queueIncremental();
    _folderLimit = _catalog.scanned + 10000;
    _videoLimit = _catalog.fileCount + 60000;
    _segmentSteps = 0;
    await _setPaused(false);
    if (mounted) await _scan();
  }

  @override
  void dispose() {
    _closed = true;
    _pause = true;
    WidgetsBinding.instance.removeObserver(this);
    _artTimer?.cancel();
    _backgroundTimer?.cancel();
    _metadataUiTimer?.cancel();
    _saveTimer?.cancel();
    _saveTimer = null;
    // Always flush the live checkpoint when leaving, even if there was no
    // poster timer scheduled. The in-flight scan also flushes on completion.
    if (!_loading) unawaited(_save());
    if (_session case final session?) {
      session.users--;
    }
    _pruneSessions();
    _artEpoch++;
    for (final job in _artWaiting.values) {
      if (!job.result.isCompleted) job.result.complete(null);
    }
    _artWaiting.clear();
    _provider.dispose();
    _posterLookup.dispose();
    super.dispose();
  }

  Future<void> _toggleOnline(bool enabled) async {
    setState(() {
      _onlinePosters = enabled;
      _configureLookup();
      if (enabled) _backgroundCursor = 0;
    });
    try {
      if (_session case final session?) {
        session.online = enabled;
        await session.store?.setOnline(enabled);
      }
    } catch (_) {}
  }

  Future<void> _continueScan() async {
    if (_running || _checkpointFailed || _session?.scanFlight != null) return;
    if (_atLimit) {
      _folderLimit = _catalog.scanned + 10000;
      _videoLimit = _catalog.fileCount + 60000;
      _segmentSteps = 0;
    }
    await _setPaused(false);
    if (mounted) await _scan();
  }

  Future<bool> _validImage(Uint8List bytes) async {
    if (bytes.isEmpty || _closed) return false;
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? frame;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width <= 0 ||
          descriptor.height <= 0 ||
          descriptor.width > 8192 ||
          descriptor.height > 8192 ||
          descriptor.width * descriptor.height > 20000000)
        return false;
      codec = await descriptor.instantiateCodec(targetWidth: 64);
      frame = (await codec.getNextFrame()).image;
      return frame.width > 0 && frame.height > 0;
    } catch (_) {
      return false;
    } finally {
      frame?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  String _titleKey(WebDavTitle t) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            '#',
            WebDavPosterLookup.normalize(t.metadataTitle ?? t.title),
            t.year ?? '',
            t.series,
            t.verifiedImdb ? (t.imdb ?? '') : '',
            t.verifiedTmdb ? (t.tmdb ?? '') : '',
          ]),
        ),
      )
      .toString();
  String _manualKey(WebDavTitle t) =>
      'manual:' + sha256.convert(utf8.encode(_key + '|' + t.key)).toString();
  PosterMatch? _readMatch(String key) {
    try {
      final saved = _posterCache?.get(key);
      if (saved == null) return null;
      final match = PosterMatch.fromJson(jsonDecode(saved) as Map);
      return WebDavPosterLookup.allowedImage(match.url) ? match : null;
    } catch (_) {
      return null;
    }
  }

  void _rememberVerified(
    WebDavTitle t,
    PosterMatch match, {
    bool manual = false,
  }) {
    final before = (
      t.facets,
      t.imdb,
      t.tmdb,
      t.metadataTitle,
      t.year,
      t.verifiedImdb,
      t.verifiedTmdb,
    );
    if (manual) {
      t.facets = match.facets;
      t.imdb = match.verifiedImdb;
      t.verifiedImdb = t.imdb != null;
      t.tmdb = match.verifiedTmdb;
      t.verifiedTmdb = t.tmdb != null;
      if (match.title != null && safeMediaTitle(match.title!))
        t.metadataTitle = match.title;
      if (match.year != null) t.year = match.year;
    } else {
      // Facets belong to the same verified identity, not just a similar title.
      final identityCompatible =
          !(t.verifiedImdb &&
              match.verifiedImdb != null &&
              t.imdb != match.verifiedImdb) &&
          !(t.verifiedTmdb &&
              match.verifiedTmdb != null &&
              t.tmdb != match.verifiedTmdb);
      if (identityCompatible) t.enrichFacets(match.facets);
      // If a trusted NFO id already exists, don't overwrite it with inferred metadata.
      if (!t.verifiedImdb &&
          match.verifiedImdb != null &&
          (!t.verifiedTmdb || match.verifiedTmdb == t.tmdb)) {
        t.imdb = match.verifiedImdb;
        t.verifiedImdb = true;
      }
      if (!t.verifiedTmdb &&
          match.verifiedTmdb != null &&
          (!t.verifiedImdb || match.verifiedImdb == t.imdb)) {
        t.tmdb = match.verifiedTmdb;
        t.verifiedTmdb = true;
      }
      t.year ??= match.year;
      if (t.metadataTitle == null &&
          match.title != null &&
          safeMediaTitle(match.title!))
        t.metadataTitle = match.title;
    }
    if (before !=
        (
          t.facets,
          t.imdb,
          t.tmdb,
          t.metadataTitle,
          t.year,
          t.verifiedImdb,
          t.verifiedTmdb,
        )) {
      _catalog.noteMetadataChanged(t, facetsChanged: true);
      _scheduleSave();
      _scheduleUiRefresh();
    }
  }

  void _scheduleUiRefresh() {
    if (!mounted || _closed || _scrolling) return;
    _metadataUiTimer ??= Timer(const Duration(milliseconds: 700), () {
      _metadataUiTimer = null;
      if (mounted && !_closed && !_scrolling) setState(() {});
    });
  }

  bool _currentArt(int epoch) => !_closed && epoch == _artEpoch;

  Future<Uint8List?> _remoteImage(
    PosterMatch match,
    WebDavPosterLookup lookup,
    int epoch,
  ) async {
    if (!WebDavPosterLookup.allowedImage(match.url) || !_currentArt(epoch))
      return null;
    final cached = await _disk?.read(match.url);
    if (!_currentArt(epoch)) return null;
    if (cached != null) {
      if (await _validImage(cached) && _currentArt(epoch)) return cached;
      await _disk?.remove(match.url);
    }
    if (!_onlinePosters || !_currentArt(epoch)) return null;
    final image = await lookup.image(match.url);
    final valid = image != null && await _validImage(image);
    if (valid && _currentArt(epoch)) {
      unawaited(_disk?.write(match.url, image!) ?? Future.value());
      return image;
    }
    if (image != null) WebDavPosterLookup.note('imageDecode', 'invalidImage');
    return null;
  }

  Future<Uint8List?> _fetchArtwork(
    WebDavTitle t,
    bool visible,
    int epoch,
  ) async {
    final lookup = _posterLookup;
    if (!_currentArt(epoch)) return null;
    try {
      // Explicit corrections always take precedence over a stale local poster.
      final manual = _readMatch(_manualKey(t));
      if (manual != null) {
        final image = await _remoteImage(manual, lookup, epoch);
        if (image != null && _currentArt(epoch))
          _rememberVerified(t, manual, manual: true);
        return image;
      }
      // Old indexes can be repaired lazily; no compulsory full re-scan.
      final repairKey =
          'repair:v2:' +
          sha256.convert(utf8.encode(_key + '|' + t.key)).toString();
      final repairedAt = int.tryParse(_posterCache?.get(repairKey) ?? '') ?? 0;
      final needsRepair =
          (t.poster == null || (!t.verifiedImdb && !t.verifiedTmdb));
      if (_explicitRepair &&
          needsRepair &&
          !_repairDone.contains(repairKey) &&
          !DateTime.now().isBefore(
            _repairRetryAfter[repairKey] ??
                DateTime.fromMillisecondsSinceEpoch(0),
          ) &&
          DateTime.now().millisecondsSinceEpoch - repairedAt > 21600000) {
        _repairDone.add(repairKey);
        if (_repairDone.length > 512) _repairDone.remove(_repairDone.first);
        var failed = false;
        final changed = await _catalog.repairTitle(
          _provider,
          t,
          onRetry: () {
            failed = true;
          },
        );
        if (!_currentArt(epoch)) return null;
        if (failed) {
          _repairDone.remove(repairKey);
          _repairRetryAfter[repairKey] = DateTime.now().add(
            const Duration(minutes: 5),
          );
          if (_repairRetryAfter.length > 512)
            _repairRetryAfter.remove(_repairRetryAfter.keys.first);
        } else {
          _repairRetryAfter.remove(repairKey);
          try {
            await _posterCache?.put(
              repairKey,
              DateTime.now().millisecondsSinceEpoch.toString(),
            );
          } catch (_) {}
        }
        if (changed) {
          _scheduleSave();
          _scheduleUiRefresh();
        }
      }
      final local = t.poster;
      final localCacheKey = local == null
          ? null
          : 'local:' + _key + '|' + local;
      // Successful local sidecars survive reopen and DNS outages. Scope to
      // the authorized source; disk cache hashes the entire key.
      Uint8List? cachedLocal;
      if (localCacheKey != null && _currentArt(epoch)) {
        final cached = await _disk?.read(localCacheKey);
        if (!_currentArt(epoch)) return null;
        if (cached != null) {
          if (await _validImage(cached) && _currentArt(epoch)) {
            if (!_explicitRepair) return cached;
            cachedLocal = cached;
          } else {
            await _disk?.remove(localCacheKey);
          }
        }
      }
      if (local != null &&
          _currentArt(epoch) &&
          !DateTime.now().isBefore(
            _localArtworkRetryAfter[local] ??
                DateTime.fromMillisecondsSinceEpoch(0),
          )) {
        try {
          final bytes = await _provider.readSidecar(
            local,
            maxBytes: 2 * 1024 * 1024,
          );
          if (await _validImage(bytes) && _currentArt(epoch)) {
            WebDavPosterLookup.note('localPoster', 'complete');
            if (localCacheKey != null) {
              unawaited(_disk?.write(localCacheKey, bytes) ?? Future.value());
            }
            return bytes;
          }
          WebDavPosterLookup.note('localPoster', 'invalidImage');
        } catch (error) {
          WebDavPosterLookup.note(
            'localPoster',
            error is FormatException ? 'invalidSidecar' : 'failed',
          );
        }
        _localArtworkRetryAfter[local] = DateTime.now().add(
          const Duration(minutes: 5),
        );
        if (_localArtworkRetryAfter.length > 512)
          _localArtworkRetryAfter.remove(_localArtworkRetryAfter.keys.first);
      }
      if (!_currentArt(epoch)) return null;
      // Explicit retry must not discard a usable offline poster when the
      // sidecar server or its redirect target cannot be reached.
      if (cachedLocal != null) return cachedLocal;
      final key = _titleKey(t);
      var match = _readMatch(key);
      // Recover the previous version's exact-title Cinemeta metadata cache
      // only when it didn't depend on an unverified old work identifier.
      if (match == null &&
          (t.imdb == null || t.verifiedImdb) &&
          t.tmdb == null) {
        final legacy = sha256
            .convert(
              utf8.encode(
                '#' +
                    WebDavPosterLookup.normalize(t.title) +
                    '|' +
                    (t.year ?? '') +
                    '|' +
                    t.series.toString() +
                    '|' +
                    (t.imdb ?? ''),
              ),
            )
            .toString();
        final prior = _readMatch(legacy);
        if (prior?.source == 'Cinemeta') match = prior;
      }

      if (match != null) {
        final image = await _remoteImage(match, lookup, epoch);
        if (image != null && _currentArt(epoch)) {
          _rememberVerified(t, match);
          final newKey = _titleKey(t);
          if (_readMatch(newKey) == null) {
            try {
              await _posterCache?.put(newKey, jsonEncode(match.toJson()));
            } catch (_) {}
          }
          return image;
        }
        // A slow/unreachable image CDN is not evidence of a wrong match.
        // Use the already verified IMDb ID for an independent poster only;
        // never switch to an ambiguous title or discard a verified TMDB ID.
        if (!_explicitRepair) {
          final imdb = t.verifiedImdb ? t.imdb : match.verifiedImdb;
          if (match.source != 'Cinemeta' &&
              WebDavPosterLookup.validImdbId(imdb) &&
              _onlinePosters &&
              _currentArt(epoch)) {
            final alternate = await lookup.lookup(
              title: t.metadataTitle ?? t.title,
              series: t.series,
              year: t.year,
              imdb: imdb,
              onlyId: true,
              visible: visible,
              allowAi: false,
              excludedSources: {match.source, 'TMDB', 'Bangumi'},
            );
            if (alternate != null &&
                alternate.verifiedImdb == imdb &&
                alternate.url != match.url) {
              final bytes = await _remoteImage(alternate, lookup, epoch);
              if (bytes != null && _currentArt(epoch)) {
                _rememberVerified(t, alternate);
                try {
                  final encoded = jsonEncode(alternate.toJson());
                  await _posterCache?.put(key, encoded);
                  final enriched = _titleKey(t);
                  if (enriched != key)
                    await _posterCache?.put(enriched, encoded);
                } catch (_) {}
                return bytes;
              }
            }
          }
          return null;
        }
        // Explicit repair may seek an alternative, but retains the old match
        // until a replacement is independently verified and usable.
      }
      if (!_onlinePosters ||
          !_currentArt(epoch) ||
          (!WebDavPosterLookup.validTitle(t.metadataTitle ?? t.title) &&
              !t.verifiedImdb &&
              !t.verifiedTmdb))
        return null;
      final missAt =
          int.tryParse(_posterCache?.get('miss:v3:' + key) ?? '') ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (missAt >= _retryAfter && now - missAt < 300000) return null;
      final resolution = await lookup.lookupResult(
        title: t.metadataTitle ?? t.title,
        series: t.series,
        year: t.year,
        imdb: t.verifiedImdb ? t.imdb : null,
        tmdb: t.verifiedTmdb ? t.tmdb : null,
        visible: visible,
      );
      if (!_currentArt(epoch)) return null;
      final previousMatch = match;
      match = resolution.match;
      if (match != null) {
        // Store verified metadata even if downloading its poster times out.
        // Don't replace a prior cached identity until the new image succeeds.
        if (previousMatch == null) {
          try {
            await _posterCache?.put(key, jsonEncode(match.toJson()));
          } catch (_) {}
        }
        var image = await _remoteImage(match, lookup, epoch);
        if (image == null && _currentArt(epoch)) {
          final alternative = await lookup.lookup(
            title: t.metadataTitle ?? t.title,
            series: t.series,
            year: t.year,
            imdb: t.verifiedImdb ? t.imdb : match.verifiedImdb,
            tmdb: t.verifiedTmdb ? t.tmdb : match.verifiedTmdb,
            visible: visible,
            allowAi: false,
            excludedSources: {match.source},
          );
          if (alternative != null && alternative.url != match.url) {
            final bytes = await _remoteImage(alternative, lookup, epoch);
            if (bytes != null) {
              image = bytes;
              match = alternative;
            }
          }
        }
        if (image != null && _currentArt(epoch)) {
          _rememberVerified(t, match);
          final encoded = jsonEncode(match.toJson());
          try {
            // Cache both the original and enriched identity to avoid rework.
            await _posterCache?.put(key, encoded);
            final enriched = _titleKey(t);
            if (enriched != key) await _posterCache?.put(enriched, encoded);
          } catch (_) {}
          return image;
        }
      }
      // Only an actual no-match may be cached. Outages, queue backpressure
      // and image fetch failures must retry without suppressing metadata.
      if (_currentArt(epoch) &&
          previousMatch == null &&
          match == null &&
          resolution.state == PosterLookupState.noMatch) {
        try {
          await _posterCache?.put(
            'miss:v3:' + key,
            DateTime.now().millisecondsSinceEpoch.toString(),
          );
        } catch (_) {}
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  String _artKey(WebDavTitle t) =>
      t.key + '|' + (t.poster ?? '') + '|' + _artEpoch.toString();
  Future<Uint8List?> _scheduleArt(WebDavTitle t, {required bool visible}) {
    if (_closed) return Future.value(null);
    final key = _artKey(t);
    final active = _artActive[key];
    if (active != null) return active;
    final waiting = _artWaiting[key];
    if (waiting != null) {
      if (visible) waiting.visible = true;
      return waiting.result.future;
    }
    if (_artWaiting.length >= 48) return Future.value(null);
    final job = _ArtworkJob(t, visible);
    _artWaiting[key] = job;
    _pumpArt();
    return job.result.future;
  }

  void _pumpArt() {
    while (!_closed &&
        _visible &&
        _appForeground &&
        _artRunning < 3 &&
        _artWaiting.isNotEmpty) {
      final first =
          _artWaiting.entries.where((e) => e.value.visible).firstOrNull ??
          _artWaiting.entries.first;
      final key = first.key, job = first.value, epoch = _artEpoch;
      _artWaiting.remove(key);
      _artRunning++;
      _artActive[key] = job.result.future;
      unawaited(() async {
        Uint8List? bytes;
        try {
          bytes = await _fetchArtwork(job.title, job.visible, epoch);
        } catch (_) {
        } finally {
          _artRunning--;
          if (identical(_artActive[key], job.result.future))
            _artActive.remove(key);
          if (!job.result.isCompleted)
            job.result.complete(_currentArt(epoch) ? bytes : null);
          _pumpArt();
        }
      }());
    }
  }

  Future<Uint8List?> _art(WebDavTitle t) {
    final key = _artKey(t);
    final old = _images.remove(key);
    final result =
        old ??
        _scheduleArt(t, visible: true).then((bytes) {
          if (bytes == null && !_closed) {
            _retryAt[key] = DateTime.now().add(
              Duration(
                seconds: _artWaiting.isNotEmpty || _artRunning >= 3 ? 10 : 90,
              ),
            );
            if (_retryAt.length > 120) _retryAt.remove(_retryAt.keys.first);
          }
          return bytes;
        });
    _images[key] = result;
    if (_images.length > 32) {
      final evicted = _images.keys.first;
      _images.remove(evicted);
      _retryAt.remove(evicted);
    }
    return result;
  }

  Future<void> _prefetch() async {
    if (!mounted ||
        _closed ||
        _loading ||
        _running ||
        !_visible ||
        !_appForeground ||
        !_onlinePosters ||
        !_metadataOptions.background ||
        _backgroundActive ||
        _artRunning > 0 ||
        _artWaiting.isNotEmpty)
      return;
    if (_backgroundCount != _catalog.titles.length) {
      _backgroundKeys = _catalog.titles.keys.toList(growable: false);
      _backgroundCount = _backgroundKeys.length;
      _backgroundCursor = 0;
    }
    // Don't rescan a huge catalog after each timeout. Continue where left off.
    if (_backgroundCursor >= _backgroundKeys.length) return;
    _backgroundActive = true;
    try {
      for (
        var attempts = 0;
        attempts < 12 && _backgroundCursor < _backgroundKeys.length;
        attempts++
      ) {
        final title = _catalog.titles[_backgroundKeys[_backgroundCursor++]];
        if (title == null || _images.containsKey(_artKey(title))) continue;
        await _scheduleArt(title, visible: false);
        break;
      }
    } finally {
      _backgroundActive = false;
    }
  }

  void _retryArtwork() {
    // A metadata-directory repair is explicit, never a side effect of
    // reopening the wall. Ordinary matching still uses cached NFO/IDs,
    // local poster paths and online film databases.
    _explicitRepair = true;
    _repairRetryAfter.clear();
    _localArtworkRetryAfter.clear();
    setState(() {
      _retryAfter = DateTime.now().millisecondsSinceEpoch;
      _configureLookup();
      _backgroundCursor = 0;
    });
  }

  Future<void> _posterActions(WebDavTitle t) async {
    final selected = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              title: Text(t.metadataTitle ?? t.title),
              subtitle: const Text('海报匹配'),
            ),
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('重新匹配海报'),
              onTap: () => Navigator.pop(ctx, 'retry'),
            ),
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('手动纠正匹配'),
              onTap: () => Navigator.pop(ctx, 'manual'),
            ),
            if (_readMatch(_manualKey(t)) != null)
              ListTile(
                leading: const Icon(Icons.undo),
                title: const Text('移除手动海报覆盖'),
                onTap: () => Navigator.pop(ctx, 'reset'),
              ),
          ],
        ),
      ),
    );
    if (!mounted || selected == null) return;
    if (selected == 'manual') {
      await _manualCorrect(t);
      return;
    }
    if (selected == 'reset') {
      try {
        final saved = _posterCache?.get(_manualKey(t));
        final previous = saved == null
            ? null
            : (jsonDecode(saved) as Map)['previous'];
        await _posterCache?.delete(_manualKey(t));
        if (previous is Map) {
          t.imdb = previous['imdb'] as String?;
          t.verifiedImdb = previous['verifiedImdb'] == true;
          t.tmdb = previous['tmdb'] as String?;
          t.verifiedTmdb = previous['verifiedTmdb'] == true;
          t.metadataTitle = previous['title'] as String?;
          t.year = previous['year'] as String?;
          t.facets = MediaFacets.fromJson(previous['facets']);
          _catalog.noteMetadataChanged(t, facetsChanged: true);
          _scheduleSave();
        }
      } catch (_) {}
    }
    try {
      await _posterCache?.delete(_titleKey(t));
      await _posterCache?.delete('miss:' + _titleKey(t));
      await _posterCache?.delete('miss:v3:' + _titleKey(t));
    } catch (_) {}
    if (mounted) _retryArtwork();
  }

  Future<void> _manualCorrect(WebDavTitle t) async {
    if (!_onlinePosters) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先开启联网匹配海报')));
      return;
    }
    final name = TextEditingController(text: t.metadataTitle ?? t.title),
        year = TextEditingController(text: t.year ?? ''),
        id = TextEditingController();
    String? error;
    (String, String?, String?, String?)? query;
    try {
      query = await showDialog<(String, String?, String?, String?)>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) => AlertDialog(
            title: const Text('手动纠正匹配'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: name,
                    decoration: const InputDecoration(labelText: '正确片名'),
                  ),
                  TextField(
                    controller: year,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '年份（可选）'),
                  ),
                  TextField(
                    controller: id,
                    decoration: const InputDecoration(
                      labelText: 'IMDb tt… 或 TMDB 数字编号（可选）',
                    ),
                  ),
                  if (error != null)
                    Text(
                      error!,
                      style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final n = name.text.trim(),
                      y = year.text.trim(),
                      value = id.text.trim();
                  final imdb = WebDavPosterLookup.validImdbId(value)
                          ? value
                          : null,
                      tmdb = WebDavPosterLookup.validTmdbId(value)
                          ? value
                          : null;
                  if ((!WebDavPosterLookup.validTitle(n) &&
                          imdb == null &&
                          tmdb == null) ||
                      (y.isNotEmpty &&
                          !RegExp(r'^(19|20)\d{2}$').hasMatch(y)) ||
                      (value.isNotEmpty && imdb == null && tmdb == null)) {
                    update(() => error = '请填写有效片名、年份或影视编号');
                    return;
                  }
                  if (tmdb != null && _metadataOptions.tmdbToken.isEmpty) {
                    update(
                      () =>
                          error = '按 TMDB 编号查找需要在海报设置填写你自己的 Read Access Token',
                    );
                    return;
                  }
                  Navigator.pop(ctx, (n, y.isEmpty ? null : y, imdb, tmdb));
                },
                child: const Text('查询'),
              ),
            ],
          ),
        ),
      );
    } finally {
      name.dispose();
      year.dispose();
      id.dispose();
    }
    if (query == null || !mounted) return;
    final epoch = _artEpoch, lookup = _posterLookup;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('正在核对真实影视资料…')));
    final match = await lookup.lookup(
      title: query.$1,
      series: t.series,
      year: query.$2,
      imdb: query.$3,
      tmdb: query.$4,
      onlyId: query.$3 != null || query.$4 != null,
      allowAi: false,
    );
    final image = match == null
        ? null
        : await _remoteImage(match, lookup, epoch);
    if (!mounted || !_currentArt(epoch)) return;
    if (match == null || image == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有找到唯一、可验证的海报，请检查片名、年份或编号')),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认这个匹配？'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 180,
              child: Image.memory(image, fit: BoxFit.contain),
            ),
            Text(
              [
                match.title ?? query!.$1,
                if (match.year != null) match.year!,
                match.source,
                match.id,
              ].join(' · '),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存匹配'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_currentArt(epoch)) return;
    try {
      final raw = _posterCache?.get(_manualKey(t));
      Map? previous;
      try {
        if (raw != null)
          previous = (jsonDecode(raw) as Map)['previous'] as Map?;
      } catch (_) {}
      await _metadataWrite(
        _manualKey(t),
        jsonEncode({
          ...match.toJson(),
          'previous':
              previous ??
              {
                'imdb': t.imdb,
                'verifiedImdb': t.verifiedImdb,
                'tmdb': t.tmdb,
                'verifiedTmdb': t.verifiedTmdb,
                'title': t.metadataTitle,
                'year': t.year,
                if (t.facets?.hasMetadata == true) 'facets': t.facets!.toJson(),
              },
        }),
      );
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法保存手动匹配')));
      return;
    }
    if (!mounted) return;
    setState(() {
      _configureLookup();
      _rememberVerified(t, match, manual: true);
      _sortedCatalog = null;
      final key = _artKey(t);
      _images[key] = Future.value(image);
      _retryAt.remove(key);
    });
  }

  Future<void> _testPoster() async {
    if (_checkingPoster) return;
    setState(() => _checkingPoster = true);
    final fetched = await _posterLookup.testKnownPoster();
    final bytes = fetched != null && await _validImage(fetched)
        ? fetched
        : null;
    if (!mounted) return;
    setState(() => _checkingPoster = false);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(bytes == null ? '海报网络测试失败' : '海报网络测试成功'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (bytes != null)
              SizedBox(
                height: 220,
                child: Image.memory(
                  bytes,
                  fit: BoxFit.contain,
                  errorBuilder: (_, __, ___) => const Text('收到图片数据，但解码失败'),
                ),
              ),
            Text(
              bytes == null
                  ? '请复制右上角诊断。目录正常不代表海报接口可用。'
                  : '固定样片《星际穿越》的海报可读取；实际片名仍须准确匹配。',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _submitSearch(String value) async {
    final term = value.trim();
    if (_query != term && mounted) setState(() => _query = term);
    try {
      await _history.recordSearch(_provider.routeScope, term);
    } catch (_) {
      // Search works even if the local history disk write fails.
    }
  }

  // All input belongs to a second-level sheet, not the compact poster wall.
  // Cancelling the sheet changes neither the current query nor its history.
  Future<void> _showSearchHistory() async {
    if (_searchOpen || _loading || !mounted || _closed) return;
    _searchOpen = true;
    final scope = _provider.routeScope;
    var draft = _query;
    String? selected;
    try {
      selected = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (ctx) => SafeArea(
          child: StatefulBuilder(
            builder: (ctx, refresh) {
              final rows = _history.searches(scope);
              return SizedBox(
                height: MediaQuery.sizeOf(ctx).height * .82,
                child: Padding(
                  padding: EdgeInsets.only(
                    bottom: MediaQuery.viewInsetsOf(ctx).bottom,
                  ),
                  child: ListView(
                    children: [
                      ListTile(
                        title: const Text('搜索影视'),
                        trailing: IconButton(
                          tooltip: '关闭搜索',
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Row(
                          children: [
                            Expanded(
                              child: TextFormField(
                                initialValue: draft,
                                onChanged: (value) => draft = value,
                                textInputAction: TextInputAction.search,
                                decoration: const InputDecoration(
                                  hintText: '输入片名',
                                  prefixIcon: Icon(Icons.search),
                                ),
                                onFieldSubmitted: (term) =>
                                    Navigator.pop(ctx, term),
                              ),
                            ),
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, draft),
                              child: const Text('搜索'),
                            ),
                          ],
                        ),
                      ),
                      if (_query.isNotEmpty)
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, ''),
                          child: const Text('清除当前筛选'),
                        ),
                      ListTile(
                        title: const Text('搜索历史'),
                        trailing: TextButton(
                          onPressed: rows.isEmpty
                              ? null
                              : () async {
                                  try {
                                    await _history.clearSearches(scope);
                                    if (ctx.mounted) refresh(() {});
                                  } catch (_) {}
                                },
                          child: const Text('清空'),
                        ),
                      ),
                      if (rows.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(child: Text('暂无搜索历史')),
                        )
                      else
                        for (final row in rows)
                          ListTile(
                            leading: const Icon(Icons.history),
                            title: Text(row),
                            onTap: () => Navigator.pop(ctx, row),
                            trailing: IconButton(
                              tooltip: '删除搜索记录',
                              icon: const Icon(Icons.close),
                              onPressed: () async {
                                try {
                                  await _history.removeSearch(scope, row);
                                  if (ctx.mounted) refresh(() {});
                                } catch (_) {}
                              },
                            ),
                          ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );
    } finally {
      // The modal is closed even if persisting search history is still
      // pending. Never block an immediate subsequent search on disk I/O.
      _searchOpen = false;
    }
    if (mounted && selected != null && _provider.routeScope == scope)
      await _submitSearch(selected);
  }

  String _watchTime(int milliseconds) {
    final seconds = milliseconds ~/ 1000;
    final min = (seconds ~/ 60).toString().padLeft(2, '0');
    final sec = (seconds % 60).toString().padLeft(2, '0');
    return '$min:$sec';
  }

  Future<void> _showWatchHistory() async {
    final scope = _provider.routeScope;
    final selected = await showModalBottomSheet<WebDavWatchRecord>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: StatefulBuilder(
          builder: (ctx, refresh) {
            final rows = _history.watches(scope);
            return SizedBox(
              height: MediaQuery.sizeOf(ctx).height * .72,
              child: Column(
                children: [
                  ListTile(
                    title: const Text('观看记录'),
                    subtitle: const Text('当前影视源 · 本机记录'),
                    trailing: TextButton(
                      onPressed: rows.isEmpty
                          ? null
                          : () async {
                              final confirmed = await showDialog<bool>(
                                context: ctx,
                                builder: (dialogContext) => AlertDialog(
                                  title: const Text('清空观看记录？'),
                                  content: const Text('保留原有播放进度和其他影视源记录。'),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(dialogContext, false),
                                      child: const Text('取消'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(dialogContext, true),
                                      child: const Text('清空'),
                                    ),
                                  ],
                                ),
                              );
                              if (confirmed != true || !ctx.mounted) return;
                              try {
                                await _history.clearWatches(scope);
                                if (ctx.mounted) refresh(() {});
                              } catch (_) {}
                            },
                      child: const Text('清空'),
                    ),
                  ),
                  Expanded(
                    child: rows.isEmpty
                        ? const Center(child: Text('暂无观看记录'))
                        : ListView.builder(
                            itemCount: rows.length,
                            itemBuilder: (_, i) {
                              final row = rows[i];
                              final watched =
                                  DateTime.fromMillisecondsSinceEpoch(
                                    row.updatedAt,
                                  );
                              final day =
                                  '${watched.year}-${watched.month.toString().padLeft(2, '0')}-${watched.day.toString().padLeft(2, '0')}';
                              final clock =
                                  '${watched.hour.toString().padLeft(2, '0')}:${watched.minute.toString().padLeft(2, '0')}';
                              return ListTile(
                                leading: const Icon(Icons.play_circle_outline),
                                title: Text(
                                  row.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  '${row.episode}\n${_watchTime(row.positionMs)} / ${_watchTime(row.durationMs)} · $day $clock',
                                ),
                                isThreeLine: true,
                                onTap: () => Navigator.pop(ctx, row),
                                trailing: IconButton(
                                  tooltip: '删除观看记录',
                                  icon: const Icon(Icons.close),
                                  onPressed: () async {
                                    try {
                                      await _history.removeWatch(scope, row);
                                      if (ctx.mounted) refresh(() {});
                                    } catch (_) {}
                                  },
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
    if (!mounted || selected == null || _provider.routeScope != scope) return;
    // Resolve only the tapped record, by exact opaque IDs against the already
    // loaded catalog. Never use history as a URL or trigger a new scan.
    for (final title in _catalog.titles.values) {
      if (webDavHistoryId(title.key) != selected.titleId) continue;
      for (final episode in title.episodes) {
        if (webDavHistoryId(episode.path) == selected.episodeId &&
            _provider.isAuthorizedMediaPath(episode.path)) {
          _play(title, episode);
          return;
        }
      }
      break;
    }
    // Manual metadata regrouping can change a title's key, without changing
    // the media path. Match the exact episode hash only if it is unambiguous.
    (WebDavTitle, WebDavEpisode)? match;
    var ambiguous = false;
    for (final title in _catalog.titles.values) {
      for (final episode in title.episodes) {
        if (webDavHistoryId(episode.path) == selected.episodeId &&
            _provider.isAuthorizedMediaPath(episode.path)) {
          if (match != null) {
            ambiguous = true;
            break;
          }
          match = (title, episode);
        }
      }
      if (ambiguous) break;
    }
    if (!ambiguous && match != null) {
      _play(match.$1, match.$2);
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ambiguous ? '同一文件存在多个影视条目，请从影视墙选择' : '此记录对应的文件已不在当前影视索引中',
        ),
      ),
    );
  }

  void _play(WebDavTitle t, WebDavEpisode e) {
    if (!_provider.isAuthorizedMediaPath(e.path)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('该媒体不在授权目录内')));
      return;
    }
    final request = createWebDavPlaybackRequest(_provider, t, e);
    if (request == null) return;
    final callback = widget.onPlaybackRequested;
    if (callback != null) {
      callback(request);
      return;
    }
    NavigationService.toPlayback(context, request, autoMatch: false);
  }

  Future<String?> _detailSynopsis(WebDavTitle t) async {
    final cached =
        (_readMatch(_manualKey(t)) ?? _readMatch(_titleKey(t)))?.synopsis;
    if (cached?.trim().isNotEmpty == true && t.facets?.hasMetadata == true)
      return cached;
    if (!_onlinePosters || _posterLookup.tmdbToken?.isNotEmpty != true)
      return cached;
    final imdb = t.verifiedImdb ? t.imdb : null;
    final tmdb = t.verifiedTmdb ? t.tmdb : null;
    if (!WebDavPosterLookup.validTmdbId(tmdb) &&
        !WebDavPosterLookup.validImdbId(imdb))
      return cached;
    final key =
        'synopsis:v1:${t.series ? "series" : "movie"}:${tmdb ?? ""}:${imdb ?? ""}';
    try {
      final saved = _posterCache?.get(key);
      if (saved != null) {
        final value = jsonDecode(saved);
        if (value is Map) {
          final text = PosterMatch.cleanSynopsis(value['text']);
          if (t.enrichFacets(MediaFacets.fromJson(value['facets']))) {
            _catalog.noteMetadataChanged(t, facetsChanged: true);
            _scheduleSave();
            _scheduleUiRefresh();
          }
          if (text != null && t.facets?.hasMetadata == true) return text;
          final time = value['at'];
          if (time is int &&
              DateTime.now().millisecondsSinceEpoch - time < 300000)
            return text ?? cached;
        }
      }
    } catch (_) {}
    final scope = _provider.routeScope;
    final lookup = _posterLookup;
    final result = await lookup.verifiedDetails(
      series: t.series,
      title: t.metadataTitle ?? t.title,
      year: t.year,
      imdb: imdb,
      tmdb: tmdb,
    );
    if (!mounted ||
        scope != _provider.routeScope ||
        !identical(lookup, _posterLookup))
      return null;
    if (result != null &&
        (imdb == null || result.verifiedImdb == imdb) &&
        (tmdb == null || result.verifiedTmdb == tmdb) &&
        imdb == (t.verifiedImdb ? t.imdb : null) &&
        tmdb == (t.verifiedTmdb ? t.tmdb : null) &&
        t.enrichFacets(result.facets)) {
      _catalog.noteMetadataChanged(t, facetsChanged: true);
      _scheduleSave();
      _scheduleUiRefresh();
    }
    try {
      await _posterCache?.put(
        key,
        jsonEncode({
          'text': result?.synopsis ?? cached,
          if (result?.facets?.hasMetadata == true)
            'facets': result!.facets!.toJson(),
          'at': DateTime.now().millisecondsSinceEpoch,
        }),
      );
    } catch (_) {}
    return result?.synopsis ?? cached;
  }

  Future<Uint8List?> _detailOriginalArt(WebDavTitle t) async {
    if (_closed || !_onlinePosters) return null;
    final scope = _provider.routeScope;
    final epoch = _artEpoch;
    final manual = _readMatch(_manualKey(t));
    try {
      if (manual == null && t.poster != null) {
        final bytes = await _provider.readSidecar(
          t.poster!,
          maxBytes: 2 * 1024 * 1024,
        );
        if (_currentArt(epoch) &&
            scope == _provider.routeScope &&
            await _validImage(bytes))
          return bytes;
      }
    } catch (_) {}
    final match = manual ?? _readMatch(_titleKey(t));
    if (match == null || !_currentArt(epoch)) return null;
    // Ask for the verified original provider image, not a newly guessed title.
    final bytes = await _posterLookup.image(match.url);
    return bytes != null &&
            _currentArt(epoch) &&
            scope == _provider.routeScope &&
            await _validImage(bytes)
        ? bytes
        : null;
  }

  void _choose(WebDavTitle t) {
    if (_query.trim().isNotEmpty) unawaited(_submitSearch(_query));
    final entries = t.orderedEpisodes
        .where((e) => _provider.isAuthorizedMediaPath(e.path))
        .toList(growable: false);
    WebDavEpisode? resume;
    try {
      final first = entries
          .where((e) => _provider.isAuthorizedMediaPath(e.path))
          .firstOrNull;
      final request = first == null
          ? null
          : createWebDavPlaybackRequest(_provider, t, first);
      final index = request == null
          ? null
          : historyRepository.getCanonicalResumeIndex(request);
      final path = index == null ? null : request?.episodeAt(index)?.lineAt(1);
      if (path != null)
        resume = entries.where((e) => e.path == path).firstOrNull;
    } catch (
      _
    ) {} // History may not be initialized in an isolated widget fixture.
    final scope = _provider.routeScope;
    final cachedSynopsis =
        (_readMatch(_manualKey(t)) ?? _readMatch(_titleKey(t)))?.synopsis;
    final synopsisFuture =
        cachedSynopsis == null || t.facets?.hasMetadata != true
        ? _detailSynopsis(t)
        : null;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WebDavDetailPage(
          title: t,
          episodes: entries,
          resume: resume,
          // Reuse the visible card artwork; the optional description uses
          // only a single verified ID request, never a directory rescan.
          poster: _images[_artKey(t)],
          onOriginalPoster: () => _detailOriginalArt(t),
          synopsis: cachedSynopsis,
          synopsisFuture: synopsisFuture,
          onPlay: (episode) {
            if (mounted && scope == _provider.routeScope) _play(t, episode);
          },
          onDownload: (episodes) async {
            if (!mounted ||
                scope != _provider.routeScope ||
                episodes.isEmpty ||
                episodes.any((e) => !_provider.isAuthorizedMediaPath(e.path))) {
              throw StateError('当前媒体不在授权目录内');
            }
            final request = createWebDavPlaybackRequest(
              _provider,
              t,
              episodes.first,
            );
            if (request == null) throw StateError('当前媒体不可用');
            final paths = episodes.map((e) => e.path).toSet();
            final indexes = [
              for (var i = 0; i < request.episodes.length; i++)
                if (paths.contains(request.episodeAt(i)?.lineAt(1))) i,
            ];
            if (indexes.isEmpty) throw StateError('当前媒体不可用');
            final callback = widget.onDownloadRequested;
            if (callback != null) {
              await callback(request, indexes);
            } else {
              await downloads.enqueueEpisodes(
                request,
                indexes,
                sources: sourceRepository,
                bgmInfo: Future.value(const BgmInfo()),
              );
            }
            if (mounted)
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已提交下载请求，已有任务不会重复添加')),
              );
          },
        ),
      ),
    );
  }

  Future<void> _showFacetFilter() async {
    final countries = <String>{}, genres = <String>{};
    final decades = <int>{};
    for (final title in _catalog.titles.values) {
      final facet = title.filterFacets;
      countries.addAll(facet.countryCodes);
      genres.addAll(facet.genres);
      if (facet.decade != null) decades.add(facet.decade!);
    }
    final countryOptions = countries.toList()
      ..sort((a, b) => mediaCountryLabel(a).compareTo(mediaCountryLabel(b)));
    final genreOptions = genres.toList()..sort();
    final decadeOptions = decades.toList()..sort((a, b) => b.compareTo(a));
    final selected = await showModalBottomSheet<MediaFacetFilter>(
      context: context,
      isScrollControlled: true,
      builder: (_) => MediaFacetSheet(
        initial: _facetFilter,
        countries: countryOptions,
        genres: genreOptions,
        decades: decadeOptions,
      ),
    );
    if (mounted && selected != null) setState(() => _facetFilter = selected);
  }

  List<WebDavTitle> _cards() {
    if (_scrolling &&
        identical(_sortedCatalog, _catalog) &&
        _sortedFilter == _filter &&
        identical(_sortedFacetFilter, _facetFilter) &&
        _sortedQuery == _query)
      return _visibleCards;
    if (identical(_sortedCatalog, _catalog) &&
        _sortedRevision == _catalog.titleRevision &&
        _sortedFiles == _catalog.fileCount &&
        _sortedFilter == _filter &&
        identical(_sortedFacetFilter, _facetFilter) &&
        _sortedQuery == _query)
      return _visibleCards;
    _sortedCatalog = _catalog;
    _sortedRevision = _catalog.titleRevision;
    _sortedFiles = _catalog.fileCount;
    _sortedFilter = _filter;
    _sortedFacetFilter = _facetFilter;
    _sortedQuery = _query;
    final query = _query.toLowerCase().trim();
    _visibleCards = _catalog.sortedTitles
        .where(
          (t) =>
              (_filter == 0 ||
                  (_filter == 1 && !t.series) ||
                  (_filter == 2 && t.series)) &&
              (!_facetFilter.active || _facetFilter.matches(t.filterFacets)) &&
              (t.title.toLowerCase().contains(query) ||
                  (t.metadataTitle?.toLowerCase().contains(query) ?? false)),
        )
        .toList(growable: false);
    return _visibleCards;
  }

  @override
  Widget build(BuildContext context) {
    final cards = _cards();
    final count =
        '已扫描 ' +
        _catalog.scanned.toString() +
        ' 个目录 · ' +
        _catalog.titles.length.toString() +
        ' 部 · ' +
        _catalog.fileCount.toString() +
        ' 个视频';
    final scanning = _running && !_pause;
    final status = _checkpointFailed
        ? (_loadFailure ? '旧索引读取失败 · 未删除原数据' : '索引保存失败 · 已读内容保留')
        : scanning
        ? '扫描中'
        : _catalog.pending.isNotEmpty
        ? '已暂停 · 可继续'
        : _catalog.errors > 0
        ? '扫描结束 · 有失败目录'
        : '扫描完成';
    final detail =
        status +
        (_catalog.errors > 0 ? ' · ${_catalog.errors} 个目录读取失败' : '') +
        (_catalog.recoveredDiscarded > 0
            ? ' · 已跳过损坏索引记录 ${_catalog.recoveredDiscarded} 条'
            : '');
    final compact = widget.inHome;
    IconButton action(String tooltip, IconData icon, VoidCallback? callback) =>
        IconButton(
          tooltip: tooltip,
          icon: Icon(icon),
          iconSize: compact ? 21 : 24,
          padding: compact ? EdgeInsets.zero : const EdgeInsets.all(8),
          constraints: compact
              ? const BoxConstraints.tightFor(width: 44, height: 44)
              : null,
          onPressed: callback,
        );
    final theme = Theme.of(context);
    final search = TextButton(
      key: const ValueKey('webdav-open-search'),
      onPressed: openSearch,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 6),
      ),
      child: Row(
        children: [
          const Icon(Icons.search, size: 20),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              _query.isEmpty ? '搜索影视' : _query,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
    final canManageIndex =
        !_running &&
        !_loading &&
        !_checkpointFailed &&
        _session?.scanFlight == null;
    Future<void> showScanDetails() async {
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('扫描详情'),
          content: Text(
            '$count\n$detail' +
                (_catalog.pending.isNotEmpty && _atLimit
                    ? '\n本轮达到分段上限，可继续扫描剩余内容。'
                    : ''),
          ),
          actions: [
            if (_checkpointFailed)
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'retry'),
                child: const Text('重试索引'),
              ),
            if (canManageIndex && _catalog.pending.isNotEmpty)
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'continue'),
                child: Text(_catalog.scanned == 0 ? '开始扫描' : '继续'),
              ),
            if (canManageIndex && _catalog.errors > 0)
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'failed'),
                child: const Text('重试失败目录'),
              ),
            if (canManageIndex && _catalog.pending.isEmpty)
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'incremental'),
                child: const Text('检查新增（保留索引）'),
              ),
            if (scanning)
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'pause'),
                child: const Text('暂停'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
      if (!mounted || _closed) return;
      _visible =
          TickerMode.of(context) && (ModalRoute.of(context)?.isCurrent ?? true);
      switch (choice) {
        case 'retry':
          await _retryIndex();
          break;
        case 'continue':
          await _continueScan();
          break;
        case 'failed':
          if (!_running && !_checkpointFailed && _session?.scanFlight == null) {
            _catalog.retryFailed();
            await _continueScan();
          }
          break;
        case 'incremental':
          await _incremental();
          break;
        case 'pause':
          await _setPaused(true);
          break;
      }
    }

    final actions = <Widget>[
      PopupMenuButton<String>(
        tooltip: '历史记录',
        padding: EdgeInsets.zero,
        onSelected: (v) {
          if (v == 'search') openSearch();
          if (v == 'watch') unawaited(_showWatchHistory());
        },
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'search', child: Text('搜索历史')),
          PopupMenuItem(value: 'watch', child: Text('观看记录')),
        ],
        child: const Padding(
          padding: EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.history, size: 18),
              SizedBox(width: 3),
              Text('历史'),
            ],
          ),
        ),
      ),
      action('海报匹配设置', Icons.tune_rounded, _openMetadataSettings),
      PopupMenuButton<String>(
        tooltip: '更多操作',
        icon: const Icon(Icons.more_vert),
        onSelected: (v) {
          if (v == 'diagnostic')
            unawaited(WebDavDiagnosticButton.copy(context));
          if (v == 'folder')
            NavigationService.push<void>(
              context,
              StorageBrowserPage(
                provider: WebDavStorageProvider(widget.config),
              ),
            );
          if (v == 'index') unawaited(showScanDetails());
        },
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'folder', child: Text('文件夹浏览')),
          PopupMenuItem(value: 'index', child: Text('索引管理')),
          PopupMenuItem(value: 'diagnostic', child: Text('一键复制 WebDAV 诊断')),
        ],
      ),
    ];

    return Scaffold(
      appBar: widget.inHome
          ? null
          : AppBar(title: Text(widget.config.name + ' · 影视墙')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Padding(
                  key: const ValueKey('webdav-compact-header'),
                  padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          Expanded(child: search),
                          ...actions,
                          if (_query.isNotEmpty)
                            action('退出搜索', Icons.close, () {
                              // Clear only the active query. Keep history,
                              // saved index and the user's category filters.
                              setState(() => _query = '');
                            }),
                        ],
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          children: [
                            for (final pair in [
                              (0, '全部'),
                              (1, '电影'),
                              (2, '剧集'),
                            ])
                              Padding(
                                padding: const EdgeInsets.only(right: 5),
                                child: ChoiceChip(
                                  label: Text(pair.$2),
                                  labelPadding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                  ),
                                  visualDensity: VisualDensity.compact,
                                  materialTapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  showCheckmark: false,
                                  selected: _filter == pair.$1,
                                  onSelected: (_) =>
                                      setState(() => _filter = pair.$1),
                                ),
                              ),
                            const Spacer(),
                            action(
                              _facetFilter.active ? '高级筛选（已启用）' : '高级筛选',
                              _facetFilter.active
                                  ? Icons.filter_alt_rounded
                                  : Icons.filter_alt_outlined,
                              _showFacetFilter,
                            ),
                            Flexible(
                              flex: 3,
                              child: Text(
                                _facetFilter.active ||
                                        _filter != 0 ||
                                        _query.trim().isNotEmpty
                                    ? '${cards.length} 部（筛选）'
                                    : '${_catalog.titles.length} 部作品',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.end,
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: InkWell(
                              key: const ValueKey('webdav-scan-details'),
                              onTap: showScanDetails,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 7,
                                ),
                                child: Text(
                                  '$status · ${_catalog.fileCount} 个视频' +
                                      (_catalog.errors > 0
                                          ? ' · ${_catalog.errors} 失败'
                                          : ''),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall,
                                ),
                              ),
                            ),
                          ),
                          TextButton(
                            style: TextButton.styleFrom(
                              minimumSize: const Size(44, 32),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            onPressed: scanning
                                ? () => _setPaused(true)
                                : showScanDetails,
                            child: Text(scanning ? '暂停' : '索引管理'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (scanning) const LinearProgressIndicator(minHeight: 2),
                Expanded(
                  child: cards.isEmpty
                      ? Center(
                          child: _loadFailure
                              ? Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Text('旧索引暂未恢复，原文件未删除。'),
                                    TextButton(
                                      onPressed: _retryIndex,
                                      child: const Text('重试读取旧索引'),
                                    ),
                                    if (_session?.store != null)
                                      TextButton(
                                        onPressed: _startNewIndex,
                                        child: const Text('保留旧缓存并新建索引'),
                                      ),
                                  ],
                                )
                              : Text(
                                  scanning
                                      ? '正在扫描，找到内容后会立即显示'
                                      : '暂无匹配影视，可从文件夹浏览或检查新增',
                                ),
                        )
                      : NotificationListener<ScrollNotification>(
                          onNotification: (notice) {
                            if (notice is ScrollStartNotification)
                              _scrolling = true;
                            if (notice is ScrollEndNotification) {
                              _scrolling = false;
                              _scheduleUiRefresh();
                            }
                            return false;
                          },
                          child: GridView.builder(
                            padding: const EdgeInsets.all(12),
                            gridDelegate:
                                const SliverGridDelegateWithMaxCrossAxisExtent(
                                  maxCrossAxisExtent: 170,
                                  mainAxisSpacing: 14,
                                  crossAxisSpacing: 10,
                                  childAspectRatio: .59,
                                ),
                            itemCount: cards.length,
                            itemBuilder: (context, index) {
                              final t = cards[index];
                              final theme = Theme.of(context);
                              final fallback = ColoredBox(
                                color:
                                    theme.colorScheme.surfaceContainerHighest,
                                child: Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(12),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          t.series
                                              ? Icons.tv_rounded
                                              : Icons.movie_outlined,
                                          size: 32,
                                          color: theme
                                              .colorScheme
                                              .onSurfaceVariant,
                                        ),
                                        const SizedBox(height: 8),
                                        Text(
                                          t.metadataTitle ?? t.title,
                                          maxLines: 3,
                                          textAlign: TextAlign.center,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        const SizedBox(height: 4),
                                        const Text(
                                          '暂无海报',
                                          style: TextStyle(fontSize: 10),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                              return InkWell(
                                key: ValueKey(t.key),
                                onTap: () => _choose(t),
                                onLongPress: () => _posterActions(t),
                                borderRadius: BorderRadius.circular(10),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(9),
                                        child: SizedBox.expand(
                                          child: FutureBuilder<Uint8List?>(
                                            future: _art(t),
                                            builder: (context, snapshot) {
                                              final bytes = snapshot.data;
                                              return bytes == null
                                                  ? (snapshot.connectionState ==
                                                                ConnectionState
                                                                    .waiting &&
                                                            _onlinePosters
                                                        ? Stack(
                                                            fit:
                                                                StackFit.expand,
                                                            children: [
                                                              fallback,
                                                              const Align(
                                                                alignment: Alignment
                                                                    .bottomCenter,
                                                                child: Padding(
                                                                  padding:
                                                                      EdgeInsets.only(
                                                                        bottom:
                                                                            6,
                                                                      ),
                                                                  child: SizedBox(
                                                                    width: 16,
                                                                    height: 16,
                                                                    child: CircularProgressIndicator(
                                                                      strokeWidth:
                                                                          2,
                                                                    ),
                                                                  ),
                                                                ),
                                                              ),
                                                            ],
                                                          )
                                                        : fallback)
                                                  : Image.memory(
                                                      bytes,
                                                      fit: BoxFit.cover,
                                                      cacheWidth: 320,
                                                      errorBuilder:
                                                          (_, __, ___) =>
                                                              fallback,
                                                    );
                                            },
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    Text(
                                      t.metadataTitle ?? t.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      [
                                        if (t.year != null) t.year!,
                                        t.series
                                            ? t.episodes.length.toString() +
                                                  ' 集'
                                            : '电影',
                                      ].join(' · '),
                                      maxLines: 1,
                                      style: theme.textTheme.bodySmall,
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                ),
              ],
            ),
    );
  }
}

class _ArtworkJob {
  _ArtworkJob(this.title, this.visible);
  final WebDavTitle title;
  bool visible;
  final result = Completer<Uint8List?>();
}
