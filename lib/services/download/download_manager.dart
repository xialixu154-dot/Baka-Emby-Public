import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_history.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:baka/services/frame_export/export.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min, max;

import 'package:baka/core/app_logger.dart';
import 'package:baka/core/app_storage.dart';
import 'package:baka/core/network_service.dart';
import 'package:baka/instance.dart';
import 'package:baka/models/bgm.dart';
import 'package:baka/models/download_task.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:baka/playback/engine/webdav_playback_proxy.dart';
import 'package:dio/io.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/services/download/hls_offline_remux.dart';
import 'package:baka/playback/data/danmaku_repository.dart';
import 'package:baka/services/source/source_repository.dart';
import 'package:baka/source/hls/hls_playlist.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:file/local.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'package:baka/services/download/download_bandwidth_governor.dart';
import 'package:baka/services/download/emby_download_task.dart';
import 'package:baka/services/download/download_foreground_bridge.dart';

late DownloadService downloads;

class DownloadService {
  DownloadService({DownloadBandwidthGovernor? bandwidth})
      : _bandwidth = bandwidth ?? DownloadBandwidthGovernor.instance {
    if (Platform.isAndroid) {
      _foreground.onPauseRequested = (_) => pause();
    }
  }
  final DownloadBandwidthGovernor _bandwidth;
  DownloadForegroundBridge get _foreground => DownloadForegroundBridge.instance;
  bool get keepsAndroidEngine => Platform.isAndroid && (_active != null || _waiting.isNotEmpty);
  static final _paths = const LocalFileSystem().path;

