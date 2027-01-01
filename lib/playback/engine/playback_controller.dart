import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show VideoController;
import 'package:synchronized/synchronized.dart';

import 'package:baka/core/api_transport.dart';
import 'package:baka/core/network_service.dart';
import 'package:baka/playback/domain/video_color_profile.dart';
import 'package:baka/playback/engine/network_buffer_policy.dart';
import 'package:baka/services/download/download_bandwidth_governor.dart';
import 'package:baka/playback/engine/webdav_playback_proxy.dart';
import 'package:baka/storage/webdav_diagnostics.dart';
import 'package:baka/core/app_logger.dart';
import 'package:baka/instance.dart';
import 'package:baka/playback/data/playback_settings.dart';
import 'package:baka/playback/data/skip_segments.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/domain/external_subtitle.dart';
import 'package:baka/playback/domain/playback_diagnostics.dart';
import 'package:baka/playback/engine/subtitle_probe.dart';
import 'package:baka/playback/engine/subtitle_rendering.dart';
import 'package:baka/playback/domain/skip_segment.dart';
import 'package:baka/playback/engine/danmaku_controller.dart';
import 'package:baka/playback/engine/enhancement/animejanai_playback.dart';
import 'package:baka/playback/engine/mpv_configuration.dart';
import 'package:baka/source/runtime/source_operation.dart';
import 'package:baka/utils/format_utils.dart';

part 'skip/playback_skipping.dart';

class PlaybackController {
  PlaybackController({
    this.animeJaNai,
    this.externalSubtitles = const [],
    Stopwatch? danmakuClock,
  }) : danmaku = DanmakuController(clock: danmakuClock);

  final AnimeJaNaiPlayback? animeJaNai;
  final List<ExternalSubtitle> externalSubtitles;
  final audioDelayMs = ValueNotifier<int>(0);
  final diagnostics = PlaybackDiagnostics();
  final _mounted = <int, ({SubtitleRef ref, SubtitleTrack track})>{};
  int _nextSubtitle = 0;
  int _subtitleRevision = 0;
  final _subtitleFiles = <ExternalSubtitle, File>{};
  Directory? _subtitleDir;
  SubtitleFonts? _subtitleFonts;
  final _subtitleOutputLock = Lock();
  Map<String, String> _lastSubtitleProperties = const {};
  SubtitleTrack? _mountedSubtitle;
  int get mediaGeneration => _mediaGeneration;
  final DanmakuController danmaku;
  late final skips = PlaybackSkipping._(this);
  static const _timelineIntervalMs = 250;
  static const _reverseTickInterval = Duration(milliseconds: 100);
  static const _longPressPixelsPerRate = 32.0;
  static const _maxLongPressRate = 5.0;

  Player? _player;
  Duration get _nativePosition =>
      _player?.state.position ?? timeline.value.position;
  final _playerLock = Lock();
  int _mediaGeneration = 0;
  bool get canControlPlayback => !_roomConnected || _roomCanControl;
  bool get _usesSystemVolume => Platform.isAndroid || Platform.isIOS;

  final ValueNotifier<PlaybackCoreState> core = ValueNotifier(
    initialPlaybackCore,
  );
  final ValueNotifier<PlaybackTimelineState> timeline = ValueNotifier(
    emptyPlaybackTimeline,
  );
  final ValueNotifier<Duration?> seekPreview = ValueNotifier(null);
  final overlay = ValueNotifier<PlayerOverlayState>(initialPlayerOverlay);
  final ValueNotifier<PlaybackPreferences> preferences = ValueNotifier(
    defaultPlaybackPreferences,
  );
  final mediaInfo = ValueNotifier<PlaybackMediaInfo>(const (
    title: '',
    episode: '',
    imageUrl: '',
    logoUrl: '',
    episodeNumber: null,
    totalEpisodes: 0,
  ));
  final enhancement = ValueNotifier(VideoEnhancementMode.off);
  final videoOutput = ValueNotifier<VideoController?>(null);
  final colorStatus = ValueNotifier<PlaybackColorStatus>(
    initialPlaybackColorStatus,
  );
  String _activeRenderer = 'gpu';
  String? _sourceVideoKey;
  ColorPlaybackMode _sourceColorMode = ColorPlaybackMode.automatic;
  String? _sourceHwdec;
  bool _knownColorRisk = false;
  bool _autoSwitchFailed = false;
  VideoColorSignal _signal = unknownVideoColorSignal;
  Map<String, String> _nativeColorValues = const {};
  String? _colorIssue;
  bool _probingMedia = false;
  bool _rebuilding = false;
  bool get replacingPresenter => _rebuilding;
  Timer? _mediaProbeTimer;
  Timer? _stallTimer;
  WebDavPlaybackProxy? _directProxy;
  bool get directWebDav => _directProxy != null;
  bool get hasCurrentMedia => _player?.state.playlist.medias.isNotEmpty == true;
  int? get directUpstreamStatus => _directProxy?.upstreamStatus;
  bool get directRetryable => _directProxy?.retryable ?? false;
  RangeSupport get rangeSupport =>
      _directProxy?.rangeSupport ?? RangeSupport.unknown;
  Timer? _downloadPriorityTimer;
  bool _priorityRemote = false;
  bool _reportingPriority = false;
  void _startDownloadPriority(String uri) {
    _downloadPriorityTimer?.cancel();
    _priorityRemote = const ['http', 'https'].contains(Uri.tryParse(uri)?.scheme);
    if (!_priorityRemote) {
      DownloadBandwidthGovernor.instance.remove(this);
      return;
    }
    _reportDownloadPriority();
    _downloadPriorityTimer = Timer.periodic(const Duration(milliseconds: 500), (_) => _reportDownloadPriority());
  }
  void _stopDownloadPriority() {
    _priorityRemote = false;
    _downloadPriorityTimer?.cancel();
    DownloadBandwidthGovernor.instance.remove(this);
  }
  Future<void> _reportDownloadPriority() async {
    final governor = DownloadBandwidthGovernor.instance;
    final state = core.value;
    final active = !_disposed && _priorityRemote && _desiredPlaying &&
        !_shouldPauseInBackground && !state.failed && _player?.state.completed != true;
    if (!active) { governor.remove(this); return; }
    if (_reportingPriority) return;
    _reportingPriority = true;
    try {
      final generation = _mediaGeneration;
      if (state.loading || state.buffering || !state.playing) {
        governor.update(this, active: true, loadingOrStalled: true,
          position: _nativePosition, buffered: timeline.value.buffered,
          duration: timeline.value.duration);
      }
      final native = _player?.platform;
      int? speed, bitrate;
      if (native is NativePlayer) {
        try {
          speed = (double.tryParse(await native.getProperty('cache-speed').timeout(const Duration(milliseconds: 350))) ?? 0).round();
          final video = double.tryParse(await native.getProperty('video-bitrate').timeout(const Duration(milliseconds: 350))) ?? 0;
          final audio = double.tryParse(await native.getProperty('audio-bitrate').timeout(const Duration(milliseconds: 350))) ?? 0;
          bitrate = (video + audio).round();
        } catch (_) { /* Conservative rate for unknown native stats. */ }
      }
      if (!_priorityRemote || !_current(generation) || !_desiredPlaying || _shouldPauseInBackground || core.value.failed) return;
      final current = core.value;
      governor.update(this, active: true,
        loadingOrStalled: current.loading || current.buffering || !current.playing,
        position: _nativePosition,
        buffered: timeline.value.buffered,
        duration: timeline.value.duration,
        measuredCacheBytesPerSecond: speed != null && speed > 0 ? speed : null,
        bitrateBitsPerSecond: bitrate != null && bitrate > 0 ? bitrate : null,
        bufferCapacityBytes: _cacheLimit > 0 ? _cacheLimit : null,
        cacheTargetSeconds: _cacheLimit > 0 && _cacheLimit < 64 * 1024 * 1024 ? 5 : 24,
        playbackRate: current.playbackRate);
    } finally { _reportingPriority = false; }
  }
  int _cacheLimit = 0;
  int _seekRevision = 0;
  int get seekRevision => _seekRevision;
  // A native EOF can be raised by a failed remote range read during a seek.
  // Keep the intended target briefly until native position settles.
  Duration? _recentSeekTarget;
  Stopwatch? _recentSeekClock;

  Duration? get _unsettledSeekTarget {
    final clock = _recentSeekClock;
    return clock != null && clock.elapsed < const Duration(seconds: 5)
        ? _recentSeekTarget
        : null;
  }

  Duration get sharedRetryPosition =>
      _unsettledSeekTarget ?? timeline.value.position;

