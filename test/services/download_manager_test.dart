import 'dart:async';
import 'dart:io';

import 'package:baka/core/app_storage.dart';
import 'package:baka/emby/emby_client.dart';
import 'package:baka/instance.dart';
import 'package:baka/models/bgm.dart';
import 'package:baka/models/download_task.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:crypto/crypto.dart';

import 'dart:convert';

import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/services/source/source_repository.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import '../support/ts_prefix_fixtures.dart';

class _EpisodeSource extends Fake implements SourceAdapterService {
  final lines = <int?>[];

  @override
  Future<String?> resolveEpisodeUrl(PlaybackRequest request, int index) async {
    lines.add(request.lineIndex);
    return null;
  }
}

Future<void> _waitDownload(DownloadTask task, DownloadStatus expected) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (task.status != expected && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(task.status, expected, reason: task.failure);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'cancel incomplete stops real active request, prevents queue restart, deletes partials and preserves completed media',
    () async {
      final root = await Directory.systemTemp.createTemp('baka-cancel-bulk-');
      addTearDown(() => root.delete(recursive: true));
      await Hive.openBox<dynamic>(
        AppStorage.downloadTasksBoxName,
        bytes: Uint8List(0),
      );
      addTearDown(Hive.close);
      final service = DownloadService();
      addTearDown(service.dispose);
      await service.init();
      final received = Completer<void>();
      final requested = <String>[];
      service.client.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) async {
            requested.add(options.uri.path);
            if (!received.isCompleted) received.complete();
            await options.cancelToken!.whenCancel;
            handler.reject(
              DioException(
                requestOptions: options,
                type: DioExceptionType.cancel,
              ),
            );
          },
        ),
      );
      Future<DownloadTask> row(String id, DownloadStatus status) async {
        final file = await File('${root.path}/$id.mp4').writeAsBytes([1, 2, 3]);
        return DownloadTask(
          id: id,
          title: id,
          filename: '$id.mp4',
          url: 'https://download.test/$id',
          status: status,
          filePath: file.path,
          downloadValidator: '"fixture"',
        );
      }

      final active = await row('active', DownloadStatus.waiting);
      final queued = await row('queued', DownloadStatus.waiting);
      final paused = await row('paused', DownloadStatus.paused);
      final failed = await row('failed', DownloadStatus.failed);
      final done = await row('done', DownloadStatus.completed);
      service.addTasks([active, queued, paused, failed, done]);
      await received.future.timeout(const Duration(seconds: 5));
      expect(active.status, DownloadStatus.downloading);
      expect(queued.status, DownloadStatus.waiting);
      final cancel = service.cancelIncompleteTasks([
        active,
        queued,
        paused,
        failed,
        done,
      ]);
      // Concurrent resume cannot resurrect a confirmed cancellation.
      service.resume();
      final result = await cancel.timeout(const Duration(seconds: 5));
      expect(result, (deleted: 4, failed: 0, skipped: 1));
      expect(requested, ['/active']);
      for (final task in [active, queued, paused, failed]) {
        expect(await File(task.filePath!).exists(), isFalse);
      }
      expect(await File(done.filePath!).readAsBytes(), [1, 2, 3]);
      expect(service.tasks.map((t) => t.id), ['done']);
      expect(AppStorage.downloadTasksBox.values.map((r) => r['id']), ['done']);
    },
  );

  test(
    'bulk deletion removes only confirmed completed files and preserves failed and unselected records',
    () async {
      final root = await Directory.systemTemp.createTemp('baka-bulk-delete-');
      addTearDown(() => root.delete(recursive: true));
      await Hive.openBox<dynamic>(
        AppStorage.downloadTasksBoxName,
        bytes: Uint8List(0),
      );
      addTearDown(Hive.close);
      final service = DownloadService();
      addTearDown(service.dispose);
      await service.init();
      Future<DownloadTask> row(
        String id,
        DownloadStatus status, {
        String? path,
      }) async {
        final file =
            path ??
            (await File('${root.path}/$id.mp4').writeAsBytes([1, 2, 3])).path;
        return DownloadTask(
          id: id,
          title: id,
          filename: '$id.mp4',
          url: 'https://download.test/$id',
          status: status,
          filePath: file,
        );
      }

      final one = await row('one', DownloadStatus.completed);
      final two = await row('two', DownloadStatus.completed);
      final partial = await row('partial', DownloadStatus.paused);
      final kept = await row('kept', DownloadStatus.completed);
      final shared = await row(
        'shared',
        DownloadStatus.completed,
        path: kept.filePath,
      );
      final notFile = await Directory('${root.path}/not-file.mp4').create();
      final failed = await row(
        'failed',
        DownloadStatus.completed,
        path: notFile.path,
      );
      service.addTasks([one, two, partial, kept, shared, failed]);
      final result = await service.deleteCompletedTasks([
        one,
        two,
        shared,
        failed,
        partial,
      ]);
      expect(result, (deleted: 2, failed: 3));
      expect(await File(one.filePath!).exists(), isFalse);
      expect(await File(two.filePath!).exists(), isFalse);
      expect(await File(partial.filePath!).exists(), isTrue);
      expect(await File(kept.filePath!).exists(), isTrue);
      expect(await notFile.exists(), isTrue);
      expect(service.tasks.map((t) => t.id).toSet(), {
        'partial',
        'kept',
        'shared',
        'failed',
      });
      expect(AppStorage.downloadTasksBox.values.map((r) => r['id']).toSet(), {
        'partial',
        'kept',
        'shared',
        'failed',
      });
    },
  );

  test('WebDAV downloads recover previous 401 tasks and use authenticated byte ranges after restart', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final root = await Directory.systemTemp.createTemp('baka-dav-download-');
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final dir = Instances.isDesktopPlatform
        ? await Instances.desktopDataDirectory('downloads')
        : root;
    await Hive.openBox<dynamic>(
      AppStorage.downloadTasksBoxName,
      bytes: Uint8List(0),
    );
    final configs = await Hive.openBox<dynamic>(
      'storage_configs',
      bytes: Uint8List(0),
    );
    addTearDown(Hive.close);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    var requests = 0;
    var authFailures = 0;
    final ranges = <String?>[];
    final ifRanges = <String?>[];
    final expectedAuth =
        'Basic ${base64Encode(utf8.encode('fixture-user:fixture-pass'))}';
    server.listen((req) async {
      requests++;
      if (req.headers.value('authorization') != expectedAuth) {
        authFailures++;
        req.response.statusCode = 401;
      } else {
        final range = req.headers.value('range');
        ranges.add(range);
        ifRanges.add(req.headers.value('if-range'));
        req.response.headers.set('content-type', 'video/mp4');
        final changed = req.uri.path.endsWith('changed.mkv');
        req.response.headers.set('etag', changed ? '"new"' : '"same"');
        if (range == 'bytes=2-' && !changed) {
          req.response.statusCode = 206;
          req.response.headers.set('content-range', 'bytes 2-3/4');
          req.response.contentLength = 2;
          req.response.add([3, 4]);
        } else {
          req.response.contentLength = 4;
          req.response.add([1, 2, 3, 4]);
        }
      }
      await req.response.close();
    });
    final config = StorageConfig(
      name: 'fixture',
      type: StorageProviderType.webdav,
      path: '$origin/dav',
      username: 'fixture-user',
      password: 'fixture-pass',
    );
    await configs.put(0, config.toJson());
    final provider = WebDavStorageProvider(config);
    final scope = provider.routeScope;
    provider.dispose();
    final service = DownloadService();
    addTearDown(service.dispose);
    await service.init();
    final first = DownloadTask(
      id: '_local_0_1',
      url: '$origin/dav/legacy.mkv',
      filename: 'legacy.mkv',
      title: 'legacy',
      status: DownloadStatus.failed,
    );
    final partial = File('${dir.path}/legacy.mkv');
    await partial.parent.create(recursive: true);
    await partial.writeAsBytes([1, 2]);
    first.filePath = partial.path;
    service.addTasks([first]);
    final second = DownloadTask(
      id: 'webdav-new',
      url: '$origin/dav/new.mkv',
      filename: 'new.mkv',
      title: 'new',
      webDavScope: scope,
      downloadValidator: '"same"',
      status: DownloadStatus.paused,
    );
    final secondPartial = File(dir.path + '/new.mkv');
    await secondPartial.writeAsBytes([1, 2]);
    second.filePath = secondPartial.path;
    service.addTasks([second]);
    expect(jsonEncode(second.toJson()), isNot(contains('fixture-pass')));
    expect(DownloadTask.fromJson(second.toJson()).webDavScope, scope);
    service.resume(first);
    await _waitDownload(first, DownloadStatus.failed);
    expect(first.failure, startsWith(downloadRestartRequiredPrefix));
    expect(requests, 0);
    expect(await partial.readAsBytes(), [1, 2]);
    service.restartDownload(first);
    service.resume(second);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while ((first.status != DownloadStatus.completed ||
            second.status != DownloadStatus.completed) &&
        DateTime.now().isBefore(deadline) &&
        first.status != DownloadStatus.failed &&
        second.status != DownloadStatus.failed) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(first.status, DownloadStatus.completed, reason: first.failure);
    expect(second.status, DownloadStatus.completed, reason: second.failure);
    expect(await partial.readAsBytes(), [1, 2, 3, 4]);
    expect(await File(second.filePath!).readAsBytes(), [1, 2, 3, 4]);
    expect(authFailures, 0);
    expect(requests, 2);
    expect(ranges, [null, 'bytes=2-']);
    expect(ifRanges, [null, '"same"']);

    final third = DownloadTask(
      id: 'webdav-changed',
      url: '$origin/dav/changed.mkv',
      filename: 'changed.mkv',
      title: 'changed',
      webDavScope: scope,
      downloadValidator: '"old"',
      status: DownloadStatus.paused,
    );
    final thirdPartial = await File(dir.path + '/changed.mkv')
        .writeAsBytes([8, 9]);
    third.filePath = thirdPartial.path;
    service.addTasks([third]);
    service.resume(third);
    await _waitDownload(third, DownloadStatus.failed);
    expect(third.failure, startsWith(downloadRestartRequiredPrefix));
    expect(await thirdPartial.readAsBytes(), [8, 9]);
    expect(requests, 3);
    expect(ranges.last, 'bytes=2-');
    expect(ifRanges.last, '"old"');

    final other = PlaybackRequest(
      source: '_local',
      metadata: {
        'id': 0,
        'historyRouteScope': scope,
        'seriesId': sha256.convert(utf8.encode('show A')).toString(),
      },
    );
    final another = PlaybackRequest(
      source: '_local',
      metadata: {
        'id': 0,
        'historyRouteScope': scope,
        'seriesId': sha256.convert(utf8.encode('show B')).toString(),
      },
    );
    expect(other.downloadTaskPrefix, isNot(another.downloadTaskPrefix));
  });

  test('direct downloads and HLS byte ranges write the requested bytes', () async {
    final root = await Directory.systemTemp.createTemp('baka-resume-');
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final dir = Instances.isDesktopPlatform
        ? await Instances.desktopDataDirectory('downloads')
        : root;
    expect(dir.absolute.path.startsWith(root.absolute.path), isTrue);
    await Hive.openBox<dynamic>(
      AppStorage.downloadTasksBoxName,
      bytes: Uint8List(0),
    );
    addTearDown(Hive.close);
    final service = DownloadService();
    addTearDown(service.dispose);
    await service.init();
    final ranges = <String, List<String?>>{};
    final segment = contentPrefixBytes.sublist(0, 188 * 3);
    service.client.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final name = options.uri.pathSegments.last;
          if (name == 'playlist.m3u8') {
            handler.resolve(
              Response<String>(
                requestOptions: options,
                statusCode: 200,
                data:
                    '#EXTM3U\n#EXTINF:1,\n#EXT-X-BYTERANGE:${segment.length}@3\nasset.ts\n'
                    '#EXTINF:1,\n#EXT-X-BYTERANGE:2\nasset.ts\n'
                    '#EXTINF:1,\n#EXT-X-BYTERANGE:${segment.length}@3\nasset.ts\n#EXT-X-ENDLIST\n',
              ),
            );
            return;
          }
          final requests = ranges.putIfAbsent(name, () => [])
            ..add(options.headers['Range'] as String?);
          final code = switch (name) {
            'ignored' || 'asset.ts' => 200,
            'retry' => requests.length == 1 ? 416 : 200,
            'unsatisfied' => 416,
            _ => 206,
          };
          final bytes = name == 'asset.ts'
              ? [0, 1, 2, ...segment, 5, 6]
              : code == 206
              ? [3, 4]
              : [5, 6, 7];
          final headers = {
            'content-length': ['${bytes.length}'],
            if (code == 206)
              'content-range': [
                name == 'wrong' ? 'bytes 1-2/3' : 'bytes 2-3/4',
              ],
            'etag': ['"same"'],
          };
          if (requests.length > 2) {
            handler.reject(DioException(requestOptions: options));
            return;
          }
          final response = Response<ResponseBody>(
            requestOptions: options,
            statusCode: code,
            headers: Headers.fromMap(headers),
            data: ResponseBody.fromBytes(bytes, code, headers: headers),
          );
          if (code == 416) {
            handler.reject(
              DioException.badResponse(
                statusCode: code,
                requestOptions: options,
                response: response,
              ),
            );
          } else {
            handler.resolve(response);
          }
        },
      ),
    );
    for (final name in [
      'partial',
      'ignored',
      'retry',
      'wrong',
      'unsatisfied',
      'playlist.m3u8',
    ]) {
      final file = File('${dir.path}/$name.mp4');
      if (name != 'playlist.m3u8') await file.writeAsBytes([1, 2]);
      final task = DownloadTask(
        id: name,
        url: 'https://download.test/$name',
        filename: '$name.mp4',
        title: name,
        downloadValidator: '"same"',
      );
      final finished = Completer<DownloadStatus>();
      task.statusNotifier.addListener(() {
        if (task.status == DownloadStatus.completed ||
            task.status == DownloadStatus.failed) {
          finished.complete(task.status);
        }
      });
      service.addTasks([task]);
      final failed = [
        'wrong',
        'unsatisfied',
        'ignored',
        'retry',
      ].contains(name);
      expect(
        await finished.future,
        failed ? DownloadStatus.failed : DownloadStatus.completed,
        reason: name,
      );
      if (name == 'playlist.m3u8') {
        expect(await File(task.filePath!).readAsBytes(), [
          ...segment,
          5,
          6,
          ...segment,
        ]);
        expect(
          ranges['asset.ts'],
          unorderedEquals([
            'bytes=3-${2 + segment.length}',
            'bytes=${3 + segment.length}-${4 + segment.length}',
          ]),
        );
        continue;
      }
      expect(await file.readAsBytes(), switch (name) {
        'partial' => [1, 2, 3, 4],
        _ => [1, 2],
      }, reason: name);
      expect(ranges[name], ['bytes=2-']);
      if (!failed) expect(task.toJson()['totalBytes'], await file.length());
    }
  });
  test(
    'HLS retries reuse matching fragments and replace changed playlists',
    () async {
      final root = await Directory.systemTemp.createTemp('baka-hls-retry-');
      addTearDown(() => root.delete(recursive: true));
      final cache = await Directory('${root.path}/series.hls').create();
      final manifest = File('${cache.path}/index.m3u8');
      await Hive.openBox<dynamic>(
        AppStorage.downloadTasksBoxName,
        bytes: Uint8List(0),
      );
      addTearDown(Hive.close);
      final service = DownloadService();
      addTearDown(service.dispose);
      await service.init();
      var segment = 'a.aac';
      final fetched = <String>[];
      service.client.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            final name = options.uri.pathSegments.last;
            if (name == 'playlist.m3u8') {
              handler.resolve(
                Response<String>(
                  requestOptions: options,
                  statusCode: 200,
                  data: '#EXTM3U\n#EXTINF:1,\n$segment\n#EXT-X-ENDLIST\n',
                ),
              );
            } else {
              fetched.add(name);
              handler.resolve(
                Response<ResponseBody>(
                  requestOptions: options,
                  statusCode: 200,
                  data: ResponseBody.fromBytes(name.codeUnits, 200),
                ),
              );
            }
          },
        ),
      );
      for (segment in ['a.aac', 'a.aac', 'b.aac']) {
        final finished = Completer<void>();
        service.onCompleted = (_) => finished.complete();
        final task = DownloadTask(
          id: 'show',
          title: 'show',
          filename: 'show.m3u8',
          url: 'https://download.test/playlist.m3u8',
          filePath: manifest.path,
        );
        service.addTasks([task]);
        await finished.future;
        expect(File(task.filePath!).absolute.uri, manifest.absolute.uri);
        expect(
          await File('${cache.path}/segment_00000.aac').readAsBytes(),
          segment.codeUnits,
        );
        service.deleteWhere((_) => true, deleteFiles: false);
      }
      expect(fetched, ['a.aac', 'b.aac']);
    },
  );

  test('batch resolution uses the line selected when submitted', () async {
    await Hive.openBox<dynamic>(
      AppStorage.downloadTasksBoxName,
      bytes: Uint8List(0),
    );
    addTearDown(Hive.close);
    final service = DownloadService();
    addTearDown(service.dispose);
    final source = _EpisodeSource();
    final request = PlaybackRequest(
      source: 'test',
      lineIndex: 1,
      episodes: const [
        PlaybackEpisode(title: '1', lines: ['a', 'b']),
        PlaybackEpisode(title: '2', lines: ['c', 'd']),
      ],
    );
    final info = Completer<BgmInfo>();
    final batch = service.enqueueEpisodes(
      request,
      [0, 1],
      sources: source,
      bgmInfo: info.future,
    );
    request.lineIndex = 2;
    info.complete(const BgmInfo());
    await batch;
    expect(source.lines, [1, 1]);
  });

  test('resume after HLS merge makes zero requests, clear keeps files and delete removes sidecars', () async {
    final root = await Directory.systemTemp.createTemp('baka-merged-');
    addTearDown(() => root.delete(recursive: true));
    final cache = await Directory('${root.path}/show.hls').create();
    final video = await File('${cache.path}/video.ts').writeAsBytes([1, 2, 3]);
    final sidecar = await File('${root.path}/danmaku.json').writeAsString('[]');
    await Hive.openBox<dynamic>(
      AppStorage.downloadTasksBoxName,
      bytes: Uint8List(0),
    );
    addTearDown(Hive.close);
    final service = DownloadService();
    addTearDown(service.dispose);
    await service.init();
    var requests = 0;
    service.client.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          requests++;
          handler.reject(DioException(requestOptions: options));
        },
      ),
    );
    final task = DownloadTask(
      id: 'a',
      title: 'a',
      filename: 'a.m3u8',
      url: 'https://download.test/a.m3u8',
      filePath: '${cache.path}/index.m3u8',
      danmakuPath: sidecar.path,
      status: DownloadStatus.paused,
    );
    final finished = Completer<void>();
    service.onCompleted = (_) => finished.complete();
    service.addTasks([task]);
    service.resume(task);
    await finished.future;
    expect(requests, 0);
    expect(task.progress.value, (bytes: 3, total: 3, fraction: 1.0));
    final saved = task.toJson();
    service.deleteWhere((_) => true, deleteFiles: false);
    expect(await video.exists(), isTrue);
    expect(await sidecar.exists(), isTrue);
    service.addTasks([DownloadTask.fromJson(saved)]);
    service.deleteWhere((_) => true);
    await service.dispose();
    expect(await cache.exists(), isFalse);
    expect(await sidecar.exists(), isFalse);
  });

  test(
    'an interrupted legacy task restores its progress and episode number',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'baka-download-migration-',
      );
      addTearDown(() => root.delete(recursive: true));
      Hive.init(root.path);
      final box = await Hive.openBox<List>(AppStorage.downloadTasksBoxName);
      addTearDown(Hive.close);
      await box.put('download_tasks', [
        {
          'id': 'old',
          'url': 'https://download.test/movie',
          'filename': 'old.mp4',
          'title': 'old',
          'status': DownloadStatus.downloading.index,
          'episodeIndex': 3,
          'progress': 0.25,
          'downloadedBytes': 25,
          'totalBytes': 100,
        },
      ]);
      await box.close();
      final service = DownloadService();
      addTearDown(service.dispose);
      await service.init();
      final task = service.tasks.single;
      expect(task.progress.value, (bytes: 25, total: 100, fraction: 0.25));
      expect(task.episodeNumber, 3);
      expect(task.status, DownloadStatus.paused);
      expect(AppStorage.downloadTasksBox.keys, [0]);
      await service.dispose();
      await AppStorage.downloadTasksBox.close();
      final restored = DownloadService();
      addTearDown(restored.dispose);
      await restored.init();
      expect(restored.tasks.single.id, 'old');
      expect(restored.tasks.single.progress.value.bytes, 25);
    },
  );
  test('restore preserves valid downloads and malformed rows without key collision', () async {
    final box = await Hive.openBox<dynamic>(
      AppStorage.downloadTasksBoxName,
      bytes: Uint8List(0),
    );
    addTearDown(Hive.close);
    DownloadTask row(String id) => DownloadTask(
      id: id,
      title: 'same',
      url: 'https://download.test/a',
      filename: '$id.mp4',
      status: DownloadStatus.paused,
    );
    final a = row('one'), b = row('two');
    await box.put(13, a.toJson());
    await box.put(99, {'invalid': 1});
    await box.put(2, b.toJson());
    await box.put('unknown-legacy', 'old data');
    final service = DownloadService();
    addTearDown(service.dispose);
    await service.init();
    await service.init();
    expect(service.tasks.map((t) => t.id), unorderedEquals(['one', 'two']));
    expect(service.restoreSkippedCount, 2);
    service.addTasks([row('three')]);
    expect(box.get(99), {'invalid': 1});
    expect(box.get('unknown-legacy'), 'old data');
    expect(box.get(100)['id'], 'three');
    expect(a.collectionKey, isNot(b.collectionKey));
  });

  test('download groups use source-specific identity and legacy ambiguous items stay separate', () {
    DownloadTask row(String id, {String? group}) => DownloadTask(
      id: id,
      title: 'same',
      url: 'https://download.test/a',
      filename: '$id.mp4',
      episodeIndex: 1,
      groupKey: group,
      status: DownloadStatus.completed,
    );
    final first = row('a_1', group: 'series:source-a:1');
    final other = row('b_1', group: 'series:source-b:1');
    final same = row('c_1', group: first.collectionKey);
    expect(first.collectionKey, same.collectionKey);
    expect(first.collectionKey, isNot(other.collectionKey));
    expect(row('_local_0_1',group:'series:_local_0_:1').collectionKey,
      isNot(row('_local_0_2',group:'series:_local_0_:1').collectionKey));
    expect(
      DownloadTask.fromJson(first.toJson()).collectionKey,
      first.collectionKey,
    );
    expect(
      row('_local_0_1').collectionKey,
      isNot(row('_local_0_2').collectionKey),
    );
  });
}
