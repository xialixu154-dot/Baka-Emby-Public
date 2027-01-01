import 'package:baka/storage/shared_history.dart';
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:synchronized/synchronized.dart';

import 'package:baka/api/bangumi_account_api.dart';
import 'package:baka/api/bgm.dart';
import 'package:baka/core/app_logger.dart';
import 'package:baka/core/content_filter.dart';
import 'package:baka/emby/emby_playback.dart';
import 'package:baka/playback/application/playback_content.dart';
import 'package:baka/playback/application/playback_progress.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/domain/skip_segment.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/engine/mpv_configuration.dart';
import 'package:baka/playback/integrations/dlna_cast_controller.dart';
import 'package:baka/playback/integrations/media_session.dart';
import 'package:baka/playback/integrations/watch_party.dart';
import 'package:baka/services/matching/match_memory_service.dart';
import 'package:baka/services/matching/video_source_search_controller.dart';
import 'package:baka/source/runtime/source_operation.dart';
import 'package:baka/utils/format_utils.dart';

typedef PlaybackFailure = ({
  String message,
  String title,
  String sourceKey,
  String? seriesId,
  String? episodeId,
});

/// Owns media opens, progress and source recovery for a single player route.
class PlaybackSession extends ChangeNotifier {
  PlaybackSession({
    required this.content,
    required this.controller,
    required this.party,
    required this.onNotice,
    this.mediaSession,
    VideoSourceSearchController? searchController,
  }) : _sourceSearch = searchController {
    controller.onCompleted = () {
      if (content.isSharedSource &&
          (_progress == null ||
              _disposed ||
              !controller.confirmSharedCompletion())) {
        return;
      }
      _emby?.complete();
      if (_progress != null) playNext();
    };
    controller.onHlsAdFilterChanged = _reloadHlsFilter;
    controller.hlsAdFilterCapability = () => content.isAdapter;
    controller.core.addListener(_onCoreChanged);
  }

  EmbyPlayback? get _emby => content.data['embyDirect'] == true
      ? content.data['embyPlayback'] as EmbyPlayback?
      : null;
  final PlaybackContent content;
  final PlaybackController controller;
  final WatchPartyService party;
  final PlaybackAudioHandler? mediaSession;
  final void Function(String, {bool isError}) onNotice;
  DlnaCastController? _cast;
  DlnaCastController get cast =>
      _cast ??= DlnaCastController(content, onEpisodeChanged: switchEpisode);
  Completer<void>? _closing;
  bool get _disposed => _closing != null;
  var _failedRoutes = <(String, String)>{};
  StreamSubscription<Duration>? _seekSubscription;

  /// Recovery must not inherit the cancellation context of the failed open.
  final Zone _zone = Zone.current;

  PlaybackProgress? _progress;
  Future<void> _pendingSave = Future.value();
  final _hlsReload = Lock();
  var _operation = SourceOperation();
  VideoSourceSearchController? _autoMatch;
  VideoSourceSearchController? _sourceSearch;
  PlaybackFailure? _failure;
  Object? _lastError;
  String? _refreshedMediaKey;

  /// The upstream media URL; a renderer cannot reach local HLS proxies.
  String _castUrl = '';
  bool _started = false;
  // A non-null recovery owns this failure. While opening, a manual pick of
  // that same route can join the existing playback attempt.
  ({PlaybackRequest? opening})? _recovery;
  bool _wasPlaying = false;
  int _directRetries = 0;

  PlaybackFailure? get failure => _failure;
  String get castUrl => _castUrl;
  VoidCallback? get nextEpisodeAction =>
      content.nextEpisodeIndex() == null ? null : playNext;
  // Playback integrations stay attached from the first successful open until close.
  bool get hasOpenedMedia => _seekSubscription != null;
  bool get isMatching => _autoMatch != null;
  bool get hidden => contentFilter.value && content.isNsfw;
  VideoSourceSearchController get manualSearch =>
      _sourceSearch ??= VideoSourceSearchController(
        repository: content.sources,
        seedData: content.detailData,
      );

  SourceOperation _beginSelection() {
    final previous = _operation;
    _directRetries = 0;
    final next = _operation = SourceOperation();
    _releaseAutoMatch();
    // Snapshot the old timeline before changing the selection or stopping it.
    unawaited(_saveProgress(flush: true));
    previous.cancel();
    return next;
  }