  /// A shared stream ending mid-file is a failed read, not an episode end.
  /// Only the native position, not the optimistic progress bar, can confirm
  /// that it actually reached the known end.
  bool confirmSharedCompletion() {
    if (_disposed || _rebuilding || core.value.loading || core.value.failed) {
      return false;
    }
    const tolerance = Duration(seconds: 3);
    final duration = _player?.state.duration ?? timeline.value.duration;
    final position = _nativePosition;
    final target = _unsettledSeekTarget;
    if (duration > Duration.zero &&
        position + tolerance >= duration &&
        (target == null || target + tolerance >= duration)) {
      return true;
    }
    final retryPosition = sharedRetryPosition;
    if (retryPosition > Duration.zero) {
      _syncPosition(retryPosition, reposition: true);
    }
    Log.w('Playback', '共享媒体提前结束，保留当前集');
    _setPlaybackFailed('共享影片读取提前结束，请重试当前影片');
    return false;
  }

  bool _desiredPlaying = false;
  bool get intendedPlaying => _desiredPlaying;
  bool _resumeForeground = false;

  String _preferredDecoder(PlaybackPreferences settings) =>
      _sourceHwdec ?? settings.hwdecMode;
  String _desiredRenderer(PlaybackPreferences settings) {
    if (!Platform.isAndroid) return settings.videoRenderer;
    final compatible =
        !_autoSwitchFailed &&
        (_sourceColorMode == ColorPlaybackMode.automatic &&
                _signal.kind == VideoColorKind.unknown
            ? _knownColorRisk
            : shouldUseCompatibleColor(_signal, _sourceColorMode));
    if (compatible) return dolbyCompatibleRenderer;
    final original = settings.videoRenderer == dolbyCompatibleRenderer
        ? 'gpu-next'
        : settings.videoRenderer;
    if (original == mediacodecEmbedRenderer &&
        (_preferredDecoder(settings) == 'no' ||
            _preferredDecoder(settings) == 'mediacodec-copy')) {
      return 'gpu';
    }
    return original;
  }

  void _publishColorStatus() {
    if (_disposed) return;
    colorStatus.value = readColorStatus(
      signal: _signal,
      mode: _sourceColorMode,
      compatible: _activeRenderer == dolbyCompatibleRenderer,
      values: _nativeColorValues,
      requestedDecoder: _preferredDecoder(preferences.value),
      issue: _colorIssue,
    );
  }

  Future<void> _saveSourceVideo() {
    final key = _sourceVideoKey, mode = _sourceColorMode;
    final decode = _sourceHwdec, risk = _knownColorRisk;
    return _settingsLock.synchronized(
      () => PlaybackSettingsService.saveSourceVideo(
        key,
        color: mode,
        hwdec: decode,
        knownRisk: risk,
      ),
    );
  }

  Future<void> setSourceColorMode(ColorPlaybackMode mode) async {
    if (_disposed || !Platform.isAndroid) return;
    _sourceColorMode = mode;
    _autoSwitchFailed = false;
    _colorIssue = null;
    _publishColorStatus();
    final saved = _saveSourceVideo();
    final renderer = _desiredRenderer(preferences.value);
    if (_activeRenderer != renderer) await _rebuildForRenderer(renderer);
    await saved;
    _publishColorStatus();
  }

  Future<void> setSourceDecodeMode(String mode) async {
    if (_disposed) return;
    _sourceHwdec = PlaybackSettingsService.normalizeHwdecMode(mode);
    _publishColorStatus();
    final saved = _saveSourceVideo();
    final renderer = _desiredRenderer(preferences.value);
    if (Platform.isAndroid && _activeRenderer != renderer) {
      await _rebuildForRenderer(renderer);
    } else {
      await _playerLock.synchronized(_applyHwdec);
    }
    await saved;
    _publishColorStatus();
  }