  static final _illegalPathCharsRe = RegExp(r'[\\/:*?"<>|\r\n]+');
  static final _whitespaceRe = RegExp(r'\s+');
  static final _contentRange = RegExp(
    r'^bytes (\d+)-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );

  final _items = <DownloadTask>[];
  late final _tasks = _DownloadTasksNotifier(UnmodifiableListView(_items));
  final _keys = <String, int>{};
  int _nextKey = 0;
  ValueListenable<List<DownloadTask>> get tasksListenable => _tasks;
  List<DownloadTask> get tasks => _tasks.value;

  Future<void>? _initialization;
  Future<void>? _running;
  bool _closed = false;
  int _restoreSkippedCount = 0;
  int get restoreSkippedCount => _restoreSkippedCount;
  void Function(DownloadTask task)? onCompleted;

  /// 视频与图片下载共用连接池、系统代理和应用关闭时的资源释放。
  final client = NetworkService.createDio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 30),
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      },
    ),
  );

  final _waiting = <DownloadTask>{};
  final _restartApproved = <String>{};
  final _cancelling = <DownloadTask>{};
  _DownloadRun? _active;

  Future<void> init() =>
      _initialization ??= _restore().catchError((Object e, StackTrace stack) {
        _initialization = null;
        Error.throwWithStackTrace(e, stack);
      });

  Future<void> _restore() async {
    await AppStorage.open(AppStorage.downloadTasksBoxName);
    final box = AppStorage.downloadTasksBox;
    if (box.get('download_tasks') case final List legacy) {
      // Preserve any per-task rows that were written before migration
      // finished; never replace them with legacy list indexes.
      final existingIds = <String>{};
      var next = 0;
      for (final key in box.keys.whereType<int>()) {
        if (key >= next) next = key + 1;
        final row = box.get(key);
        if (row is Map && row['id'] is String) {
          existingIds.add(row['id'] as String);
        }
      }
      final rows = <int, dynamic>{};
      for (final row in legacy) {
        if (row is Map &&
            row['id'] is String &&
            !existingIds.add(row['id'] as String))
          continue;
        rows[next++] = row;
      }
      if (rows.isNotEmpty) await box.putAll(rows);
      await box.delete('download_tasks');
    }
    if (_closed) return;
    // Reserve every existing numeric key, even malformed rows, and stage
    // the restore before publishing. A single obsolete row must not hide
    // all other download records or be overwritten by a new task.
    final restored = <DownloadTask>[];
    final keys = <String, int>{};
    var nextKey = 0, skipped = 0;
    for (final key in box.keys) {
      if (key is! int) {
        skipped++;
        continue;
      }
      if (key >= nextKey) nextKey = key + 1;
      try {
        final row = box.get(key);
        if (row is! Map) throw const FormatException('Invalid download record');
        final task = DownloadTask.fromJson(row);
        if (task.id.isEmpty || keys.containsKey(task.id)) {
          task.dispose();
          skipped++;
          continue;
        }
        if (task.status == DownloadStatus.downloading || task.status == DownloadStatus.waiting) {
          task.status = DownloadStatus.paused;
        }
        final partial = task.partialPath ?? (task.kind == DownloadTaskKind.file ? task.filePath : null);
        if (task.status != DownloadStatus.completed && partial != null) {
          final file = File(partial);
          if (await file.exists()) {
            final bytes = await file.length();
            final total = task.progress.value.total;
            task.progress.value = (bytes: bytes, total: total, fraction: total > 0 ? (bytes / total).clamp(0.0, 1.0).toDouble() : 0.0);
          }
        }
        restored.add(task);
        keys[task.id] = key;
      } catch (_) {
        skipped++;
      }
    }
    if (_closed) {
      for (final task in restored) {
        task.dispose();
      }
      return;
    }
    _restoreSkippedCount = skipped;
    _items.addAll(restored);
    _keys.addAll(keys);
    _nextKey = nextKey;
    _waiting.addAll(
      restored.where((task) => task.status == DownloadStatus.waiting),
    );
    _tasks.changed();
    _processQueue();
  }

  Future<void>? _disposing;
  Future<void> dispose() => _disposing ??= _dispose();
  Future<void> _dispose() async {
    _closed = true;
    _active?.token.cancel();
    try {
      await _initialization;
      await _running;
      await _fileCleanup;
      if (_initialization != null) await AppStorage.downloadTasksBox.flush();
    } finally {
      if (Platform.isAndroid) {
        _foreground.onPauseRequested = null;
        await _foreground.stop();
      }
      client.close(force: true);
      for (final task in tasks) {
        task.dispose();
      }
      _waiting.clear();
      onCompleted = null;
      _tasks.dispose();
    }
  }

  void _store(Iterable<DownloadTask> changed) {
    final rows = {
      for (final task in changed)
        if (_keys[task.id] case final key?) key: task.toJson(),
    };
    if (rows.isNotEmpty) _publish(AppStorage.downloadTasksBox.putAll(rows));
  }

  void _publish(Future<void> write) {
    unawaited(
      write.catchError(
        (Object e, StackTrace s) => Log.e('Download', '保存任务失败', e, s),
      ),
    );
    _tasks.changed();
  }

  /// 批量缓存固定提交时的剧集和线路，面板关闭、播放器换源后仍可继续解析。
  Future<void> enqueueEpisodes(
    PlaybackRequest request,
    Iterable<int> indexes, {
    required SourceAdapterService sources,
    required Future<BgmInfo> bgmInfo,
    String? cover,
  }) async {
    if (request.source == '_shared') return;
    request = request.copyWith();
    final sourceName = request.metadata['sourceDisplayName'] as String? ?? '';
    final title = request.title;
    final prefix = sourceName.isEmpty ? '${title}_' : '${title}_[$sourceName]_';
    final subtitle = sourceName.isEmpty ? '' : '$sourceName · ';
    final bgmId = (await bgmInfo).subjectId;
    final numbering = request.numbering;
    final rawScope = request.metadata['historyRouteScope'];
    final webDavScope =
        request.source == '_local' &&
            rawScope is String &&
            RegExp(r'^[a-f0-9]{64}$').hasMatch(rawScope)
        ? rawScope
        : null;
    await init();
    for (final index in indexes) {
      if (_closed) return;
      try {
        final id = '${request.downloadTaskPrefix}${index + 1}';
        if (_keys.containsKey(id)) continue;
        final url = await sources.resolveEpisodeUrl(request, index);
        if (_closed) return;
        if (url == null || url.isEmpty) continue;
        final episode = request.episodes[index].title;
        final keys = request.metadata['historyEpisodeKeys'];
        final episodeKey = webDavScope != null && keys is List && index < keys.length
            ? keys[index] : null;
        final exactEpisode = episodeKey is String
            ? RegExp(r'^s(\d{1,3})e(\d{1,4})$').firstMatch(episodeKey)
            : null;
        final kind = webDavScope != null
            ? DownloadTaskKind.file
            : DownloadTask.inferKind(url);
        final extension = webDavScope != null
            ? _webDavExtension(url)
            : kind == DownloadTaskKind.hls
            ? 'm3u8'
            : 'mp4';
        final safeSuffix =
            '_${sha256.convert(utf8.encode(id)).toString().substring(0, 16)}';
        if (webDavScope != null &&
            _items.any(
              (task) =>
                  _isWebDavTask(task) &&
                  task.url == url &&
                  (task.webDavScope == webDavScope || task.webDavScope == null),
            ))
          continue;
        addTasks([
          DownloadTask(
            id: id,
            url: url,
            filename:
                '${_sanitizePathPart('$prefix$episode')}_${index + 1}$safeSuffix.$extension',
            title: title,
            subtitle: '$subtitle$episode',
            thumbnail: cover,
            bgmId: bgmId,
            episodeIndex: index + 1,
            episodeNumber: exactEpisode == null ? numbering.numberAt(index)
                : int.tryParse(exactEpisode.group(2)!),
            seasonNumber: exactEpisode == null ? null
                : int.tryParse(exactEpisode.group(1)!),
            kind: kind,
            webDavScope: webDavScope,
            groupKey:
                'series:${request.downloadTaskPrefix}:${request.lineIndex ?? 1}',
          ),
        ]);
      } catch (_) {
        Log.w('Download', '解析缓存剧集 ${index + 1} 失败');
      }
    }
  }

  static bool _isWebDavTask(DownloadTask task) {
    if (task.webDavScope != null) return true;
    final uri = Uri.tryParse(task.url);
    return RegExp(r'^_local_0_\d+$').hasMatch(task.id) &&
        uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.userInfo.isEmpty &&
        !uri.hasFragment;
  }

  static String _webDavExtension(String url) {
    final uri = Uri.tryParse(url);
    final path = uri?.pathSegments.lastOrNull ?? '';
    final ext = _paths.extension(path).toLowerCase();
    return RegExp(r'^\.[a-z0-9]{1,5}$').hasMatch(ext)
        ? ext.substring(1)
        : 'video';
  }

  Future<WebDavStorageProvider> _webDavProvider(DownloadTask task) async {
    final box = await openStorageConfigs();
    final candidates = <WebDavStorageProvider>[];
    try {
      for (final value in box.values.whereType<Map>()) {
        WebDavStorageProvider? provider;
        try {
          final config = StorageConfig.fromJson(value);
          if (config.type != StorageProviderType.webdav) continue;
          provider = WebDavStorageProvider(config);
          if ((task.webDavScope == null ||
                  task.webDavScope == provider.routeScope) &&
              provider.isAuthorizedMediaPath(task.url)) {
            candidates.add(provider);
            provider = null;
          }
        } catch (_) {
        } finally {
          provider?.dispose();
        }
      }
      if (candidates.length != 1)
        throw const EmbyError('找不到唯一匹配的 WebDAV 账号，请从原片库重新添加下载');
      return candidates.removeLast();
    } finally {
      for (final provider in candidates) {
        provider.dispose();
      }
    }
  }

  Future<String> _downloadWebDav(_DownloadRun run) async {
    final task = run.task;
    final provider = await _webDavProvider(task);
    WebDavPlaybackProxy? proxy;
    Dio? transport;
    try {
      _throwIfCancelled(run.token);
      // Reuse the playback gateway that validates Range and strips original
      // credentials from every outside HTTPS redirect.
      proxy = await WebDavPlaybackProxy.start(
        Uri.parse(task.url),
        download: true,
        headers: provider.httpHeaders,
        clientFactory: () =>
            NetworkService.createClient(strictCertificates: true),
      );
      final gateway = proxy;
      unawaited(run.token.whenCancel.then((_) => gateway.close()));
      // Never send this one-shot loopback URL through a system proxy.
      transport =
          Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 10),
                receiveTimeout: const Duration(seconds: 45),
                followRedirects: false,
              ),
            )
            ..httpClientAdapter = IOHttpClientAdapter(
              createHttpClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
            );
      return await _downloadDirectFile(
        run,
        downloadUrl: proxy.url,
        transport: transport,
        webDav: true,
      );
    } catch (error) {
      if (run.token.isCancelled ||
          error is EmbyError &&
              error.message.startsWith(downloadRestartRequiredPrefix))
        rethrow;
      final status =
          proxy?.upstreamStatus ??
          (error is DioException ? error.response?.statusCode : null);
      if (proxy?.redirectRefused == true)
        throw const EmbyError('WebDAV 下载跳转不安全，已拦截');
      if (status == 401)
        throw const EmbyError('WebDAV 下载认证失败（HTTP 401），请检查原账号');
      if (status == 403) throw const EmbyError('WebDAV 服务器拒绝下载（HTTP 403）');
      if (status == 404) throw const EmbyError('WebDAV 文件不存在（HTTP 404）');
      if (status != null && status >= 400)
        throw EmbyError('WebDAV 下载失败（HTTP $status）');
      if (error is FormatException)
        throw const EmbyError('WebDAV 下载响应不完整或不是视频');
      throw const EmbyError('WebDAV 下载中断，请点击重试继续');
    } finally {
      transport?.close(force: true);
      await proxy?.close();
      provider.dispose();
    }
  }

  String _owner(EmbyAccount a) => embyDownloadOwner(a);

  Future<bool> enqueueEmby(EmbyAccount a, EmbyItem item) async {
    await init();
    return addTasks([createEmbyDownloadTask(a,item)]) > 0;
  }

  Future<int> enqueueEmbyBatch(EmbyAccount account,List<EmbyItem> items) async {
    await init();
    final byId={for(final item in items)if(item.type=='Episode'&&item.id.isNotEmpty)item.id:item};
    return addTasks(byId.values.map((item)=>createEmbyDownloadTask(account,item)));
  }

  Future<EmbyAccount?> _embyAccount(DownloadTask task) async {
    final key = Uri.parse(task.url);
    if (key.scheme != 'emby' || key.pathSegments.length != 1) return null;
    final raw = await const FlutterSecureStorage().read(
      key: 'emby.accounts.v1',
    );
    final accounts = (jsonDecode(raw ?? '[]') as List).whereType<Map>().map(
      EmbyAccount.fromJson,
    );
    return accounts.where((x) => _owner(x) == key.host).firstOrNull;
  }

  // Only after a user explicitly confirms the exact origin displayed in the
  // failed task. Reuse the playback route store (per Emby server).
  Future<bool> rememberEmbyDownloadOrigin(DownloadTask task, Uri origin) async {
    if (task.status != DownloadStatus.failed ||
        !tasks.contains(task) ||
        pendingDownloadOrigin(task.failure) != origin ||
        !task.url.startsWith('emby://'))
      return false;
    final account = await _embyAccount(task);
    if (account == null) return false;
    final history = EmbyHistory(await SharedPreferences.getInstance(), account);
    return history.authorize(origin, () async => RouteConsent.remember);
  }

  Future<String> _downloadEmby(_DownloadRun run) async {
    final t = run.task;
    final key = Uri.parse(t.url);
    final a = await _embyAccount(t);
    if (a == null) throw const EmbyError('请重新登录原 Emby 账号');
    final prefs = await SharedPreferences.getInstance();
    final history = EmbyHistory(prefs, a);
    final client = EmbyClient(a.server, a.device);
    final http = HttpClient()..autoUncompress = false;
    unawaited(
      run.token.whenCancel.then((_) {
        http.close(force: true);
      }),
    );
    final path = _paths.join((await _downloadDirectory()).path, t.filename);
    final part = File(t.partialPath ?? '$path.part');
    try {
      _throwIfCancelled(run.token);
      if (t.filePath != null &&
          await File(t.filePath!).exists() &&
          t.progress.value.fraction == 1.0)
        return t.filePath!;
      t.partialPath = part.path;
      await part.parent.create(recursive: true);
      _store([t]);
      final existing = await part.exists() ? await part.length() : 0;
      var n = existing;
      if (run.restart || existing <= 0 || t.partialCompleteLength != existing) {
        final validator = DownloadTask.strongValidator(t.downloadValidator);
        final start = run.restart ? 0 : existing;
        if (start > 0 && validator == null) {
          throw const EmbyError(
            '${downloadRestartRequiredPrefix}缺少文件校验标识，已保留部分文件',
          );
        }
        await _permitBytes(1, run.token);
        _throwIfCancelled(run.token);
        final res = await client.downloadResponse(
          http,
          a,
          key.pathSegments.single,
          resumeAt: start,
          validator: validator,
          approveExternalOrigin: (origin) async {
            await prefs.reload();
            return history.approved.contains(origin.origin);
          },
        );
        final total = start + res.contentLength;
        _throwIfCancelled(run.token);
        final output = await part.open(
          mode: start > 0 ? FileMode.append : FileMode.write,
        );
        n = start;
        try {
          if (start == 0) {
            t.downloadValidator = DownloadTask.strongValidator(
              res.headers.value('etag'),
            );
            t.partialCompleteLength = null;
            if (_keys[t.id] case final key?) {
              await AppStorage.downloadTasksBox.put(key, t.toJson());
            }
          }
          run.report(n, total, n / total);
          await for (final chunk in res.timeout(const Duration(seconds: 30))) {
            _throwIfCancelled(run.token);
            if (n + chunk.length > total) throw const EmbyError('下载响应长度异常');
            await _permitBytes(chunk.length, run.token);
            _throwIfCancelled(run.token);
            await output.writeFrom(chunk);
            n += chunk.length;
            run.report(n, total, n / total);
          }
        } finally {
          await output.close();
        }
        if (n != total) throw const EmbyError('下载不完整');
        t.partialCompleteLength = total;
        t.progress.value = (bytes: n, total: total, fraction: 1);
        if (_keys[t.id] case final key?) {
          await AppStorage.downloadTasksBox.put(key, t.toJson());
        }
      }
      final info = await probe(part.path);
      final verifier = Job();
      unawaited(
        run.token.whenCancel.then((_) {
          verifier.stopEncoding();
        }),
      );
      await verifier.verify(part.path, info);
      _throwIfCancelled(run.token);
      if (!(info['streams'] as List).any((s) => s['codec_type'] == 'video'))
        throw const EmbyError('未找到视频轨');
      _throwIfCancelled(run.token);
      final target =
          '$path.${await container(part.path) == 'mov' ? 'mp4' : 'mkv'}';
      if (await File(target).exists()) throw const EmbyError('目标已存在，未覆盖');
      await part.rename(target);
      t.progress.value = (bytes: n, total: n, fraction: 1.0);
      t.filePath = target;
      t.partialPath = null;
      t.partialCompleteLength = null;
      return target;
    } finally {
      client.close();
      http.close(force: true);
      // Pause, network failure or app shutdown leaves partial bytes intact.
      // Explicit task deletion removes partialPath; restart requires consent.
    }
  }

  int addTasks(Iterable<DownloadTask> newTasks) {
    if (_closed) return 0;
    final added = <DownloadTask>[];
    for (final task in newTasks) {
      if (_keys.containsKey(task.id)) continue;
      _keys[task.id] = _nextKey++;
      _items.add(task);
      if (task.status == DownloadStatus.waiting) _waiting.add(task);
      added.add(task);
    }
    _store(added);
    _processQueue();
    return added.length;
  }

  void pause([DownloadTask? selected]) {
    if (_closed || (selected != null && !tasks.contains(selected))) return;
    final changed = <DownloadTask>[];
    for (final task in selected == null ? tasks : [selected]) {
      if (task.status != DownloadStatus.downloading &&
          task.status != DownloadStatus.waiting) {
        continue;
      }
      _waiting.remove(task);
      if (identical(_active?.task, task)) _active!.token.cancel();
      task.status = DownloadStatus.paused;
      changed.add(task);
    }
    _store(changed);
  }

  /// The user has explicitly accepted spending data to restart this file.
  /// Never delete the partial until a valid full response is ready to write.
  void restartDownload(DownloadTask task) {
    if (_closed ||
        !tasks.contains(task) ||
        _cancelling.contains(task) ||
        task.status != DownloadStatus.failed ||
        !(task.failure?.startsWith(downloadRestartRequiredPrefix) ?? false))
      return;
    _restartApproved.add(task.id);
    resume(task);
  }

  void resume([DownloadTask? selected]) {
    if (_closed || (selected != null && !tasks.contains(selected))) return;
    final changed = <DownloadTask>[];
    for (final task in selected == null ? tasks : [selected]) {
      if (_cancelling.contains(task) ||
          (task.status != DownloadStatus.paused &&
          task.status != DownloadStatus.failed)) {
        continue;
      }
      task.status = DownloadStatus.waiting;
      _waiting.add(task);
      changed.add(task);
    }
    _store(changed);
    _processQueue();
  }

  Future<void>? _fileCleanup;

  void deleteWhere(
    bool Function(DownloadTask) matches, {
    bool deleteFiles = true,
  }) {
    _removeMatching(matches, deleteFiles: deleteFiles);
  }

  Future<void>? _removeMatching(
    bool Function(DownloadTask) matches, {
    required bool deleteFiles,
  }) {
    if (_closed) return null;
    final keys = <int>[];
    _items.removeWhere((task) {
      if (!matches(task) || (deleteFiles && _cancelling.contains(task))) return false;
      keys.add(_keys.remove(task.id)!);
      _waiting.remove(task);
      _restartApproved.remove(task.id);
      final run = _active;
      if (run != null && identical(run.task, task)) {
        run.deleteFiles = deleteFiles;
        run.token.cancel();
      } else {
        if (deleteFiles) {
          _fileCleanup =
              _fileCleanup?.then((_) async {
                await _deleteTaskFiles(task);
              }) ??
              _deleteTaskFiles(task).then<void>((_) {});
        }
        task.dispose();
      }
      return true;
    });
    if (keys.isEmpty) return null;
    final write = AppStorage.downloadTasksBox.deleteAll(keys);
    _publish(write);
    return write;
  }

  Future<({int deleted, int failed})> deleteCompletedTasks(
    Iterable<DownloadTask> selected,
  ) async {
    // Exact task identities, not a broad predicate or a second live selection.
    final chosen = selected.toSet();
    final operation = (_fileCleanup ?? Future<void>.value()).then((_) async {
      var deleted = 0, failed = 0;
      for (final task in chosen) {
        if (_closed ||
            !_items.contains(task) ||
            task.status != DownloadStatus.completed) {
          failed++;
          continue;
        }
        // Old records can point at the same path. Never remove media still
        // referenced by an unselected record (including an HLS directory).
        final paths = _taskFileEntities(
          task,
        ).map((e) => _paths.normalize(e.absolute.path)).toList();
        final shared = _items.any(
          (other) =>
              !identical(other, task) &&
              (!chosen.contains(other) ||
                  other.status != DownloadStatus.completed) &&
              _taskFileEntities(other).any((e) {
                final path = _paths.normalize(e.absolute.path);
                return paths.any(
                  (p) =>
                      path == p ||
                      _paths.isWithin(p, path) ||
                      _paths.isWithin(path, p),
                );
              }),
        );
        if (shared || !await _deleteTaskFiles(task)) {
          failed++;
          continue;
        }
        await _removeMatching(
          (other) => identical(other, task),
          deleteFiles: false,
        );
        deleted++;
      }
      await AppStorage.downloadTasksBox.flush();
      return (deleted: deleted, failed: failed);
    });
    // Serialize against normal cache cleanup and any next download. Report
    // errors to the caller without poisoning subsequent cleanup operations.
    _fileCleanup = operation.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        Log.e('Download', '批量删除未完成', error, stack);
      },
    );
    return operation;
  }

  /// Explicit cancellation discards only incomplete downloads, never finished
  /// files. Freeze the whole selection before the active request can finish.
  Future<({int deleted, int failed, int skipped})> cancelIncompleteTasks(
    Iterable<DownloadTask> selected,
  ) async {
    final requested = selected.toSet();
    final chosen = requested
        .where(
          (task) =>
              !_closed &&
              _items.contains(task) &&
              task.status != DownloadStatus.completed &&
              !_cancelling.contains(task),
        )
        .toSet();
    var skipped = requested.length - chosen.length;
    _cancelling.addAll(chosen);
    final activeRun = _active;
    final running = activeRun != null && chosen.contains(activeRun.task)
        ? _running
        : null;
    try {
      // Remove all queued selected tasks synchronously before cancelling the
      // running request, so another selected task cannot start on completion.
      for (final task in chosen) {
        _waiting.remove(task);
        _restartApproved.remove(task.id);
        pause(task);
      }
      if (running != null) {
        activeRun!.token.cancel();
        await running;
      }
      // Wait for an interrupted writer to close BEFORE joining the file
      // cleanup chain. The next download may itself wait for this chain.
      final operation = (_fileCleanup ?? Future<void>.value()).then((_) async {
        var deleted = 0, failed = 0;
        for (final task in chosen) {
          if (_closed ||
              !_items.contains(task) ||
              task.status == DownloadStatus.completed) {
            skipped++;
            continue;
          }
          final paths = _taskFileEntities(
            task,
          ).map((e) => _paths.normalize(e.absolute.path)).toList();
          final shared = _items.any(
            (other) =>
                !identical(other, task) &&
                (!chosen.contains(other) ||
                    other.status == DownloadStatus.completed) &&
                _taskFileEntities(other).any((e) {
                  final path = _paths.normalize(e.absolute.path);
                  return paths.any(
                    (p) =>
                        path == p ||
                        _paths.isWithin(p, path) ||
                        _paths.isWithin(path, p),
                  );
                }),
          );
          if (shared || !await _deleteTaskFiles(task)) {
            failed++;
            continue;
          }
          await _removeMatching(
            (other) => identical(other, task),
            deleteFiles: false,
          );
          deleted++;
        }
        await AppStorage.downloadTasksBox.flush();
        return (deleted: deleted, failed: failed, skipped: skipped);
      });
      _fileCleanup = operation.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          Log.e('Download', '批量取消未完成', error, stack);
        },
      );
      return await operation;
    } finally {
      _cancelling.removeAll(chosen);
    }
  }

  List<FileSystemEntity> _taskFileEntities(DownloadTask task) {
    final filePath = task.filePath;
    final sidecar = task.danmakuPath;
    return [
      if (sidecar != null) File(sidecar),
      if (task.partialPath != null) File(task.partialPath!),
      if (filePath != null)
        if (task.kind == DownloadTaskKind.hls &&
            _isHlsCache(File(filePath).parent))
          File(filePath).parent
        else
          File(filePath),
    ];
  }

  Future<bool> _deleteTaskFiles(DownloadTask task) async {
    var success = true;
    for (final entity in _taskFileEntities(task)) {
      try {
        await entity.delete(recursive: entity is Directory);
      } on PathNotFoundException {
        continue;
      } on FileSystemException catch (e) {
        success = false;
        Log.w('Download', '删除缓存失败', e);
      }
    }
    return success;
  }

  void _processQueue() {
    if (_closed || _active != null || _waiting.isEmpty) return;
    final task = _waiting.first;
    _waiting.remove(task);
    _running = _downloadFile(task);
  }

  Future<Directory> _downloadDirectory() async {
    if (Instances.isDesktopPlatform) {
      return Instances.desktopDataDirectory('downloads');
    }
    return getApplicationDocumentsDirectory();
  }

  Future<Directory> sharedImportDirectory() async =>
      Directory(_paths.join((await _downloadDirectory()).path, 'offline_received')).create(recursive: true);

  Future<bool> importVerifiedSharedFile({required String path, required String stableId, required String title, String? episode, int? season, String? groupIdentity}) async {
    await init();
    final root = await sharedImportDirectory();
    final file = File(path);
    if (!await file.exists() || stableId.isEmpty) return false;
    final canonical = await file.resolveSymbolicLinks();
    final base = await root.resolveSymbolicLinks();
    if (!_paths.isWithin(base, canonical)) return false;
    final size = await File(canonical).length();
    if (size <= 0) return false;
    final id = sha256.convert(utf8.encode(stableId)).toString();
    if (_keys.containsKey('shared-import:$id')) return true;
    final n=episode==null ? null : RegExp(r'^第\s*(\d{1,4})\s*集$').firstMatch(episode);
    final number=n==null ? null : int.tryParse(n.group(1)!);
    final validSeason=season!=null&&season>=0&&season<=999 ? season : null;
    final group=groupIdentity!=null&&RegExp(r'^[a-f0-9]{64}$').hasMatch(groupIdentity)
        ? 'shared-group:$groupIdentity' : null;
    return addTasks([DownloadTask(id: 'shared-import:$id', url: 'shared-import://$id',
      filename: _paths.basename(canonical), title: title,
      subtitle: validSeason!=null&&number!=null ? '季 $validSeason · 集 $number' : episode,
      episodeIndex: number, episodeNumber: number, seasonNumber: validSeason,
      groupKey: group, filePath: canonical,
      status: DownloadStatus.completed, completedAt: DateTime.now(),
      progress: (bytes: size, total: size, fraction: 1.0))]) == 1;
  }

  Future<String> _resolveDownloadFilePath(DownloadTask task) async {
    if (task.filePath case final saved?) {
      if (await File(saved).exists()) return saved;
    }
    return _paths.join((await _downloadDirectory()).path, task.filename);
  }

  bool _isHlsCache(Directory dir) =>
      dir.path.endsWith('.hls') || _paths.basename(dir.parent.path) == '.hls';

  Future<Directory> _hlsDirectory(DownloadTask task) async {
    if (task.filePath case final path?) {
      final dir = File(path).parent;
      if (_isHlsCache(dir)) return dir;
    }
    final root = await _downloadDirectory();
    final cache = await Directory(_paths.join(root.path, '.hls'))
        .create(recursive: true);
    return cache.createTemp('episode-');
  }

  Future<void> _downloadFile(DownloadTask task) async {
    // Hold the slot through permission, cancellation, remux and final cleanup.
    final run = _active = _DownloadRun(
      task,
      restart: _restartApproved.remove(task.id),
    );
    final cancelToken = run.token;
    task.failure = null;
    task.status = DownloadStatus.downloading;
    _store([task]);
    Timer? sample;
    try {
      if (Platform.isAndroid && !await _foreground.start()) {
        task.failure = 'Android 未允许后台下载服务，请回到下载页重试';
        pause();
        return;
      }
      var last = task.progress.value.bytes;
      var ticks = 0;
      sample = Timer.periodic(const Duration(seconds: 1), (_) {
        if (run.deleteFiles != null || run.token.isCancelled) return;
        final progress = run.latest ?? task.progress.value;
        task.progress.value = progress;
        task.bytesPerSecond.value = max(0, progress.bytes - last).toDouble();
        last = progress.bytes;
        task.playbackWaiting.value = _bandwidth.policy.hold;
        if (++ticks % 3 == 0) _store([task]);
        if (Platform.isAndroid) unawaited(_foreground.update(bytes: progress.bytes,
          total: progress.total, activeCount: _waiting.length + 1,
          bytesPerSecond: task.bytesPerSecond.value, playbackWaiting: _bandwidth.policy.hold));
      });
      await _fileCleanup;
      _throwIfCancelled(cancelToken);
      final filePath = task.url.startsWith("emby://")
          ? await _downloadEmby(run)
          : _isWebDavTask(task)
          ? await _downloadWebDav(run)
          : task.kind == DownloadTaskKind.hls
          ? await _downloadHls(run)
          : await _downloadDirectFile(run);

      _throwIfCancelled(cancelToken);
      await _completeDownload(task, filePath, cancelToken);
    } catch (error) {
      if (task.status == DownloadStatus.downloading &&
          !_closed &&
          run.deleteFiles == null) {
        task.failure = error is EmbyError
            ? error.message
            : '下载失败，请检查网络、文件和存储空间';
        task.status = DownloadStatus.failed;
        if (_isWebDavTask(task)) {
          // Never include source URLs, raw response bodies, headers or credentials.
          Log.w('Download', 'WebDAV download failed: ${task.failure}');
        } else if (!task.url.startsWith('emby://')) {
          Log.w('Download', 'Direct/HLS download failed: ${task.failure}');
        }
      }
    } finally {
      sample?.cancel();
      if (run.latest != null && task.progress.value.bytes < run.latest!.bytes) task.progress.value = run.latest!;
      run.token.cancel();
      task.bytesPerSecond.value = 0;
      task.playbackWaiting.value = false;
      if (task.status == DownloadStatus.downloading) {
        task.status = DownloadStatus.paused;
      }
      if (run.deleteFiles == true) await _deleteTaskFiles(task);
      if (run.deleteFiles != null) {
        task.dispose();
      } else {
        _store([task]);
      }
      try {
        if (Platform.isAndroid && _waiting.isEmpty) {
          await AppStorage.downloadTasksBox.flush();
          await _foreground.stop();
        }
      } finally {
        _active = null;
        _processQueue();
      }
    }
  }

  Future<String> _downloadDirectFile(
    _DownloadRun run, {
    String? downloadUrl,
    Dio? transport,
    bool webDav = false,
  }) async {
    final task = run.task;
    final cancelToken = run.token;
    final filePath = await _resolveDownloadFilePath(task);
    _throwIfCancelled(cancelToken);
    task.filePath = filePath;
    _store([task]);

    final file = File(filePath);
    await file.parent.create(recursive: true);
    final offset = await file.exists() ? await file.length() : 0;
    if (!run.restart && offset > 0 && task.partialCompleteLength == offset) return filePath;
    final validator = DownloadTask.strongValidator(task.downloadValidator);
    if (offset > 0 && validator == null && !run.restart) {
      throw const EmbyError('${downloadRestartRequiredPrefix}缺少文件校验标识，已保留部分文件');
    }
    final bytes = await _downloadBytes(
      downloadUrl ?? task.url,
      file,
      cancelToken,
      transport: transport,
      requireMedia: webDav,
      resumeAt: run.restart ? 0 : offset,
      validator: validator,
      onFreshRepresentation: (value) async {
        task.downloadValidator = value;
        task.partialCompleteLength = null;
        if (_keys[task.id] case final key?) {
          // The existing bytes have already been truncated. Persist the
          // representation before writing any new partial bytes.
          await AppStorage.downloadTasksBox.put(key, task.toJson());
        }
      },
      onProgress: (bytes, total) =>
          run.report(bytes, total, total > 0 ? bytes / total : 0),
    );
    task.progress.value = (bytes: bytes, total: bytes, fraction: 1);
    task.partialCompleteLength = bytes;
    if (_keys[task.id] case final key?) await AppStorage.downloadTasksBox.put(key, task.toJson());
    return filePath;
  }

  Future<int> _downloadBytes(
    String url,
    File file,
    CancelToken cancelToken, {
    required ProgressCallback onProgress,
    int resumeAt = 0,
    HlsByteRange? range,
    Dio? transport,
    bool requireMedia = false,
    String? validator,
    Future<void> Function(String?)? onFreshRepresentation,
  }) async {
    var start = range?.offset ?? resumeAt;
    final end = range == null ? null : start + range.length;
    Future<Response<ResponseBody>> request() =>
        (transport ?? client).get<ResponseBody>(
          url,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.stream,
            receiveDataWhenStatusError: false,
            headers: {
              'Accept-Encoding': 'identity',
              if (start > 0 && validator != null) 'If-Range': validator,
              if (start > 0 || end != null)
                'Range': 'bytes=$start-${end == null ? '' : end - 1}',
            },
          ),
        );
    Response<ResponseBody> response;
    await _permitBytes(1, cancelToken);
    _throwIfCancelled(cancelToken);
    try {
      response = await request();
    } on DioException catch (e) {
      if (resumeAt == 0 || e.response?.statusCode != 416) rethrow;
      if (onFreshRepresentation != null)
        throw const EmbyError(
          '${downloadRestartRequiredPrefix}服务器拒绝续传区间，已保留部分文件',
        );
      start = 0;
      response = await request();
    }
    if (onFreshRepresentation != null &&
        start > 0 &&
        (response.statusCode != 206 ||
            DownloadTask.strongValidator(response.headers.value('etag')) !=
                validator)) {
      // Stop at response headers; do not consume a full replacement body or
      // truncate the existing partial unless the user accepts a restart.
      await response.data!.stream.listen(null).cancel();
      throw const EmbyError(
        '${downloadRestartRequiredPrefix}服务器不支持安全续传或文件已变化，已保留部分文件',
      );
    }
    final stream = response.data!.stream;
    if (requireMedia) {
      final type = (response.headers.value('content-type') ?? '').toLowerCase();
      if (type.startsWith('text/') ||
          type.contains('json') ||
          type.contains('xml')) {
        await stream.listen(null).cancel();
        throw const FormatException('WebDAV metadata instead of media');
      }
    }
    final encoding = response.headers.value('content-encoding');
    final identity = encoding == null || encoding == 'identity';
    var skip = 0, bytes = 0;
    int? total = range?.length;
    if (response.statusCode == 206) {
      final match = _contentRange.firstMatch(
        response.headers.value('content-range') ?? '',
      );
      final size = int.tryParse(match?[3] ?? '');
      final stop = (int.tryParse(match?[2] ?? '') ?? -1) + 1;
      if (!identity ||
          match == null ||
          int.parse(match[1]!) != start ||
          stop <= start ||
          stop != (end ?? size) ||
          size != null && stop > size) {
        await stream.listen(null).cancel();
        if (onFreshRepresentation != null && start > 0)
          throw const EmbyError(
            '${downloadRestartRequiredPrefix}续传区间无效，已保留部分文件',
          );
        throw const FormatException('续传响应区间与本地文件不匹配');
      }
      if (range == null) {
        bytes = start;
        total = size;
      }
    } else if (response.statusCode == 200) {
      skip = range?.offset ?? 0;
      if (identity) {
        total ??= int.tryParse(response.headers.value('content-length') ?? '');
      }
    } else {
      await stream.listen(null).cancel();
      throw HttpException('下载响应状态 ${response.statusCode}');
    }
    _throwIfCancelled(cancelToken);
    final output = await file.open(
      mode: bytes == 0 ? FileMode.write : FileMode.append,
    );
    final crop = range != null && response.statusCode == 200;
    try {
      if (bytes == 0 && onFreshRepresentation != null) {
        await onFreshRepresentation(
          DownloadTask.strongValidator(response.headers.value('etag')),
        );
        _throwIfCancelled(cancelToken);
      }
      onProgress(bytes, total ?? 0);
      await for (final chunk in stream) {
        _throwIfCancelled(cancelToken);
        final from = min(skip, chunk.length);
        skip -= from;
        if (from == chunk.length) continue;
        final count = crop
            ? min(chunk.length - from, range.length - bytes)
            : chunk.length;
        if (total != null && bytes + count > total) {
          throw const FormatException('下载内容超出响应区间');
        }
        await _permitBytes(count, cancelToken);
        _throwIfCancelled(cancelToken);
        await output.writeFrom(chunk, from, from + count);
        bytes += count;
        onProgress(bytes, total ?? 0);
        if (crop && bytes == range.length) break;
      }
    } finally {
      await output.close();
    }
    if ((total != null && bytes != total) || (requireMedia && bytes == 0))
      throw const FormatException('下载内容不完整');
    return bytes;
  }

  Future<String> _downloadHls(_DownloadRun run) async {
    final task = run.task;
    final cancelToken = run.token;
    final resuming = task.filePath != null;
    final cacheDir = await _hlsDirectory(task);
    final manifestPath = _paths.join(cacheDir.path, 'index.m3u8');
    task.filePath = manifestPath;
    _throwIfCancelled(cancelToken);
    _store([task]);
    if (resuming) await cacheDir.create(recursive: true);
    if (resuming) {
      for (final name in ['video.mp4', 'video.ts']) {
        final video = File(_paths.join(cacheDir.path, name));
        final stat = await video.stat();
        if (stat.type == FileSystemEntityType.file && stat.size > 0) {
          task.filePath = video.path;
          task.progress.value = (
            bytes: stat.size,
            total: stat.size,
            fraction: 1,
          );
          return video.path;
        }
      }
    }

    final plan = await _loadHlsPlan(task.url, cacheDir, cancelToken);
    final total = await _cacheMediaPlaylist(run, plan.assets, cacheDir);
    _throwIfCancelled(cancelToken);
    await File(manifestPath).writeAsString(plan.localContent);
    final video = await remuxHls(
      cacheDir,
      plan,
      () => _throwIfCancelled(cancelToken),
    );
    _throwIfCancelled(cancelToken);
    task.filePath = video ?? manifestPath;
    final length = video == null ? total : await File(video).length();
    task.progress.value = (bytes: length, total: length, fraction: 1);
    return task.filePath!;
  }

  Future<HlsDownloadPlan> _loadHlsPlan(
    String url,
    Directory dir,
    CancelToken cancelToken,
  ) async {
    var playlistUrl = Uri.parse(url);
    final seen = <Uri>{};
    while (seen.add(playlistUrl)) {
      final response = await client.get<String>(
        playlistUrl.toString(),
        cancelToken: cancelToken,
        options: Options(responseType: ResponseType.plain),
      );
      final content = response.data!;
      if (!content.trimLeft().startsWith('#EXTM3U')) {
        throw const FormatException('无效的 HLS 清单');
      }
      if (!HlsPlaylist.masterTag.hasMatch(content)) {
        // Numbered fragments are reusable only for this exact playlist and base URI.
        final stamp = File(_paths.join(dir.path, '.playlist'));
        final digest = sha256
            .convert(utf8.encode('${response.realUri}\n$content'))
            .toString();
        if (!await stamp.exists() || await stamp.readAsString() != digest) {
          await for (final entry in dir.list(followLinks: false)) {
            final name = _paths.basename(entry.path);
            if (entry is File &&
                (name.startsWith('segment_') ||
                    name.startsWith('map_') ||
                    name.startsWith('key_'))) {
              await entry.delete();
            }
          }
          await stamp.writeAsString(digest);
        }
        return planHlsDownload(response.realUri, content);
      }
      final next = HlsPlaylist.highestVariant(content, response.realUri)?.uri;
      if (next == null) throw const FormatException('HLS 主清单没有可下载的线路');
      playlistUrl = next;
    }
    throw const FormatException('HLS 清单循环引用');
  }

  Future<int> _cacheMediaPlaylist(
    _DownloadRun run,
    Iterable<HlsAsset> assets,
    Directory cacheDir,
  ) async {
    final token = run.token;
    final pending = assets.iterator;
    final totalUnits = assets.length;
    var bytes = 0;
    var units = 0.0;

    Future<void> worker() async {
      try {
        while (!token.isCancelled && pending.moveNext()) {
          var previousCount = 0;
          var previousFraction = 0.0;
          void progress(int count, int total) {
            bytes += count - previousCount;
            previousCount = count;
            final fraction = total > 0 ? count / total : 0.0;
            units += fraction - previousFraction;
            previousFraction = fraction;
            run.report(bytes, 0, (units / totalUnits).clamp(0.0, 1.0));
          }

          final count = await _downloadHlsAsset(
            pending.current,
            cacheDir,
            token,
            onProgress: progress,
          );
          bytes += count - previousCount;
          units += 1 - previousFraction;
          run.report(bytes, 0, (units / totalUnits).clamp(0.0, 1.0));
        }
      } catch (error) {
        token.cancel(error);
        rethrow;
      }
    }

    await Future.wait([for (var i = 0; i < min(4, totalUnits); i++) worker()]);
    _throwIfCancelled(token);
    return bytes;
  }

  Future<int> _downloadHlsAsset(
    HlsAsset asset,
    Directory cacheDir,
    CancelToken cancelToken, {
    required void Function(int received, int total) onProgress,
  }) async {
    final target = File(_paths.join(cacheDir.path, asset.localName));
    final partial = File('${target.path}.part');
    final range = asset.byteRange;
    final stat = await target.stat();
    if (stat.type == FileSystemEntityType.file &&
        stat.size > 0 &&
        (range == null || stat.size == range.length)) {
      return stat.size;
    }

    final length = await _downloadBytes(
      asset.url,
      partial,
      cancelToken,
      range: range,
      onProgress: onProgress,
    );

    _throwIfCancelled(cancelToken);
    await partial.rename(target.path);

    return length;
  }

  Future<void> _completeDownload(
    DownloadTask task,
    String filePath,
    CancelToken token,
  ) async {
    // The original download already lives in application documents.
    // Never duplicate it into the public gallery automatically.
    _throwIfCancelled(token);
    if (task.bgmId != null && task.episodeNumber != null) {
      try {
        final danmuList = await danmakuRepository.fetch(
          subjectId: task.bgmId!,
          episodeNumber: task.episodeNumber!,
          title: task.title,
          abortTrigger: token.whenCancel.then((_) {}),
        );
        _throwIfCancelled(token);
        if (danmuList.isNotEmpty) {
          final path = '${filePath}_danmaku.json';
          await File(path).writeAsString(jsonEncode(danmuList));
          task.danmakuPath = path;
        }
      } catch (e) {
        Log.w('Download', 'Danmaku fetch failed', e);
      }
    }

    _throwIfCancelled(token);
    task.completedAt = DateTime.now();
    task.status = DownloadStatus.completed;
    Log.i('Download', 'Completed ${task.title}');

    if (!_closed) onCompleted?.call(task);
  }

  String _sanitizePathPart(String value) {
    final sanitized = value
        .replaceAll(_illegalPathCharsRe, '_')
        .replaceAll(_whitespaceRe, ' ')
        .trim();
    if (sanitized.isEmpty) return 'download';
    return sanitized.length > 80 ? sanitized.substring(0, 80) : sanitized;
  }

  Future<void> _permitBytes(int bytes, CancelToken token) async {
    if (!await _bandwidth.permit(bytes, isCancelled: () => token.isCancelled)) {
      if (!token.isCancelled) token.cancel();
      _throwIfCancelled(token);
    }
  }

  void _throwIfCancelled(CancelToken token) {
    if (token.isCancelled) throw token.cancelError!;
  }
}

class _DownloadRun {
  _DownloadRun(this.task, {required this.restart});
  final bool restart;
  final DownloadTask task;
  final token = CancelToken();
  bool? deleteFiles;

  DownloadProgress? latest;
  DateTime? _lastReport;
  void report(int bytes, int total, double fraction) {
    if (token.isCancelled) return;
    latest = (bytes: bytes, total: total, fraction: fraction);
    final now = DateTime.now();
    if (_lastReport == null || now.difference(_lastReport!) >= const Duration(milliseconds: 200) || fraction >= 1) {
      _lastReport = now;
      task.progress.value = latest!;
    }
  }
}

class _DownloadTasksNotifier extends ValueNotifier<List<DownloadTask>> {
  _DownloadTasksNotifier(super.value);

  void changed() => notifyListeners();
}