  void _refresh() {
    if (!_disposed) notifyListeners();
  }

  void start({required bool autoMatch}) {
    if (_disposed || _started) return;
    _started = true;
    contentFilter.addListener(_onContentFilterChanged);
    controller.mediaInfo.value = content.currentMediaInfo;
    if (!hidden) unawaited(_loadBgmMeta());
    if (!content.isDirectSource && (autoMatch || content.needsSourceMatch)) {
      _startAutoMatch();
    } else {
      unawaited(_loadCatalog());
    }
  }

  void handleLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    controller.onLifecycle(state);
    if (state != AppLifecycleState.resumed) unawaited(_saveProgress());
  }

  @override
  Future<void> dispose() {
    if (_closing case final closing?) return closing.future;
    final closing = _closing = Completer<void>();
    closing.complete(_release());
    super.dispose();
    return closing.future;
  }

  Future<void> _release() async {
    final saving = _saveProgress(flush: true);
    contentFilter.removeListener(_onContentFilterChanged);
    _operation.cancel();
    controller.onHlsAdFilterChanged = null;
    controller.hlsAdFilterCapability = null;
    controller.core.removeListener(_onCoreChanged);
    _emby?.detach();
    controller.onCompleted = null;
    final stopListening = _seekSubscription?.cancel();
    _releaseAutoMatch();
    _sourceSearch?.dispose();
    mediaSession?.detach(controller);
    party.detachPlayer(controller);
    _cast?.dispose();
    await Future.wait<void>([
      ?stopListening,
      saving,
      controller.dispose(),
      content.dispose(),
    ]);
  }

  /// Snapshot before stop/open resets the timeline. A flush also waits for
  /// earlier pause, seek and background writes, including a previous episode.
  Future<void> _saveProgress({bool flush = false, Duration? seekTo}) {
    final progress = _progress;
    if (flush) _progress = null;
    if (progress == null ||
        controller.skips.selection.value != null ||
        controller.seekPreview.value != null) {
      return _pendingSave;
    }
    return _pendingSave = progress
        .save(
          controller.timeline.value.copyWith(position: seekTo),
          rememberPosition: controller.preferences.value.rememberLastPosition,
          seeked: seekTo != null,
        )
        .catchError((Object error) => Log.w('Player', '保存播放进度失败: $error'));
  }

  void _onContentFilterChanged() {
    if (hidden) {
      _failedRoutes = {};
      _recovery = null;
      _operation.cancel();
      _releaseAutoMatch();
      unawaited(controller.pause());
    } else if (content.isNsfw) {
      if (_progress == null) {
        unawaited(_loadBgmMeta());
        unawaited(_loadCatalog());
      } else if (_operation.isCancelled) {
        _operation = SourceOperation();
      }
    }
    _refresh();
  }

  void _onCoreChanged() {
    if (controller.replacingPresenter) return;
    final core = controller.core.value;
    if (_wasPlaying && !core.playing) unawaited(_saveProgress());
    _wasPlaying = core.playing;
    final error = core.errorMessage;
    if (_progress != null && error != null && _failure == null && !hidden) {
      _scheduleRecovery(error);
    }
  }

  void _startAutoMatch() {
    if (hidden || _autoMatch != null) return;
    _failure = null;
    late final VideoSourceSearchController search;
    search = VideoSourceSearchController(
      repository: content.sources,
      seedData: content.detailData,
      autoMatchMode: true,
      targetEpisodeIndex: content.currPlayIndex,
      onMatchFound: (request) {
        if (identical(_autoMatch, search)) unawaited(selectSource(request));
      },
      onMatchFailed: () {
        if (!identical(_autoMatch, search)) return;
        _releaseAutoMatch();
        // Try an existing local route once, then expose failure. An unresolved
        // cloud record must not restart matching or leave an empty player.
        unawaited(_loadCatalog(allowSourceMatch: false));
      },
    );
    search.targetEpisodeNumber = content.currentEpisodeNumber;
    _autoMatch = search;
    _refresh();
    unawaited(
      search.startSearch().catchError((Object error) {
        if (!identical(_autoMatch, search)) return;
        _releaseAutoMatch();
        _fail(error);
      }),
    );
  }

  void _releaseAutoMatch() {
    final search = _autoMatch;
    _autoMatch = null;
    search?.dispose();
  }

  /// Display metadata only; matching and opening run in parallel.
  Future<void> _loadBgmMeta() async {
    if (content.isDirectSource) return;
    await content.ensureBgmDetail();
    if (_disposed) return;
    if (hidden) {
      _onContentFilterChanged();
      return;
    }
    controller.mediaInfo.value = content.currentMediaInfo;
    _refresh();
    party.publishCurrentMedia();
  }

  Future<void> _loadCatalog({bool allowSourceMatch = true}) async {
    if (hidden || _disposed) return;
    final operation = _beginSelection();
    var ready = false;
    Object? error;
    try {
      ready = await operation.run(content.prepareCatalog);
    } catch (e) {
      if (operation.isCancelled) return;
      Log.w('Player', '加载初始数据失败: $e');
      error = e;
    }
    if (operation.isCancelled) return;
    controller.mediaInfo.value = content.currentMediaInfo;
    _refresh();
    if (ready) {
      await _open(operation);
    } else if (allowSourceMatch && !content.isDirectSource) {
      _startAutoMatch();
    } else {
      _fail(error ?? '未找到可播放的线路，请选择播放源后重试');
    }
  }

  bool get quickMarkGrid => content.history.bangumi.quickMarkGrid;

  /// 手动点格子：先记本地，连着 Bangumi 时再后台同步。
  Future<bool> setEpisodeWatched(int episodeIndex, bool watched) async {
    final subjectId = content.bgmInfo.subjectId;
    final number = content.bgmEpisodeSortAt(episodeIndex);
    try {
      await content.history.setEpisodeWatched(
        content.watchMarkerId,
        episodeIndex,
        watched,
        bgmId: subjectId,
        episodeNumber: number,
      );
    } catch (error, stack) {
      Log.w('Player', '保存本地观看标记失败', error, stack);
      if (!_disposed) onNotice('观看标记保存失败，请重试', isError: true);
      return false;
    }
    if (_disposed) return true;
    _refresh();
    onNotice(watched ? '已标记为看过' : '已取消看过标记');

    if (subjectId != null && content.history.bangumi.isConnected) {
      unawaited(_syncWatched(subjectId, number, watched));
    }
    return true;
  }

  Future<void> _syncWatched(int subjectId, int? number, bool watched) async {
    if (number == null) {
      onNotice('认不出这一集在 Bangumi 上的集号，只记在本地', isError: true);
      return;
    }
    try {
      final ok = await content.history.bangumi.setEpisodeWatched(
        subjectId: subjectId,
        episodeNumber: number,
        watched: watched,
      );
      if (!_disposed && !ok) {
        onNotice('Bangumi 上没有第 $number 集，只记在本地', isError: true);
      }
    } catch (error, stack) {
      Log.w('Player', '同步分集观看标记失败', error, stack);
      if (_disposed) return;
      final reason = switch (error) {
        BangumiSyncException(statusCode: 401 || 403) => '请重新授权 Bangumi 账号',
        BangumiSyncException(statusCode: 404) => '未找到对应记录，请确认已在 Bangumi 收藏这部番剧',
        BangumiSyncException(statusCode: 429) => '请求过于频繁，请稍后重试',
        BangumiSyncException(statusCode: null, :final message) => message,
        TimeoutException() => '连接超时，请检查网络后重试',
        _ => '请稍后重试',
      };
      onNotice('观看标记已保存到本地，Bangumi 同步失败。$reason', isError: true);
    }
  }

  void playNext() {
    final next = content.nextEpisodeIndex();
    if (next != null) unawaited(switchEpisode(next));
  }

  void _playPrevious() {
    final previous = content.previousEpisodeIndex();
    if (previous != null) unawaited(switchEpisode(previous));
  }

  Future<void> _reloadHlsFilter(bool enabled) {
    // Serialize toggles so two proxy manifests never close each other.
    final operation = _operation;
    return _hlsReload
        .synchronized(() async {
          if (operation.isCancelled ||
              !content.isAdapter ||
              _progress == null ||
              controller.preferences.value.filterHlsAds != enabled) {
            return;
          }
          final position = controller.timeline.value.position;
          final core = controller.core.value;
          // Stop the old manifest before replacing the proxy, so its closed
          // connection is not mistaken for a broken line.
          unawaited(_saveProgress(flush: true));
          await controller.stop();
          if (operation.isCancelled) return;
          await _open(
            operation,
            resumeAt: position,
            autoplay: core.playing,
            filterHlsAds: enabled,
          );
          if (!operation.isCancelled && _progress != null) {
            await controller.setRate(core.playbackRate);
          }
        })
        .catchError((Object _) {
          if (!operation.isCancelled) {
            onNotice('重新应用去广告失败，请重新打开当前集', isError: true);
          }
        });
  }

  String _sourceVideoIdentity(Uri? uri) {
    if (content.isSharedSource) {
      final identity = SharedHistoryStore.requestIdentity(content.request);
      return identity != null ? 'shared:' + identity : 'shared';
    }

    final emby = _emby;
    if (emby != null) {
      // Signed media/proxy URL varies each opening. Only stable server/item
      // identifiers enter the hash used by source picture preferences.
      return [
        'emby',
        emby.account.server.origin,
        emby.account.server.path,
        emby.account.user,
        emby.item.id,
        emby.source.id,
      ].join('|');
    }
    final route = content.isDirectSource && content.videoKey.isNotEmpty
        ? content.videoKey
        : content.currentEpisodeId;
    final routeUri = Uri.tryParse(
      route.isEmpty ? (uri?.toString() ?? '') : route,
    );
    final stableRoute =
        routeUri != null &&
            (routeUri.scheme == 'http' || routeUri.scheme == 'https') &&
            routeUri.hasAuthority &&
            routeUri.host.isNotEmpty
        ? routeUri.origin + routeUri.path
        : route;
    return [
      content.request.source,
      stableRoute,
      content.currUrl.toString(),
    ].join('|');
  }

  Future<void> _open(
    SourceOperation operation, {
    Duration? resumeAt,
    bool autoplay = true,
    bool? filterHlsAds,
  }) async {
    if (hidden || operation.isCancelled) return;
    try {
      await operation.run(() async {
        await _pendingSave;
        if (operation.isCancelled) return;
        if (_failure != null) {
          _failure = null;
          _refresh();
        }
        _lastError = null;
        _castUrl = '';
        controller.skips.setContext(null);
        int? keepAlive;
        try {
          final media = await content.prepareMedia(
            filterHlsAds: filterHlsAds,
            onNotice: (message) {
              if (!operation.isCancelled) onNotice(message);
            },
          );
          keepAlive = media.keepAlive;
          if (operation.isCancelled) return;
          controller.mediaInfo.value = content.currentMediaInfo;
          if (!hasOpenedMedia) {
            await Future.wait<void>([
              controller.initialize(),
              if (mediaSession case final handler?) handler.init(),
            ]);
          }
          if (operation.isCancelled) return;
          _castUrl = media.castUrl;
          final bgmId = content.bgmInfo.subjectId;
          final episodeNumber = content.currentBgmEpisodeSort;
          final start =
              resumeAt ??
              _emby?.initialStart(
                controller.preferences.value.rememberLastPosition,
              ) ??
              (controller.preferences.value.rememberLastPosition
                  ? content.isSharedSource
                        ? const SharedHistoryStore().resumeFor(
                            content.request,
                            honorStartOver: !hasOpenedMedia,
                          )
                        : content.history.getResumePosition(
                            videoKey: content.videoKey,
                            request: content.request,
                            episodeNumber: episodeNumber,
                            bgmId: bgmId,
                            sameSourceOnly: true,
                          )
                  : Duration.zero);
          final resumeCandidate =
              resumeAt == null &&
                  !content.isSharedSource &&
                  (_emby?.shouldResume(
                        controller.preferences.value.rememberLastPosition,
                      ) ??
                      controller.preferences.value.rememberLastPosition)
              ? (_emby != null
                    ? _emby!.crossResume
                    : content.history.crossSourceResume(
                        videoKey: content.videoKey,
                        request: content.request,
                        episodeNumber: episodeNumber,
                        bgmId: bgmId,
                      ))
              : null;
          final seekRevision = controller.seekRevision;
          final uri = Uri.tryParse(media.url);
          final directWebDav =
              content.isLocalSource &&
              _emby == null &&
              (uri?.scheme == 'http' || uri?.scheme == 'https');
          await controller.openSource(
            media.url,
            autoplay: autoplay,
            httpHeaders: media.headers,
            start: start > Duration.zero ? start : null,
            directWebDav: directWebDav,
            sourceIdentity: _sourceVideoIdentity(uri),
          );
          if (operation.isCancelled) return;
          final openedGeneration = controller.mediaGeneration;
          final error = controller.core.value.errorMessage;
          if (error != null) throw StateError(error);
          var effectiveStart = start;
          // Cross-source position is unsafe until the NEW runtime reports
          // a duration matching the saved canonical record. Don't overwrite
          // a manual seek made while native metadata is arriving.
          if (resumeCandidate != null) {
            for (var i = 0; i < 15; i++) {
              if (operation.isCancelled ||
                  controller.mediaGeneration != openedGeneration ||
                  controller.seekRevision != seekRevision ||
                  controller.core.value.failed)
                break;
              if (!controller.replacingPresenter &&
                  controller.timeline.value.duration > Duration.zero)
                break;
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
            if (operation.isCancelled ||
                controller.mediaGeneration != openedGeneration)
              return;
            final compatiblePosition = resumeCandidate.positionFor(
              controller.timeline.value.duration,
            );
            if (compatiblePosition != null &&
                compatiblePosition != start &&
                controller.seekRevision == seekRevision &&
                !controller.core.value.failed &&
                !controller.replacingPresenter) {
              try {
                await controller.seek(compatiblePosition, remote: true);
                if (operation.isCancelled) return;
                effectiveStart = compatiblePosition;
              } catch (_) {
                // Failed optional seek doesn't invalidate the opened file.
              }
            }
          }
          if (operation.isCancelled) return;
          final progress = PlaybackProgress(
            history: content.history,
            request: content.request,
            nsfw: content.isNsfw,
            videoKey: content.videoKey,
            start: effectiveStart,
            bgmId: bgmId,
            cover: content.coverImageUrl,
            bgmEpisodeSort: episodeNumber,
          );
          _emby?.setEffectiveStart(effectiveStart);
          _emby?.attach(controller);
          _progress = progress;
          if (!content.isSharedSource)
            unawaited(
              content.history
                  .rememberCanonicalEpisode(
                    content.request,
                    episodeNumber: episodeNumber,
                  )
                  .catchError((Object _) {}),
            );
          // The active media now owns the keep-alive until replacement or close.
          keepAlive = null;
          final skip = content.buildSkipContext(media.timeline);
          controller.skips.setContext(skip);
          unawaited(_bindSkipEpisode(operation, skip));
          if (!content.isDirectSource && content.videoList.isNotEmpty) {
            unawaited(
              content.history
                  .rememberEpisode(
                    request: content.request,
                    bgmId: bgmId,
                    episodeNumber: episodeNumber,
                  )
                  .catchError(
                    (Object error) => Log.w('Player', '记录选集失败: $error'),
                  ),
            );
          }
          if (filterHlsAds == null) {
            unawaited(controller.danmaku.load(content.loadDanmaku));
          }
          if (!hasOpenedMedia) {
            _seekSubscription = controller.seekEvents.listen(
              (position) => unawaited(_saveProgress(seekTo: position)),
            );
            mediaSession?.attach(
              controller,
              onNextEpisode: playNext,
              onPreviousEpisode: _playPrevious,
            );
            if (!content.isSharedSource)
              party.attachPlayer(
                controller,
                content,
                onEpisodeRequested: switchEpisode,
              );
            _refresh();
          }
        } finally {
          if (keepAlive != null) content.stopKeepAlive(keepAlive);
        }
      });
    } catch (error) {
      if (operation.isCancelled) return;
      Log.w('Player', '打开视频失败: ' + sanitizePlaybackError(error));
      _lastError = error;
      if (_progress == null) {
        content.request.prefetched = null;
        _scheduleRecovery(error);
      }
    }
  }

  Future<void> _bindSkipEpisode(
    SourceOperation operation,
    SkipContext skip,
  ) async {
    final subjectId = skip.subjectId;
    if (subjectId == null || skip.bound) return;
    try {
      final episodeId = matchSkipEpisode(
        content.currentEpisodeTitle,
        content.bgmInfo.subjectId == subjectId && content.bgmEpisodes.isNotEmpty
            ? content.bgmEpisodes
            : await getBgmEpisodes(subjectId),
      );
      if (episodeId != null &&
          !operation.isCancelled &&
          identical(skip, controller.skips.context)) {
        controller.skips.setContext(skip.bind(subjectId, episodeId));
      }
    } catch (_) {
      /* Local annotations remain available without metadata. */
    }
  }

  void _scheduleRecovery(Object error) {
    if (!_disposed && _recovery == null) {
      _zone.run(() => unawaited(_recover(error)));
    }
  }

  /// Refresh the signed URL once, then try the remaining lines of this
  /// episode, then other matched sources; only then surface the failure.
  Future<void> _recover(Object error) async {
    if (content.isDirectSource) {
      if (controller.directWebDav) {
        await _recoverDirect(error);
      } else {
        _fail(error);
      }
      return;
    }
    _recovery = (opening: null);
    final tried = _failedRoutes;
    final search = manualSearch;
    bool current() => !_disposed && identical(tried, _failedRoutes);
    Future<bool> maySwitch() async =>
        await search.maySwitchAutomatically && current();
    bool playing() => _progress != null && !controller.core.value.failed;
    try {
      final stayOnSource =
          content.sources.catalog
              .sourceForKey(content.request.source)
              ?.rule
              .stayOnSource ??
          false;
      final refreshKey =
          '${content.request.source}|${content.currentEpisodeId}';
      if (content.isAdapter &&
          _castUrl.isNotEmpty &&
          _refreshedMediaKey != refreshKey) {
        if (!await maySwitch()) return;
        _refreshedMediaKey = refreshKey;
        content.sources
            .adapterFor(content.request.source)
            ?.invalidatePlaybackMedia(content.currentEpisodeId);
        content.request.prefetched = null;
        _recovery = (opening: content.request.copyWith());
        await reopen();
        if (!current() || playing()) return;
        _recovery = (opening: null);
      }
      // A remembered dead match or prefetch must not be hit again.
      content.request.prefetched = null;
      if (!stayOnSource && content.title.isNotEmpty) {
        await MatchMemoryService.remove(
          bgmId: content.bgmInfo.subjectId,
          title: content.title,
        );
      }

      if (!current()) return;
      tried.add((content.request.source, content.currentEpisodeId));
      search.targetEpisodeNumber = content.currentEpisodeNumber;
      await for (final (next, origin) in search.remainingPlaybackRoutes(
        content.request,
        tried,
        stayOnSource: stayOnSource,
        isCurrent: current,
      )) {
        if (!await maySwitch()) return;
        final sameCatalog =
            identical(next.episodes, content.videoList) &&
            next.source == content.request.source;
        onNotice(
          sameCatalog
              ? '当前线路播放异常，正在切换至线路 ${next.lineIndex}'
              : '当前视频源播放失败，正在切换至：${next.metadata['sourceDisplayName'] ?? next.source}',
        );
        _recovery = (opening: next);
        await _replaceMedia(() {
          if (sameCatalog) {
            content.request.select(next.episodeIndex!, next.lineIndex!);
          } else {
            content.adopt(next);
          }
        }, recovering: true);
        if (!current()) return;
        _recovery = (opening: null);
        if (playing()) {
          if (origin != null) search.rememberMatch(origin);
          return;
        }
      }
      if (!await maySwitch()) return;
      if (!stayOnSource) {
        onNotice('所有可用匹配源均播放失败，请点击源名称手动搜索选择', isError: true);
      }
      _fail(_lastError ?? error);
    } catch (e) {
      if (!await maySwitch()) return;
      Log.w('Player', '自动换源失败: $e');
      _fail(e);
    } finally {
      if (current()) _recovery = null;
    }
  }

  Future<void> _recoverDirect(Object error) async {
    if (_disposed || _recovery != null || hidden) return;
    final operation = _operation;
    bool current() =>
        !_disposed &&
        !hidden &&
        identical(operation, _operation) &&
        !operation.isCancelled;
    bool transient() {
      final status = controller.directUpstreamStatus;
      if (status == 401 ||
          status == 403 ||
          status == 404 ||
          status == 416 ||
          status == 429) {
        return false;
      }
      return controller.directRetryable ||
          controller.core.value.errorMessage?.contains('WebDAV 网络读取超时') ==
              true ||
          controller.core.value.errorMessage?.contains('WebDAV 连接中断') == true;
    }

    _recovery = (opening: null);
    try {
      while (current() && _directRetries < 2 && transient()) {
        _directRetries++;
        onNotice('WebDAV 连接异常，正在恢复（$_directRetries/2）');
        await Future<void>.delayed(Duration(seconds: _directRetries * 2));
        if (!current()) return;
        if (_progress != null && controller.hasCurrentMedia) {
          await _saveProgress();
          if (await controller.retryDirectWebDav()) return;
        } else {
          // If the native demuxer discarded the current file, reopen the
          // authorized route at the saved position without resetting retries.
          final position = _progress == null
              ? null
              : controller.timeline.value.position;
          final rate = controller.core.value.playbackRate;
          final autoplay = controller.intendedPlaying;
          if (_progress != null) await _saveProgress(flush: true);
          if (!current()) return;
          await _open(operation, autoplay: autoplay, resumeAt: position);
          if (current() && _progress != null) await controller.setRate(rate);
          if (current() && _progress != null && !controller.core.value.failed)
            return;
        }
      }
      if (current()) _fail(controller.core.value.errorMessage ?? error);
    } catch (failure) {
      if (current()) _fail(failure);
    } finally {
      if (current()) _recovery = null;
    }
  }

  void _fail(Object error) {
    if (_disposed) return;
    final data = content.data;
    _failure = (
      message: sanitizePlaybackError(error),
      title: content.title,
      sourceKey: content.request.source,
      seriesId: (data['seriesId'] ?? data['seriesUrl'])?.toString(),
      episodeId: content.currentEpisodeId,
    );
    _refresh();
  }

  void clearFailure() {
    _failure = null;
    _failedRoutes = {};
    _recovery = null;
    _refresh();
  }

  /// A read error never changes the shared episode. Retry the same
  /// authorized lease at the requested seek target or last known position.
  Future<void> retrySharedPlayback() async {
    if (_disposed || !content.isSharedSource || !controller.core.value.failed) {
      return;
    }
    final position = controller.sharedRetryPosition;
    await _replaceMedia(() {}, startAt: position);
  }

  Future<void> reopen() async {
    if (!_disposed && !hidden) await _open(_beginSelection());
  }

  /// Every media replacement: save, swap the selection, stop, open, publish.
  Future<void> _replaceMedia(
    VoidCallback apply, {
    bool recovering = false,
    Duration? startAt,
  }) async {
    if (_disposed || hidden) return;
    if (!recovering) {
      _failedRoutes = {};
      _recovery = null;
      _refreshedMediaKey = null;
    }
    final operation = _beginSelection();
    _castUrl = '';
    apply();
    controller.danmaku.reset();
    _refresh();
    if (operation.isCancelled) return;
    await controller.stop();
    if (operation.isCancelled) return;
    content.stopKeepAlive();
    await content.torrent.stopStream();
    if (operation.isCancelled) return;
    await _open(operation, resumeAt: startAt);
    if (!operation.isCancelled && _progress != null) {
      party.publishCurrentMedia();
    }
  }

  Future<void> switchEpisode(
    int episodeIndex, {
    int? lineIndex,
    Duration? startAt,
  }) {
    final request = content.request;
    final next = request.selectionFor(episodeIndex, lineIndex);
    if (next == request.selection) {
      return Future<void>.value();
    }
    return _replaceMedia(
      () => content.request.select(next.episodeIndex, next.lineIndex),
      startAt: startAt,
    );
  }

  Future<void> changeLine(int line) =>
      switchEpisode(content.currPlayIndex, lineIndex: line);

  Future<void> selectSource(PlaybackRequest selection) async {
    if (_disposed) return;
    if (_recovery?.opening?.selectsSameLine(selection) == true) return;
    if (_progress != null &&
        _failure == null &&
        !controller.core.value.failed &&
        content.request.selectsSameLine(selection)) {
      return;
    }
    await _replaceMedia(() => content.adopt(selection));
  }

  Future<void> seekFromComment(int? part, Duration target) async {
    if (!controller.canControlPlayback) return;
    final index = part == null ? content.currPlayIndex : part - 1;
    if (index < 0 || index >= content.videoList.length) {
      onNotice('无效的集数：$part');
      return;
    }
    final changing = index != content.currPlayIndex;
    if (!changing && _progress == null) return;
    final jump = changing
        ? switchEpisode(index, startAt: target)
        : controller.seek(target);
    final operation = _operation;
    await jump;
    if (operation.isCancelled || _progress == null) return;
    onNotice(
      changing
          ? '已跳转到第${index + 1}集 ${target.toTimeString()}'
          : '已跳转到 ${target.toTimeString()}',
    );
  }
}