  void _startMediaProbe() {
    _mediaProbeTimer?.cancel();
    _mediaProbeTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_probeMedia());
    });
    // Don't re-enter _playerLock while opening or rebuilding a presenter.
    scheduleMicrotask(() => unawaited(_probeMedia()));
  }

  Future<void> _probeMedia() async {
    if (_disposed || _probingMedia || _rebuilding) return;
    final player = _player;
    if (player == null ||
        player.platform is! NativePlayer ||
        player.state.playlist.medias.isEmpty)
      return;
    final generation = _mediaGeneration;
    _probingMedia = true;
    try {
      final value = await readNativePlaybackProperties(
        player,
        names: colorProbeProperties,
      );
      if (!_current(generation) || !identical(_player, player)) return;
      final detected = detectVideoColor(value);
      // A renderer may strip or transform decoder metadata. Once source DV
      // evidence is known, don't toggle back and forth on missing tags.
      if (detected.kind != VideoColorKind.unknown &&
          (_signal.kind != VideoColorKind.dolbyVision ||
              detected.kind == VideoColorKind.dolbyVision)) {
        if (detected.dolbyVisionProfile != null ||
            _signal.dolbyVisionProfile == null) {
          _signal = detected;
        }
      }
      final risk = requiresDolbyCompatibility(_signal);
      if (_signal.kind != VideoColorKind.unknown && _knownColorRisk != risk) {
        _knownColorRisk = risk;
        unawaited(_saveSourceVideo().catchError((Object _) {}));
      }
      _nativeColorValues = value;
      _publishColorStatus();
      final renderer = _desiredRenderer(preferences.value);
      if (Platform.isAndroid && renderer != _activeRenderer) {
        await _rebuildForRenderer(renderer);
        return;
      }
      if (directWebDav && core.value.playing && !core.value.loading) {
        final bitrate =
            (double.tryParse(value['video-bitrate'] ?? '') ?? 0) +
            (double.tryParse(value['audio-bitrate'] ?? '') ?? 0);
        final profile = adaptiveNetworkBuffer(
          lowMemoryMode: PlaybackSettingsService.getLowMemoryMode(),
          bitrate: bitrate > 0 ? bitrate : null,
          cacheBytesPerSecond: double.tryParse(value['cache-speed'] ?? ''),
        );
        final bytes = int.tryParse(profile['demuxer-max-bytes']!) ?? 0;
        // Only increase while a file is playing; low-memory preference wins.
        if (bytes > _cacheLimit ||
            PlaybackSettingsService.getLowMemoryMode() &&
                bytes != _cacheLimit) {
          await _playerLock.synchronized(() async {
            if (!_current(generation) || !identical(player, _player)) return;
            await _syncProperties(profile);
            _cacheLimit = bytes;
          });
        }
      }
    } catch (_) {
      // Metadata absence isn't a playback failure.
    } finally {
      _probingMedia = false;
    }
  }

  void _updateStallTimer() {
    _stallTimer?.cancel();
    if (_disposed ||
        !directWebDav ||
        !core.value.buffering ||
        !_desiredPlaying ||
        _shouldPauseInBackground)
      return;
    final generation = _mediaGeneration;
    _stallTimer = Timer(const Duration(seconds: 35), () {
      if (_current(generation) &&
          core.value.buffering &&
          _desiredPlaying &&
          !_shouldPauseInBackground &&
          !_rebuilding) {
        WebDavDiagnostics.recordPlayer(
          event: WebDavPlayerEvent.stall,
          status: directUpstreamStatus,
        );
        _setPlaybackFailed('WebDAV 网络读取超时，可重试');
      }
    });
  }

  StreamSubscription<double>? _systemVolume;
  VoidCallback? onCompleted;
  final StreamController<Duration> _seekEvents =
      StreamController<Duration>.broadcast();

  Timer? _hideControlsTimer;
  StreamSubscription<void>? _reversePlayback;

  Completer<void>? _closing;
  bool get _disposed => _closing != null;
  final _settingsLock = Lock();
  PlaybackPreferences _persistedPreferences = defaultPlaybackPreferences;

  double _lastPlaybackRate = 1.0;
  double _longPressStartRate = 1.0;
  bool _playingBeforeLongPress = false;
  bool _inBackground = false;
  bool get _shouldPauseInBackground =>
      _inBackground && preferences.value.pauseInBackground;
  bool _roomConnected = false;
  bool _roomCanControl = true;

  Stream<Duration> get seekEvents => _seekEvents.stream;

  Future<void> initialize() => _playerLock.synchronized(_ensureInitialized);

  Future<void> _ensureInitialized() async {
    if (_disposed || _player != null) return;
    danmaku.loadSettings();
    final stored = PlaybackSettingsService.loadAll();
    var loaded = stored;
    if (Platform.isAndroid &&
        loaded.videoRenderer == mediacodecEmbedRenderer &&
        loaded.videoEnhancementMode != VideoEnhancementMode.off) {
      loaded = loaded.copyWith(videoEnhancementMode: VideoEnhancementMode.off);
      await PlaybackSettingsService.saveChanges(stored, loaded);
    }
    if (_disposed) return;
    _persistedPreferences = loaded;
    if (preferences.value == defaultPlaybackPreferences) {
      preferences.value = loaded;
    }
    overlay.value = overlay.value.copyWith(
      showDanmaku: !preferences.value.defaultDanmakuOff,
    );
    if (_usesSystemVolume) {
      _systemVolume ??= FlutterVolumeController.addListener((volume) {
        if (!_disposed) overlay.value = overlay.value.copyWith(volume: volume);
      });
    }
    if (!_disposed) await _createPlayer(_desiredRenderer(preferences.value));
  }

  Future<void> _createPlayer(String renderer) async {
    MediaKit.ensureInitialized();
    final player = Player(
      configuration: PlayerConfiguration(
        libass: useNativeSubtitles(renderer, android: Platform.isAndroid),
        bufferSize: 8 * 1024 * 1024,
        title: 'BAKA Player',
      ),
    );
    _player = player;
    _activeRenderer = renderer;
    try {
      if (Platform.isWindows) {
        final native = player.platform as NativePlayer;
        final shaderCache = await Instances.desktopDataDirectory(
          'cache/gpu-shaders',
        );
        if (_disposed) return;
        await native.command(['set', 'gpu-shader-cache', 'yes']);
        await native.command(['set', 'gpu-shader-cache-dir', shaderCache.path]);
        if (animeJaNai case final effects?) {
          effects.attach(NativeAnimeJaNaiPlayer(player));
          native.onLoadHooks.add(() async => effects.opened());
          native.release.add(effects.detach);
        }
      }
      if (_disposed) return;

      videoOutput.value = VideoController(
        player,
        configuration: videoControllerConfiguration(
          renderer,
          hwdecMode: _preferredDecoder(preferences.value),
        ),
      );
      // media_kit closes these streams in Player.dispose(). Queued events
      // from a renderer being replaced must not change the new player's state.
      void listen<T>(Stream<T> stream, void Function(T) onData) {
        stream.listen((value) {
          if (!_disposed && identical(_player, player)) onData(value);
        });
      }

      final streams = player.stream;
      listen(streams.playing, _onPlaying);
      listen(streams.position, _onPosition);
      listen(streams.duration, _onDuration);
      listen(streams.buffer, (buffered) {
        if (buffered > timeline.value.buffered && core.value.buffering)
          _updateStallTimer();
        timeline.value = timeline.value.copyWith(buffered: buffered);
      });
      listen(streams.buffering, _onBuffering);
      listen(streams.error, _onError);
      listen(streams.tracks, (tracks) {
        unawaited(_observeTracks(player, tracks));
        core.value = core.value.copyWith(
          hasSubtitleTracks: tracks.subtitle.any(
            (track) => track.id != 'auto' && track.id != 'no',
          ),
        );
      });
      listen(streams.completed, (completed) {
        if (!completed || _rebuilding || core.value.loading) return;
        final duration = timeline.value.duration;
        if (directWebDav &&
            directRetryable &&
            (duration == Duration.zero ||
                _nativePosition + const Duration(seconds: 3) < duration)) {
          WebDavDiagnostics.recordPlayer(
            event: WebDavPlayerEvent.earlyEof,
            status: directUpstreamStatus,
          );
          _setPlaybackFailed('WebDAV 连接中断，可重试');
          return;
        }
        onCompleted?.call();
      });
      if (Platform.isWindows) {
        listen(streams.log, (log) {
          animeJaNai?.nativeLog(log.prefix, log.level, log.text);
          if (log.prefix.startsWith('libmpv_render') &&
              (log.level == 'error' || log.level == 'fatal')) {
            Log.w(
              'VideoRenderer',
              '[${log.prefix}] ${sanitizePlaybackError(log.text)}',
            );
          }
        });
      }
      if (Platform.isAndroid) {
        await (player.platform as NativePlayer).command([
          'apply-profile',
          'fast',
        ]);
      }
      await _syncProperties(buildPlayerProperties(videoRenderer: renderer));
      if (Platform.isAndroid) {
        final native = player.platform as NativePlayer;
        // Reset a numeric sid only after the previous file is unloaded.
        // Neither seeking nor toggling visibility should re-select a track.
        native.onLoadHooks.add(() async {
          if (!_disposed && identical(_player, player)) {
            await native.setProperty('sid', 'auto');
          }
        });
      }
      _lastSubtitleProperties = const {};
      await _syncSubtitleOutput(player);
    } catch (_) {
      await _releasePlayer();
      rethrow;
    }
  }

  ({bool directWebDav, String? sourceIdentity, Object stamp})? _pendingRoute;

  /// Supply the extra source-specific policy without changing the legacy
  /// open signature used by native or synthetic playback controllers.
  Future<void> openSource(
    String uri, {
    bool autoplay = true,
    Map<String, String>? httpHeaders,
    Duration? start,
    bool directWebDav = false,
    String? sourceIdentity,
  }) async {
    final route = (
      directWebDav: directWebDav,
      sourceIdentity: sourceIdentity,
      stamp: Object(),
    );
    _pendingRoute = route;
    try {
      await open(
        uri,
        autoplay: autoplay,
        httpHeaders: httpHeaders,
        start: start,
      );
    } finally {
      if (_pendingRoute == route) _pendingRoute = null;
    }
  }

  Future<void> open(
    String uri, {
    bool autoplay = true,
    Map<String, String>? httpHeaders,
    Duration? start,
  }) {
    final route = _pendingRoute;
    _pendingRoute = null;
    final directWebDav = route?.directWebDav ?? false;
    final sourceIdentity = route?.sourceIdentity;
    final generation = ++_mediaGeneration;
    return _playerLock.synchronized(() async {
      if (_disposed || generation != _mediaGeneration) return;
      try {
        _mediaProbeTimer?.cancel();
        _stallTimer?.cancel();
        _resetDiagnostics();
        _resetPlaybackState();
        _desiredPlaying = autoplay;
        _resumeForeground = autoplay && _shouldPauseInBackground;
        _startDownloadPriority(uri);
        _sourceVideoKey = PlaybackSettingsService.sourceVideoKey(
          sourceIdentity ?? uri,
        );
        final stored = PlaybackSettingsService.loadSourceVideo(_sourceVideoKey);
        _sourceColorMode = stored.color;
        _sourceHwdec = stored.hwdec;
        _knownColorRisk = stored.knownRisk;
        _autoSwitchFailed = false;
        _signal = unknownVideoColorSignal;
        _nativeColorValues = const {};
        _colorIssue = null;
        _cacheLimit = 0;
        await _ensureInitialized();
        if (!_current(generation)) return;
        // Stop the previous file before closing its authenticated proxy.
        await _player?.stop();
        await _directProxy?.close();
        _directProxy = null;
        if (!_current(generation)) return;
        final renderer = _desiredRenderer(preferences.value);
        if (Platform.isAndroid && _activeRenderer != renderer) {
          await _releasePlayer();
          await _createPlayer(renderer);
        }
        final player = _player;
        if (!_current(generation) || player == null) return;
        if (directWebDav) {
          WebDavDiagnostics.recordPlayer(event: WebDavPlayerEvent.open);
          _directProxy = await WebDavPlaybackProxy.start(
            Uri.parse(uri),
            headers: httpHeaders,
            clientFactory: () =>
                NetworkService.createClient(strictCertificates: true),
            fallbackClientFactory: NetworkService.createMediaFallbackClient,
          );
        }
        if (!_current(generation)) {
          await _directProxy?.close();
          _directProxy = null;
          return;
        }
        final playbackUri = _directProxy?.url ?? uri;
        _publishColorStatus();
        await _setNativeProperty('audio-delay', '0');
        if (_lastSubtitleProperties['sub-visibility'] == 'no' &&
            preferences.value.showSubtitle) {
          await _syncSubtitleOutput(player);
        }
        await _configurePlayer(
          playbackUri,
          preferences.value.defaultPlaybackSpeed,
        );
        if (_disposed || generation != _mediaGeneration) return;
        await player.open(
          Media(
            playbackUri,
            httpHeaders: _directProxy == null ? httpHeaders : null,
            start: start,
          ),
          play: autoplay && !_shouldPauseInBackground,
        );
        if (_disposed || generation != _mediaGeneration) return;
        core.value = core.value.copyWith(loading: false);
        _startMediaProbe();
      } catch (error) {
        if (_disposed || generation != _mediaGeneration) return;
        final safeError = sanitizePlaybackError(error);
        _setPlaybackFailed(safeError);
        throw Exception(safeError);
      }
    });
  }

  Future<void> _setNativeProperty(String name, String value) async {
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      try {
        // setProperty wraps synchronous FFI even though it returns a Future.
        // Shader compilation / inference must never block Flutter's UI isolate.
        await platform.command(['set', name, value]);
      } catch (e) {
        Log.w(
          'Player',
          'setNativeProperty $name failed: ' + sanitizePlaybackError(e),
        );
      }
    }
  }

  Future<void> _applyHwdec() => _setNativeProperty(
    'hwdec',
    animeJaNai?.hwdec ??
        effectiveHwdec(_preferredDecoder(preferences.value), _activeRenderer),
  );

  void _syncDanmakuActivity() {
    final state = core.value;
    if (state.playing && !state.buffering && !state.failed) {
      danmaku.resume();
    } else {
      danmaku.pause();
    }
  }

  void _onPlaying(bool playing) {
    animeJaNai?.playingChanged(playing);
    if (playing && _shouldPauseInBackground) {
      _resumeForeground = _desiredPlaying;
      unawaited(_player?.pause());
      return;
    }
    final current = core.value;
    if (current.playing == playing) return;
    if (!playing && !core.value.failed) _syncPosition(_nativePosition);
    core.value = current.copyWith(playing: playing);
    _syncDanmakuActivity();
  }

  void _onPosition(Duration position) {
    if (core.value.failed && !_rebuilding) return;
    final target = _unsettledSeekTarget;
    if (target != null &&
        (position - target).abs() <= const Duration(seconds: 1)) {
      _recentSeekTarget = null;
      _recentSeekClock = null;
    }
    final current = timeline.value;
    final elapsed = position.inMilliseconds - current.position.inMilliseconds;
    // Only the moving progress bar and danmaku clock need sampling.
    if (!core.value.playing ||
        elapsed < 0 ||
        position == current.duration ||
        elapsed >= _timelineIntervalMs) {
      _syncPosition(position);
      _sampleSync(position);
    }
    if (elapsed > 0 && core.value.buffering) _updateStallTimer();
    if (_reversePlayback == null) skips._onPosition(position);
  }

  void _syncPosition(Duration position, {bool reposition = false}) {
    timeline.value = timeline.value.copyWith(position: position);
    danmaku.syncTime(position, reposition: reposition);
  }

  void _onDuration(Duration duration) {
    final previous = timeline.value.duration;
    if (duration == previous) return;
    timeline.value = timeline.value.copyWith(duration: duration);
    if (duration.inMilliseconds != previous.inMilliseconds) {
      skips._onDuration(duration);
    }
  }

  void _onBuffering(bool buffering) {
    if (core.value.buffering == buffering) return;
    core.value = core.value.copyWith(buffering: buffering);
    _updateStallTimer();
    _syncDanmakuActivity();
  }

  void _onError(String error) {
    if (isSessionSubtitleError(error, _subtitleDir)) return;
    if (animeJaNai?.ownsError(error) == true) return;
    final safeError = sanitizePlaybackError(error);
    Log.w('Playback', 'Playback error: $safeError');
    if ((_player?.state.playing ?? false) &&
        !isFatalPlaybackError(safeError) &&
        !(directWebDav && directRetryable)) {
      return;
    }
    if (directWebDav) {
      WebDavDiagnostics.recordPlayer(
        event: WebDavPlayerEvent.nativeError,
        status: directUpstreamStatus,
        fault: WebDavDiagnostics.nativeFault(safeError),
      );
      if (_directProxy?.invalidMediaResponse == true) {
        _setPlaybackFailed('WebDAV 返回的数据不是有效视频或分段响应');
        return;
      }
    }
    _setPlaybackFailed(safeError);
  }

  void _setPlaybackFailed(String error) {
    if (_disposed) return;
    _stallTimer?.cancel();
    core.value = core.value.copyWith(
      loading: false,
      buffering: false,
      errorMessage: error,
    );
    unawaited(_player?.pause());
    _syncDanmakuActivity();
  }

  void onLifecycle(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) return;
    final background = state != AppLifecycleState.resumed;
    if (_inBackground == background) return;
    _inBackground = background;
    if (_shouldPauseInBackground && core.value.playing) {
      _resumeForeground = _desiredPlaying;
      _stallTimer?.cancel();
      unawaited(_player?.pause());
    } else if (!background && _resumeForeground) {
      _resumeForeground = false;
      if (_desiredPlaying && !_roomConnected && !core.value.failed) {
        unawaited(_player?.play());
      }
    }
  }

  Future<void> play({bool remote = false}) async {
    if (_disposed ||
        _shouldPauseInBackground ||
        (!remote && !canControlPlayback)) {
      return;
    }
    _desiredPlaying = true;
    await _player?.play();
    _updateStallTimer();
  }

  Future<void> pause({bool remote = false}) async {
    if (_disposed || (!remote && !canControlPlayback)) return;
    _desiredPlaying = false;
    _resumeForeground = false;
    DownloadBandwidthGovernor.instance.remove(this);
    _stallTimer?.cancel();
    animeJaNai?.userPaused();
    await _player?.pause();
  }

  Future<void> stop() {
    final generation = ++_mediaGeneration;
    return _playerLock.synchronized(() async {
      if (_disposed || generation != _mediaGeneration) return;
      _mediaProbeTimer?.cancel();
      _stallTimer?.cancel();
      _desiredPlaying = false;
      _resumeForeground = false;
      _stopDownloadPriority();
      _resetDiagnostics();
      _resetPlaybackState(loading: false);
      await _player?.stop();
      await _directProxy?.close();
      _directProxy = null;
    });
  }

  void togglePlayback() {
    final player = _player;
    if (_disposed || !canControlPlayback || player == null) return;
    if (_shouldPauseInBackground) {
      if (player.state.playing) unawaited(pause());
      return;
    }
    _desiredPlaying = !player.state.playing;
    if (!_desiredPlaying) {
      _resumeForeground = false;
      _stallTimer?.cancel();
      animeJaNai?.userPaused();
    }
    unawaited(player.playOrPause());
  }

  Future<void> seekBy(Duration delta) => seek(timeline.value.position + delta);

  Future<void> seek(Duration target, {bool remote = false}) =>
      _seek(target, remote: remote);

  Future<void> _seek(
    Duration target, {
    bool remote = false,
    bool fromSkip = false,
  }) async {
    if (_disposed || (!remote && !canControlPlayback)) return;
    final generation = _mediaGeneration;
    if (!remote) _seekRevision++;
    _updateStallTimer();
    // Calibration seeks move the video for inspection, not watch progress.
    // Capture this before awaiting the native seek: editing can end meanwhile.
    final previewingSelection = skips.selection.value != null;
    final position = target.clamp(Duration.zero, timeline.value.duration);
    _recentSeekTarget = position;
    _recentSeekClock = Stopwatch()..start();
    if (!fromSkip) {
      skips._onSeek(position);
    }
    final resumeAfterSeek = _player?.state.completed == true;
    _syncPosition(position, reposition: true);
    final epoch = diagnostics.sync.startSeek();
    var succeeded = false;
    try {
      await _player?.seek(position);
      succeeded = true;
    } finally {
      diagnostics.sync.endSeek(
        epoch,
        succeeded: succeeded,
        targetMs: position.inMilliseconds,
        manual: !remote && !fromSkip && !previewingSelection,
      );
    }
    if (_disposed || generation != _mediaGeneration || core.value.failed) {
      return;
    }
    if (resumeAfterSeek && !previewingSelection) {
      await play(remote: remote);
    }
    if (!previewingSelection && !_disposed && generation == _mediaGeneration) {
      _seekEvents.add(position);
    }
  }

  Future<void> setRate(double rate, {bool roomCorrection = false}) async {
    if (_disposed || (_roomConnected && !roomCorrection)) return;
    final normalized = rate.isFinite && rate > 0 ? rate : 1.0;
    if (core.value.playbackRate == normalized &&
        (_player == null || _player!.state.rate == normalized)) {
      return;
    }
    core.value = core.value.copyWith(playbackRate: normalized);
    danmaku.playbackRate = normalized;
    await _player?.setRate(normalized);
  }

  void setDoubleSpeed(bool enabled) {
    if (_disposed ||
        _roomConnected ||
        overlay.value.controlsLocked ||
        (enabled && skips.selection.value != null) ||
        overlay.value.doubleSpeed == enabled) {
      return;
    }
    if (enabled) {
      _lastPlaybackRate = core.value.playbackRate;
      _longPressStartRate = preferences.value.longPressSpeed.clamp(
        0.0,
        _maxLongPressRate,
      );
      _playingBeforeLongPress = core.value.playing;
      overlay.value = overlay.value.copyWith(
        doubleSpeed: true,
        longPressRate: _longPressStartRate,
      );
      _applyLongPressRate(_longPressStartRate);
      return;
    }

    _stopReversePlayback();
    overlay.value = overlay.value.copyWith(doubleSpeed: false);
    _endLongPress();
  }

  void updateDoubleSpeedOffset(double horizontalOffset) {
    if (_disposed || _roomConnected || !overlay.value.doubleSpeed) return;
    final rate =
        (_longPressStartRate + horizontalOffset / _longPressPixelsPerRate)
            .clamp(-_maxLongPressRate, _maxLongPressRate)
            .toDouble();
    final steppedRate = (rate * 10).round() / 10;
    if (overlay.value.longPressRate == steppedRate) return;
    overlay.value = overlay.value.copyWith(longPressRate: steppedRate);
    _applyLongPressRate(steppedRate);
  }

  Future<void> configureWatchParty({
    required bool connected,
    required bool canControl,
  }) async {
    if (_disposed || (!connected && !_roomConnected)) return;
    if (connected && !_roomConnected && !overlay.value.doubleSpeed) {
      _lastPlaybackRate = core.value.playbackRate;
    }
    final rate = connected ? 1.0 : _lastPlaybackRate;
    _roomConnected = connected;
    _roomCanControl = canControl;
    if (connected && overlay.value.doubleSpeed) {
      _stopReversePlayback();
      overlay.value = overlay.value.copyWith(doubleSpeed: false);
    }
    skips._updateSuggestion();
    if (!canControlPlayback) {
      seekPreview.value = null;
      skips.cancelEdit(restorePlayback: false);
      skips.dismiss();
    }
    if (core.value.playbackRate != rate) {
      await setRate(rate, roomCorrection: true);
    }
  }

  Future<void> _applyLongPressRate(double rate) async {
    if (_disposed || !overlay.value.doubleSpeed) return;
    if (rate > 0) {
      _stopReversePlayback();
      await setRate(rate);
      if (_playingBeforeLongPress &&
          overlay.value.doubleSpeed &&
          overlay.value.longPressRate == rate &&
          !core.value.playing) {
        await play();
      }
      return;
    }

    if (rate == 0) _stopReversePlayback();
    if (core.value.playing) await pause();
    final player = _player;
    if (rate < 0 &&
        player != null &&
        _reversePlayback == null &&
        !_disposed &&
        overlay.value.doubleSpeed &&
        overlay.value.longPressRate == rate) {
      // A slow seek also consumes gesture time. Start each step at mpv's confirmed position.
      final elapsed = Stopwatch()..start();
      _reversePlayback = Stream<void>.periodic(_reverseTickInterval)
          .asyncMap((_) {
            final target =
                player.state.position +
                elapsed.elapsed * overlay.value.longPressRate;
            elapsed.reset();
            if (target <= Duration.zero) _stopReversePlayback();
            return player.seek(target.isNegative ? Duration.zero : target);
          })
          .listen(
            null,
            cancelOnError: true,
            onError: (Object error) {
              _stopReversePlayback();
              Log.w(
                'Playback',
                'Reverse seek: ${sanitizePlaybackError(error)}',
              );
            },
          );
    }
  }

  void _stopReversePlayback() {
    _reversePlayback?.cancel();
    _reversePlayback = null;
  }

  Future<void> _endLongPress() async {
    final generation = _mediaGeneration;
    await setRate(_lastPlaybackRate);
    if (_disposed ||
        generation != _mediaGeneration ||
        overlay.value.doubleSpeed ||
        skips.selection.value != null ||
        _roomConnected) {
      return;
    }
    if (_playingBeforeLongPress) {
      if (!core.value.playing) await play();
    } else if (core.value.playing) {
      await pause();
    }
  }

  void previewSeek(Duration? position) {
    if (_disposed || !canControlPlayback || overlay.value.controlsLocked) {
      return;
    }
    if (position == null && seekPreview.value != null) setControlsVisible(true);
    seekPreview.value = position?.clamp(Duration.zero, timeline.value.duration);
  }

  void commitSeekPreview() {
    final target = seekPreview.value;
    if (target == null) return;
    previewSeek(null);
    unawaited(seek(target));
  }

  void setControlsVisible(bool visible) {
    if (_disposed) return;
    if (skips.selection.value != null) visible = true;
    if (overlay.value.controlsLocked && visible) return;
    if (overlay.value.controlsVisible != visible) {
      overlay.value = overlay.value.copyWith(controlsVisible: visible);
    }
    _hideControlsTimer?.cancel();
    if (visible && skips.selection.value == null) {
      _hideControlsTimer = Timer(const Duration(seconds: 3), () {
        if (_disposed || seekPreview.value != null) return;
        overlay.value = overlay.value.copyWith(controlsVisible: false);
      });
    }
  }

  void toggleControls() => setControlsVisible(!overlay.value.controlsVisible);

  void setControlsLocked(bool locked) {
    if (_disposed || overlay.value.controlsLocked == locked) return;
    if (locked && skips.selection.value != null) return;
    if (locked) {
      setDoubleSpeed(false);
      seekPreview.value = null;
    }
    overlay.value = overlay.value.copyWith(
      controlsLocked: locked,
      controlsVisible: !locked,
    );
    setControlsVisible(!locked);
  }

  Future<void> setVolume(double value) async {
    final next = value.clamp(0.0, 1.0);
    if (_disposed || overlay.value.volume == next) return;
    overlay.value = overlay.value.copyWith(volume: next);
    if (_usesSystemVolume) {
      await Future.wait([
        if (FlutterVolumeController.showSystemUI)
          FlutterVolumeController.updateShowSystemUI(false),
        FlutterVolumeController.setVolume(next),
      ]);
    } else {
      await _player?.setVolume(next * 100);
    }
  }

  void setBrightness(double value) {
    final next = value.clamp(0.0, 1.0);
    if (_disposed || overlay.value.brightness == next) return;
    overlay.value = overlay.value.copyWith(brightness: next);
  }

  void setDanmakuVisible(bool visible) {
    if (overlay.value.showDanmaku == visible) return;
    overlay.value = overlay.value.copyWith(showDanmaku: visible);
  }

  void setDanmakuInputVisible(bool visible) {
    if (overlay.value.showDanmakuInput == visible) return;
    overlay.value = overlay.value.copyWith(showDanmakuInput: visible);
    if (visible) setControlsVisible(false);
  }

  Future<void> updatePreferences(
    PlaybackPreferences next, {
    bool persist = true,
  }) async {
    if (_disposed) return;
    final previous = preferences.value;
    if (!supportsHlsAdFiltering && next.filterHlsAds != previous.filterHlsAds) {
      // A direct source cannot reload through the adapter HLS filter.
      next = next.copyWith(filterHlsAds: previous.filterHlsAds);
    }
    final hwdec = PlaybackSettingsService.normalizeHwdecMode(next.hwdecMode);
    if (hwdec != next.hwdecMode) next = next.copyWith(hwdecMode: hwdec);
    if (Platform.isAndroid) {
      final rendererChanged = previous.videoRenderer != next.videoRenderer;
      final enhancementChanged =
          previous.videoEnhancementMode != next.videoEnhancementMode;
      if (rendererChanged &&
          next.videoRenderer == mediacodecEmbedRenderer &&
          next.videoEnhancementMode != VideoEnhancementMode.off) {
        next = next.copyWith(videoEnhancementMode: VideoEnhancementMode.off);
      } else if (enhancementChanged &&
          next.videoEnhancementMode != VideoEnhancementMode.off &&
          next.videoRenderer == mediacodecEmbedRenderer) {
        next = next.copyWith(videoRenderer: 'gpu');
      }
    }
    await Future.wait<void>([
      if (persist)
        _settingsLock.synchronized(() async {
          await PlaybackSettingsService.saveChanges(
            _persistedPreferences,
            next,
          );
          _persistedPreferences = next;
        }),
      if (previous != next) _applyPreferences(previous, next),
    ]);
    if (!_disposed && previous.filterHlsAds != next.filterHlsAds) {
      await onHlsAdFilterChanged?.call(next.filterHlsAds);
    }
  }

  Future<void> _applyPreferences(
    PlaybackPreferences previous,
    PlaybackPreferences next,
  ) async {
    preferences.value = next;
    skips._updateSuggestion();
    if (previous.enableSkipOpEd && !next.enableSkipOpEd) {
      skips._clearPrompt();
    }

    final renderer = _desiredRenderer(next);
    final rendererChanged = _activeRenderer != renderer;
    if (Platform.isAndroid && rendererChanged) {
      await _rebuildForRenderer(renderer);
    } else {
      final player = _player;
      if (player != null &&
          (previous.showSubtitle != next.showSubtitle ||
              previous.subtitleConfig != next.subtitleConfig)) {
        await _syncSubtitleOutput(player);
      }
      if (previous.videoEnhancementMode != next.videoEnhancementMode) {
        await _playerLock.synchronized(_syncVideoEnhancement);
      }
      if (previous.hwdecMode != next.hwdecMode)
        await _playerLock.synchronized(_applyHwdec);
      if (rendererChanged) {
        await _syncProperties(
          buildRendererSwitchProperties(renderer: renderer),
        );
        _activeRenderer = renderer;
      }
    }
    _publishColorStatus();
  }

  /// 切换去广告时由播放会话重新准备当前媒体。
  Future<void> Function(bool enabled)? onHlsAdFilterChanged;

  /// Evaluated against the current source, including automatic source matching.
  bool Function()? hlsAdFilterCapability;
  bool get supportsHlsAdFiltering => hlsAdFilterCapability?.call() ?? false;

  Future<bool> toggleVideoEnhancement() async {
    final current = preferences.value;
    final enabling = current.videoEnhancementMode == VideoEnhancementMode.off;
    await setVideoEnhancementMode(
      enabling ? current.lastVideoEnhancementMode : VideoEnhancementMode.off,
    );
    return enabling;
  }

  Future<void> setVideoEnhancementMode(VideoEnhancementMode mode) async {
    final current = preferences.value;
    if (current.videoEnhancementMode == mode) return;
    await updatePreferences(
      current.copyWith(
        videoEnhancementMode: mode,
        lastVideoEnhancementMode: mode == VideoEnhancementMode.off
            ? current.videoEnhancementMode
            : mode,
      ),
    );
  }

  // Subtitle-only work must never fail open(), pause the video, or re-enter
  // _playerLock when revealing a track selected under that lock.
  Future<void> _syncSubtitleOutput(Player player) =>
      _subtitleOutputLock.synchronized(() async {
        bool current() => !_disposed && identical(_player, player);
        if (!current()) return;
        final native = player.platform;
        if (native is! NativePlayer || !native.configuration.libass) {
          diagnostics.rendering(
            Platform.isAndroid ? SubtitleOutput.direct : SubtitleOutput.flutter,
          );
          return;
        }

        if (_subtitleFonts == null && _lastSubtitleProperties.isEmpty) {
          try {
            final dir = _subtitleDir ??= await Directory.systemTemp.createTemp(
              'baka-sub-',
            );
            _subtitleFonts = await prepareSubtitleFonts(dir);
          } on FileSystemException {
            // Bitmap subtitles and ASS attachments can still be rendered.
          }
        }
        if (!current()) return;
        final prefs = preferences.value;
        final fallback = needsFlutterText(
          diagnostics.codec,
          prefs.subtitleConfig,
          _subtitleFonts,
        );
        final showNative = prefs.showSubtitle && !fallback;
        bool? visible;
        var failed = false;
        try {
          final props = nativeSubtitleProperties(
            prefs.subtitleConfig,
            visible: showNative,
            fonts: _subtitleFonts,
          );
          for (final entry in props.entries) {
            if (!current()) return;
            if (_lastSubtitleProperties[entry.key] != entry.value) {
              await native.setProperty(entry.key, entry.value);
            }
          }
          // media_kit's setProperty discards mpv's return code. Verify the
          // active switches without interpreting them as rendered pixels.
          visible = switch (await native.getProperty('sub-visibility')) {
            'yes' => true,
            'no' => false,
            _ => null,
          };
          failed =
              visible != showNative ||
              await native.getProperty('secondary-sub-visibility') != 'no' ||
              await native.getProperty('sub-ass') != 'yes' ||
              await native.getProperty('sub-ass-override') != 'no' ||
              (_subtitleFonts != null &&
                  await native.getProperty('sub-fonts-dir') !=
                      _subtitleFonts!.directory);
          if (!current()) return;
          _lastSubtitleProperties = failed ? const {} : props;
        } catch (_) {
          failed = true;
        }
        if (current()) {
          diagnostics.rendering(
            fallback && visible == false
                ? SubtitleOutput.fallback
                : SubtitleOutput.native,
            nativeVisible: visible,
            setupFailed: failed,
            fontMissing:
                _subtitleFonts == null || _subtitleFonts?.family == 'Roboto',
          );
        }
      });

  Future<void> updateSubtitleConfig(SubtitleConfig config) =>
      updatePreferences(preferences.value.copyWith(subtitleConfig: config));

  Future<void> setSubtitleVisible(bool visible) =>
      updatePreferences(preferences.value.copyWith(showSubtitle: visible));

  bool _current(int generation) => !_disposed && generation == _mediaGeneration;

  String get directPlaybackSummary {
    if (!directWebDav) return '';
    final range = switch (rangeSupport) {
      RangeSupport.unknown => '分段读取尚未验证',
      RangeSupport.partial => '服务端返回 206 分段',
      RangeSupport.ignored => '服务端忽略 Range（拖动可能受限）',
      RangeSupport.rejected => '服务端拒绝 Range（416）',
    };
    final status = directUpstreamStatus;
    if (_directProxy?.redirectRefused == true) return 'WebDAV · 已在本地阻止不安全跳转';
    if (_directProxy?.invalidMediaResponse == true) {
      return 'WebDAV · 服务器返回的不是有效视频数据或分段响应';
    }
    final transport = _directProxy?.lastTransportFault;
    if (transport != null) {
      final cause = switch (transport) {
        WebDavTransportFault.dns => '域名解析失败',
        WebDavTransportFault.refused => '目标连接被拒绝',
        WebDavTransportFault.reset => '连接被中断',
        WebDavTransportFault.unreachable => '目标网络不可达',
        WebDavTransportFault.timeout => '连接超时',
        WebDavTransportFault.tls => 'HTTPS 证书或握手失败',
        WebDavTransportFault.invalidRedirect => '跳转地址无效',
        WebDavTransportFault.clientFormat => '网络响应格式异常',
        WebDavTransportFault.clientArgument => '网络客户端参数异常',
        WebDavTransportFault.protocol => 'HTTP 连接异常',
        WebDavTransportFault.other => '网络连接异常',
      };
      return 'WebDAV · ${status == 302 ? '跳转后：' : ''}$cause';
    }
    return 'WebDAV · ' +
        range +
        (status == null ? '' : ' · HTTP ' + status.toString());
  }

  String diagnosticReport() {
    final c = colorStatus.value;
    final base = diagnostics.report(
      visible: preferences.value.showSubtitle,
      delayMs: audioDelayMs.value,
      serverTracks: externalSubtitles.length,
    );
    return [
      base,
      describeVideoColor(c.signal),
      '输出 ' +
          (c.compatibleOutput ? '兼容 SDR（请求）' : '原色自动') +
          ' · 渲染器 ' +
          (c.renderer ?? '未报告') +
          ' · 解码 ' +
          (c.decoder ?? '未报告'),
      if (c.issue != null) c.issue!,
      if (directWebDav) directPlaybackSummary,
    ].join('\n');
  }

  Future<String> currentDiagnosticReport() async {
    final native = _player?.platform;
    if (native is! NativePlayer || _disposed) return diagnosticReport();
    final generation = _mediaGeneration;
    final revision = _subtitleRevision;
    try {
      final snapshot = await subtitleSnapshot(native.getProperty);
      if (_current(generation) &&
          revision == _subtitleRevision &&
          identical(native, _player?.platform)) {
        return '${diagnosticReport()}\n$snapshot';
      }
    } catch (_) {
      // Copy the safe session summary even if the device is detaching.
    }
    return diagnosticReport();
  }

  void _resetDiagnostics() {
    _subtitleRevision++;
    diagnostics.reset();
    _mountedSubtitle = null;
    _mounted.clear();
    _subtitleFiles.clear();
    audioDelayMs.value = 0;
  }

  void _sampleSync(Duration position) {
    final state = core.value;
    final native = _player?.platform;
    if (native is! NativePlayer ||
        state.loading ||
        state.buffering ||
        !state.playing ||
        _reversePlayback != null ||
        !diagnostics.sync.due(position.inMilliseconds)) {
      return;
    }
    unawaited(
      diagnostics.sync.sample(
        position.inMilliseconds,
        audioDelayMs.value,
        () async {
          if (await native.getProperty('seeking') == 'yes') return null;
          final value = await native.getProperty('avsync');
          return identical(native, _player?.platform) ? value : null;
        },
      ),
    );
  }

  Future<void> _observeTracks(Player player, Tracks tracks) async {
    final generation = _mediaGeneration;
    final count = tracks.subtitle
        .where((t) => int.tryParse(t.id) != null)
        .length;
    // Ignore media_kit's initial/stop event with only auto and no entries.
    if (tracks.video.any((t) => int.tryParse(t.id) != null) ||
        tracks.audio.any((t) => int.tryParse(t.id) != null) ||
        count > 0) {
      diagnostics.tracks(count);
    }
    final native = player.platform;
    if (native is! NativePlayer || diagnostics.busy) return;
    final revision = ++_subtitleRevision;
    try {
      final selected = await selectedSubtitle(native.getProperty);
      if (!_current(generation) ||
          !identical(player, _player) ||
          revision != _subtitleRevision ||
          diagnostics.busy) {
        return;
      }
      final previousCodec = diagnostics.codec;
      if (selected == null) {
        diagnostics.observe(null, null);
      } else if (selected.file.isEmpty) {
        diagnostics.observe(selected.id, (
          source: SubtitleSource.embedded,
          index: selected.id,
        ), codec: selected.codec);
      } else {
        final match = _mounted[selected.id];
        if (match != null && sameSubtitleFile(selected.file, match.track.id)) {
          diagnostics.observe(selected.id, match.ref, codec: selected.codec);
        } else {
          diagnostics.observe(null, null);
        }
      }
      if (previousCodec != diagnostics.codec && native.configuration.libass) {
        await _syncSubtitleOutput(player);
      }
    } catch (_) {
      // A missing property cannot confirm which track is active.
    }
  }

  SubtitleRef? mountedSource(SubtitleTrack track) =>
      _mounted[int.tryParse(track.id)]?.ref;

  Future<void> selectSubtitle(SubtitleTrack track, int generation) =>
      _playerLock.synchronized(() async {
        if (!_current(generation) || diagnostics.busy) return;
        final previous = _mounted[int.tryParse(track.id)];
        final ref =
            previous?.ref ??
            (source: SubtitleSource.embedded, index: int.tryParse(track.id));
        await _applySubtitle(track, ref, generation, external: previous?.track);
      });

  void pickerFailed(int generation) {
    if (!_current(generation) || diagnostics.busy) return;
    diagnostics.record((
      source: SubtitleSource.phone,
      index: null,
    ), SubtitleStep.loadFailed);
  }

  Future<void> mountLocalSubtitle(
    String name,
    int size,
    Stream<List<int>> input,
    int generation,
  ) => _loadSubtitle(
    (source: SubtitleSource.phone, index: null),
    generation,
    () => ExternalSubtitle.readPicked(name, size, input),
    ExternalSubtitle.extensionOf(name),
  );

  Future<void> mountServerSubtitle(ExternalSubtitle subtitle, int generation) =>
      _loadSubtitle(
        (source: SubtitleSource.emby, index: subtitle.index),
        generation,
        subtitle.load,
        'srt',
        server: subtitle,
      );

  Future<void> _loadSubtitle(
    SubtitleRef ref,
    int generation,
    Future<List<int>> Function() read,
    String extension, {
    ExternalSubtitle? server,
  }) async {
    if (!_current(generation) || diagnostics.busy) return;
    diagnostics.record(ref, SubtitleStep.loading);
    try {
      final cached = _subtitleFiles[server];
      final bytes = cached != null && await cached.exists()
          ? null
          : await read();
      if (!_current(generation)) return;
      await _playerLock.synchronized(() async {
        if (!_current(generation)) return;
        File file;
        if (bytes == null) {
          file = cached!;
        } else {
          final directory = _subtitleDir ??= await Directory.systemTemp
              .createTemp('baka-sub-');
          file = File('${directory.path}/${_nextSubtitle++}.$extension');
          await file.writeAsBytes(bytes);
          if (!_current(generation)) return;
          if (server != null) _subtitleFiles[server] = file;
        }
        final track = SubtitleTrack.uri(
          file.absolute.uri.toString(),
          title: ref.source.label,
        );
        await _applySubtitle(track, ref, generation, external: track);
      });
    } catch (_) {
      if (_current(generation)) {
        diagnostics.record(ref, SubtitleStep.loadFailed);
      }
    }
  }

  // Called under _playerLock. media_kit reports the requested URI in its
  // state even if mpv rejected sub-add. Trust only the selected native row.
  Future<void> _applySubtitle(
    SubtitleTrack track,
    SubtitleRef ref,
    int generation, {
    SubtitleTrack? external,
    bool reveal = true,
  }) async {
    final player = _player;
    final native = player?.platform;
    final mounting = track.uri;
    final previous = diagnostics.sid;
    _subtitleRevision++;
    diagnostics.record(
      ref,
      mounting ? SubtitleStep.mounting : SubtitleStep.selecting,
    );
    try {
      if (player == null || native is! NativePlayer) {
        throw StateError('No native player');
      }
      await player.setSubtitleTrack(track);
      final selected = await verifySubtitle(
        native.getProperty,
        expectedId: mounting ? null : int.parse(track.id),
        fileUri: external?.id,
      );
      if (!_current(generation)) return;
      final id = selected.id;
      _mountedSubtitle = external;
      if (external != null) _mounted[id] = (ref: ref, track: external);
      diagnostics.record(
        ref,
        SubtitleStep.selected,
        sid: id,
        codec: selected.codec,
      );
    } catch (_) {
      if (!_current(generation)) return;
      if (player != null) {
        final old = player.state.tracks.subtitle
            .where((t) => t.id == previous?.toString())
            .firstOrNull;
        try {
          await player.setSubtitleTrack(old ?? SubtitleTrack.auto());
        } catch (_) {
          // The readback below still reports the actual selection if available.
        }
      }
      if (!_current(generation)) return;
      diagnostics.observe(null, null);
      diagnostics.record(
        ref,
        mounting ? SubtitleStep.mountFailed : SubtitleStep.selectFailed,
      );
      if (player != null) await _observeTracks(player, player.state.tracks);
      return;
    }
    await _syncSubtitleOutput(player);
    if (!_current(generation)) return;
    if (reveal && !preferences.value.showSubtitle) {
      // A preferences write error must not reclassify a verified native mount.
      try {
        await setSubtitleVisible(true);
      } catch (_) {
        // The live switch and report still show the actual visibility.
      }
    }
  }

  Future<void> setAudioDelay(int milliseconds) {
    final generation = _mediaGeneration;
    return _playerLock.synchronized(() async {
      final platform = _player?.platform;
      if (_disposed || generation != _mediaGeneration) return;
      if (platform is! NativePlayer) {
        throw StateError('audio delay unavailable');
      }
      final value = milliseconds.clamp(-2000, 2000);
      await _setNativeProperty(
        'audio-delay',
        (value / 1000).toStringAsFixed(3),
      );
      final applied = double.tryParse(
        await platform.getProperty('audio-delay'),
      );
      if (applied == null ||
          !applied.isFinite ||
          (applied * 1000 - value).abs() > 1) {
        throw StateError('audio delay not applied');
      }
      if (!_disposed && generation == _mediaGeneration) {
        audioDelayMs.value = value;
      }
    });
  }

  Future<Map<String, String>> loadTechnicalInfo() async {
    final player = _player;
    if (player == null || _disposed) return const {};
    final properties = await readNativePlaybackProperties(player);
    if (_disposed || !identical(player, _player)) return const {};
    final state = player.state;
    return {
      ...properties,
      'width': ?state.videoParams.w?.toString(),
      'height': ?state.videoParams.h?.toString(),
      'audio-channels': ?state.audioParams.channelCount?.toString(),
      'renderer-profile': _activeRenderer,
      'enhancement': enhancement.value == VideoEnhancementMode.off
          ? '关闭'
          : 'Anime4K · ${enhancement.value.label}',
    };
  }

  Future<void> resetPreferences() {
    const defaults = defaultPlaybackPreferences;
    overlay.value = overlay.value.copyWith(showDanmaku: true);
    _sourceHwdec = null;
    _sourceColorMode = ColorPlaybackMode.automatic;
    _autoSwitchFailed = false;
    _colorIssue = null;
    unawaited(_saveSourceVideo().catchError((Object _) {}));
    return updatePreferences(defaults).then((_) async {
      final renderer = _desiredRenderer(preferences.value);
      if (Platform.isAndroid && renderer != _activeRenderer) {
        await _rebuildForRenderer(renderer);
      } else {
        await _playerLock.synchronized(_applyHwdec);
      }
      _publishColorStatus();
    });
  }

  Future<void> _configurePlayer(String? mediaUri, double rate) async {
    await _syncProperties(
      buildMediaProperties(
        mediaUri,
        lowMemoryMode: PlaybackSettingsService.getLowMemoryMode(),
        directWebDav: directWebDav,
      ),
    );
    await _syncVideoEnhancement();
    if (Platform.isWindows) {
      await animeJaNai?.configure();
    }
    await _applyHwdec();
    await setRate(rate);
  }

  Future<void> _syncProperties(Map<String, String> properties) async {
    for (final entry in properties.entries) {
      await _setNativeProperty(entry.key, entry.value);
    }
  }

  Future<void> refreshVideoSurface() =>
      _rebuildForRenderer(_activeRenderer, force: true);

  Future<bool> retryDirectWebDav() async {
    if (!directWebDav || _disposed || !hasCurrentMedia) return false;
    WebDavDiagnostics.recordPlayer(
      event: WebDavPlayerEvent.retry,
      status: directUpstreamStatus,
    );
    await _rebuildForRenderer(_activeRenderer, force: true);
    return !_disposed && hasCurrentMedia && !core.value.failed;
  }

  Future<void> _rebuildForRenderer(String renderer, {bool force = false}) {
    final generation = _mediaGeneration;
    return _playerLock.synchronized(() async {
      final player = _player;
      if (!_current(generation) ||
          player == null ||
          (!force && renderer != _desiredRenderer(preferences.value)))
        return;
      if (!force && renderer == _activeRenderer) return;
      final oldRenderer = _activeRenderer;
      final nativePosition = player.state.position;
      // A failed demuxer can clear native position. Recover the last known
      // timeline instead of losing progress or seeking to the first frame.
      final position = core.value.failed
          ? timeline.value.position
          : nativePosition;
      final previousDuration = timeline.value.duration;
      final media = player.state.playlist.medias.firstOrNull;
      final selectedSubtitle = player.state.track.subtitle;
      final subtitleTrack = _mountedSubtitle ?? selectedSubtitle;
      final subtitleRef =
          diagnostics.selected ??
          (
            source: SubtitleSource.embedded,
            index: int.tryParse(subtitleTrack.id),
          );
      final audioTrack = player.state.track.audio;
      final rate = core.value.playbackRate;
      final context = skips.context;
      Object? failure;
      _rebuilding = true;
      _stallTimer?.cancel();

      Future<void> recreate(String chosen) async {
        if (!_current(generation)) return;
        _mounted.clear();
        _mountedSubtitle = null;
        _subtitleRevision++;
        diagnostics.observe(null, null);
        await _releasePlayer();
        if (!_current(generation)) return;
        await _createPlayer(chosen);
        if (!_current(generation)) return;
        final newPlayer = _player!;
        _nativeColorValues = const {};
        _resetPlaybackState(loading: media != null);
        await _configurePlayer(media?.uri, rate);
        await _setNativeProperty(
          'audio-delay',
          (audioDelayMs.value / 1000).toStringAsFixed(3),
        );
        if (!_current(generation) || media == null) return;

        // Open paused while restoring the exact file's audio/subtitle tracks,
        // position and playback speed. A source change cancels this restore.
        await newPlayer.open(media.copyWith(start: position), play: false);
        if (!_current(generation)) return;
        for (var i = 0; i < 12; i++) {
          if (!_current(generation)) return;
          if (core.value.failed) throw StateError(core.value.errorMessage!);
          if (newPlayer.state.duration > Duration.zero ||
              newPlayer.state.tracks.video.any(
                (t) => int.tryParse(t.id) != null,
              )) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        if (!_current(generation)) return;
        if (audioTrack.id != 'auto') {
          try {
            await newPlayer.setAudioTrack(audioTrack);
          } catch (_) {
            _colorIssue ??= '重新打开后音轨未恢复';
          }
        }
        skips.setContext(context);
        if (subtitleTrack.id != 'auto' && subtitleTrack.id != 'no') {
          await _applySubtitle(
            subtitleTrack,
            subtitleRef,
            generation,
            external: subtitleTrack.uri ? subtitleTrack : null,
            reveal: false,
          );
        } else if (subtitleTrack.id == 'no') {
          await newPlayer.setSubtitleTrack(subtitleTrack);
        }
        if (!_current(generation)) return;
        if (_desiredPlaying && !_shouldPauseInBackground)
          await newPlayer.play();
        core.value = core.value.copyWith(loading: false);
      }

      try {
        await recreate(renderer);
      } catch (error) {
        if (_current(generation) &&
            !force &&
            renderer == dolbyCompatibleRenderer &&
            oldRenderer != dolbyCompatibleRenderer) {
          _autoSwitchFailed = true;
          _colorIssue = '兼容渲染启动失败，已尝试恢复原输出';
          try {
            await recreate(oldRenderer);
          } catch (fallbackError) {
            failure = fallbackError;
          }
        } else {
          failure = error;
        }
      } finally {
        _rebuilding = false;
      }
      if (!_current(generation)) return;
      if (failure != null) {
        // The session ignores errors while the renderer is being rebuilt.
        // Publish after the swap ends to permit bounded recovery.
        core.value = initialPlaybackCore.copyWith(
          loading: false,
          playbackRate: rate,
        );
        timeline.value = timeline.value.copyWith(
          duration: previousDuration,
          position: position,
        );
        _setPlaybackFailed(sanitizePlaybackError(failure));
      } else {
        _publishColorStatus();
        _startMediaProbe();
      }
    });
  }

  Future<void> _syncVideoEnhancement() async {
    if (_disposed || _player == null) return;
    final settings = preferences.value;
    // Avoid optional enhancement shaders overriding compatibility tone mapping.
    // The stored preference is kept so it works again when leaving this mode.
    final compatibilityOutput =
        Platform.isAndroid &&
        (_activeRenderer == mediacodecEmbedRenderer ||
            _activeRenderer == dolbyCompatibleRenderer);
    final mode = compatibilityOutput
        ? VideoEnhancementMode.off
        : settings.videoEnhancementMode;
    await _syncProperties({
      if (Platform.isAndroid && mode != VideoEnhancementMode.off)
        'fbo-format': 'rgba16f',
      'glsl-shaders': anime4kShaderPath(mode),
      if (Platform.isAndroid && mode == VideoEnhancementMode.off)
        'fbo-format': _activeRenderer == dolbyCompatibleRenderer
            ? 'auto'
            : 'rgba8',
    });
    if (!_disposed) enhancement.value = mode;
  }

  void _resetPlaybackState({bool loading = true}) {
    _recentSeekTarget = null;
    _recentSeekClock = null;
    animeJaNai?.beginMedia();
    skips.setContext(null);
    _stopReversePlayback();
    enhancement.value = VideoEnhancementMode.off;
    core.value = initialPlaybackCore.copyWith(
      loading: loading,
      playbackRate: core.value.playbackRate,
    );
    danmaku.pause();
    timeline.value = emptyPlaybackTimeline;
    danmaku.syncTime(Duration.zero, reposition: true);
    seekPreview.value = null;
    if (overlay.value.doubleSpeed) {
      overlay.value = overlay.value.copyWith(doubleSpeed: false);
    }
  }

  Future<void> _releasePlayer() async {
    _stopReversePlayback();
    final player = _player;
    _player = null;
    videoOutput.value = null;
    await player?.dispose();
  }

  Future<void> dispose() {
    if (_closing case final closing?) return closing.future;
    final closing = _closing = Completer<void>();
    closing.complete(_dispose());
    return closing.future;
  }

  Future<void> _dispose() async {
    _stopDownloadPriority();
    danmaku.dispose();
    skips._dispose();
    _hideControlsTimer?.cancel();
    _mediaProbeTimer?.cancel();
    _stallTimer?.cancel();
    _stopReversePlayback();
    try {
      await Future.wait<void>([
        ?_systemVolume?.cancel(),
        _playerLock
            .synchronized(() async {
              await _releasePlayer();
              await _directProxy?.close();
              _directProxy = null;
            })
            .whenComplete(() => animeJaNai?.dispose()),
        if (_usesSystemVolume && !FlutterVolumeController.showSystemUI)
          FlutterVolumeController.updateShowSystemUI(true),
        _seekEvents.close(),
      ]);
    } finally {
      core.dispose();
      timeline.dispose();
      seekPreview.dispose();
      overlay.dispose();
      await _settingsLock.synchronized(preferences.dispose);
      mediaInfo.dispose();
      enhancement.dispose();
      videoOutput.dispose();
      colorStatus.dispose();
      audioDelayMs.dispose();
      diagnostics.dispose();
      try {
        await _subtitleDir?.delete(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of session subtitles.
      }
    }
  }
}
