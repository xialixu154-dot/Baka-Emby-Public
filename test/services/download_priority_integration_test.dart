import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/core/app_storage.dart';
import 'package:baka/models/download_task.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:baka/services/download/download_bandwidth_governor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('real download waits while playback buffers then downloads once', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final root = await Directory.systemTemp.createTemp('baka-priority-');
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await Hive.openBox<dynamic>(AppStorage.downloadTasksBoxName, bytes: Uint8List(0));
    addTearDown(Hive.close);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((req) async {
      requests++;
      req.response.headers.set('etag', '"fixture"');
      req.response.contentLength = 4;
      req.response.add([1,2,3,4]);
      await req.response.close();
    });
    final governor = DownloadBandwidthGovernor();
    addTearDown(governor.dispose);
    final player = Object();
    governor.update(player, active: true, loadingOrStalled: true, position: Duration.zero, buffered: Duration.zero, duration: const Duration(minutes: 2));
    final service = DownloadService(bandwidth: governor);
    addTearDown(service.dispose);
    await service.init();
    final task = DownloadTask(id: 'fixture', url: 'http://127.0.0.1:${server.port}/sample.mp4',
      filename: 'sample-priority.mp4', title: 'fixture',
      filePath: '${root.path}/sample.mp4');
    service.addTasks([task]);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(requests, 0);
    governor.remove(player);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (task.status != DownloadStatus.completed && task.status != DownloadStatus.failed &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(task.status, DownloadStatus.completed, reason: task.failure);
    expect(requests, 1);
    expect(await File(task.filePath!).readAsBytes(), [1,2,3,4]);
    final dir = await service.sharedImportDirectory();
    final received = await File('${dir.path}/received.mp4').writeAsBytes([5,6]);
    expect(await service.importVerifiedSharedFile(path: received.path,
      stableId: 'example', title: 'received', episode: '第 4 集', season: 2, groupIdentity: List.filled(64,'a').join()), true);
    final imported=service.tasks.where((t)=>t.title=='received').single;
    expect(imported.status, DownloadStatus.completed);
    expect(imported.seasonNumber,2);
    expect(imported.episodeNumber,4);
    expect(imported.collectionKey,'shared-group:'+List.filled(64,'a').join());
    expect(await service.importVerifiedSharedFile(path: task.filePath!,
      stableId: 'outside', title: 'outside'), false);
  });
}
