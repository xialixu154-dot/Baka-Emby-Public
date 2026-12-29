import 'dart:io';
import 'dart:async';

import 'package:baka/models/download_task.dart';
import 'package:baka/services/frame_export/local_hls.dart';

import 'package:baka/pages/download/frame_export_page.dart';
import 'package:baka/services/frame_export/export.dart';
import 'package:baka/services/frame_export/recipe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';

class _UiJob extends Job {
  final Completer<FrameExportResult> done = Completer();
  @override
  Future<FrameExportResult> export(
    DownloadTask task,
    void Function(String) update,
  ) {
    completedBackend = 'GPU';
    update('ANVIL · 插帧并编码 63%');
    return done.future;
  }
}

class _UiScanJob extends Job {
  @override
  Future<FrameScanResult> scan(
    DownloadTask task, {
    required bool gpu,
    required bool npu,
  }) async => task.id == 'a'
      ? const FrameScanResult(FrameMode.anvilCompatible, 'B 帧')
      : const FrameScanResult(FrameMode.fast, '720p 以外');
}

void main() {
  testWidgets('一键扫描后按集适配且右上角可导出日志', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      Job.channel,
      (call) async => call.method == 'list2x' ? [] : {},
    );
    addTearDown(() => messenger.setMockMethodCallHandler(Job.channel, null));
    final tasks = ValueNotifier([
      DownloadTask(
        id: 'a',
        title: '测试 A',
        url: '',
        filename: 'a.mkv',
        filePath: '/local/a.mkv',
        status: DownloadStatus.completed,
      ),
      DownloadTask(
        id: 'b',
        title: '测试 B',
        url: '',
        filename: 'b.mkv',
        filePath: '/local/b.mkv',
        status: DownloadStatus.completed,
      ),
    ]);
    addTearDown(tasks.dispose);
    for (final task in tasks.value) {
      addTearDown(task.dispose);
    }
    final modes = <FrameMode>[];
    final jobs = <_UiJob>[];
    await tester.pumpWidget(
      MaterialApp(
        home: FrameExportPage(
          tasks: tasks,
          scanFactory: _UiScanJob.new,
          jobFactory: (mode) {
            modes.add(mode);
            final job = _UiJob();
            jobs.add(job);
            return job;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('导出日志'), findsOneWidget);
    await tester.tap(find.text('一键扫描并适配'));
    await tester.pumpAndSettle();
    expect(find.textContaining('GPU 兼容候选'), findsOneWidget);
    expect(find.textContaining('CPU 快速'), findsOneWidget);
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始 2× 补帧'));
    await tester.pump();
    expect(modes, [FrameMode.anvilCompatible]);
    jobs[0].done.complete(FrameExportResult.created);
    await tester.pump();
    expect(modes, [FrameMode.anvilCompatible, FrameMode.fast]);
    jobs[1].done.complete(FrameExportResult.created);
    await tester.pumpAndSettle();
    expect(find.text('没有可补帧的已下载视频'), findsOneWidget);
  });

  test('扫描按设备和片源匹配 NPU/GPU/CPU，不重复补高帧率', () {
    final video = <String, dynamic>{
      'avg_frame_rate': '24/1',
      'r_frame_rate': '24/1',
      'width': 1920,
      'height': 1080,
      'codec_name': 'h264',
      'pix_fmt': 'yuv420p',
      'field_order': 'progressive',
      'color_space': 'bt709',
      'has_b_frames': 0,
      'start_time': '0.0',
      'sample_aspect_ratio': '1:1',
    };
    final format = {'duration': '10.0', 'start_time': '0.0'};
    expect(
      scanFrameSource(video, format, gpu: true, npu: true).mode,
      FrameMode.npu,
    );
    expect(
      scanFrameSource(video, format, gpu: true, npu: false).mode,
      FrameMode.anvil,
    );
    expect(
      scanFrameSource(
        {...video, 'has_b_frames': 2},
        format,
        gpu: true,
        npu: false,
      ).mode,
      FrameMode.anvilCompatible,
    );
    expect(
      scanFrameSource(
        {...video, 'width': 1280, 'height': 720},
        format,
        gpu: true,
        npu: true,
      ).mode,
      FrameMode.anvil,
    );
    expect(
      scanFrameSource(video, format, gpu: false, npu: false).mode,
      FrameMode.fast,
    );
    expect(
      scanFrameSource(
        {...video, 'avg_frame_rate': '60/1', 'r_frame_rate': '60/1'},
        format,
        gpu: true,
        npu: true,
      ).supported,
      isFalse,
    );
    expect(
      scanFrameSource(
        {...video, 'avg_frame_rate': '143/6', 'r_frame_rate': '143/6'},
        format,
        gpu: true,
        npu: true,
      ).mode,
      FrameMode.fast,
    );
  });
  test('已完成 m3u8 进入补帧选择，未完成不进入', () {
    final task = DownloadTask(
      id: 'x',
      url: 'https://example.invalid/index.m3u8',
      filename: 'test.m3u8',
      title: 'test',
      kind: DownloadTaskKind.hls,
      filePath: '/local/index.m3u8',
      status: DownloadStatus.completed,
    );
    addTearDown(task.dispose);
    expect(canSelectFor2x(task), isTrue);
    task.status = DownloadStatus.downloading;
    expect(canSelectFor2x(task), isFalse);
  });
  test('本地分片独立整理，原片保留，缺失/越界/联网引用均拒绝', () async {
    final root = await Directory.systemTemp.createTemp('hls-test-');
    addTearDown(() => root.delete(recursive: true));
    final stage = await Directory('${root.path}/stage').create();
    final source = File('${root.path}/segment_00000.jpg');
    await source.writeAsBytes([71, 0, 1]);
    final manifest = File('${root.path}/index.m3u8');
    const start = '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n';
    const end = '\n#EXT-X-ENDLIST\n';
    await manifest.writeAsString(start + 'segment_00000.jpg' + end);
    expect(await stageLocalHls(manifest, stage, () {}), 2);
    expect(await source.readAsBytes(), [71, 0, 1]);
    expect(await File('${stage.path}/segment_0.ts').readAsBytes(), [71, 0, 1]);
    expect(await manifest.readAsString(), contains('segment_00000.jpg'));
    for (final bad in [
      '../segment_00000.jpg',
      'segment_99999.ts',
      'https://example.invalid/a.ts',
    ]) {
      await manifest.writeAsString(start + bad + end);
      await expectLater(
        stageLocalHls(manifest, stage, () {}),
        throwsA(isA<String>()),
      );
    }
    await manifest.writeAsString(start + 'segment_00000.jpg' + end);
    await expectLater(
      stageLocalHls(manifest, stage, () => throw '已取消'),
      throwsA('已取消'),
    );
  });
  testWidgets('已完成页展示手机上的成品，点开时用实际成品 ID', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    int? played;
    messenger.setMockMethodCallHandler(Job.channel, (call) async {
      if (call.method == 'list2x') {
        return [
          {'id': 42, 'title': 'Baka-2x-样片-60fps-1234abcd.mkv', 'size': 1000},
        ];
      }
      if (call.method == 'play2x') played = call.arguments as int;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(Job.channel, null));
    await tester.pumpWidget(const MaterialApp(home: FrameResultsPage()));
    await tester.pumpAndSettle();
    expect(find.text('已完成 2× 补帧'), findsOneWidget);
    expect(find.text('样片-60fps'), findsOneWidget);
    await tester.tap(find.text('样片-60fps'));
    await tester.pumpAndSettle();
    expect(played, 42);
  });
  testWidgets('嵌入已补帧列表只展示已发布成品', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      Job.channel,
      (call) async => call.method == 'list2x'
          ? [
              {'id': 9, 'title': 'Baka-2x-电影-50fps-1234abcd.mkv', 'size': 12},
            ]
          : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(Job.channel, null));
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: FrameResultsPage(embedded: true))),
    );
    await tester.pumpAndSettle();
    expect(find.text('已补帧成品 · 原片保留'), findsOneWidget);
    expect(find.text('电影-50fps'), findsOneWidget);
  });
  test('非常规固定帧率只有实际时间轴一致才允许补帧', () {
    expect(unusualFixedDoubledRate('143/6', '143/6'), '143/3');
    final points = List.generate(
      200,
      (i) => (i * 6 / 143 * 1000).round() / 1000,
    );
    expect(fixedTimeline(points, '143/3'), isTrue);
    points[12] += .01;
    expect(fixedTimeline(points, '143/3'), isFalse);
    expect(unusualFixedDoubledRate('143/6', '24/1'), isNull);
    expect(frameFailureReason('分片合并', 'Non-monotonous DTS'), '分片合并：时间戳不连续');
    expect(
      frameFailureReason('完整性解码检查', 'Invalid data found'),
      '完整性解码检查：解码错误或缓存数据损坏',
    );
  });
  test('已补帧来源识别、明确集数、阶段进度', () {
    final task = DownloadTask(
      id: 'episode7',
      url: '',
      filename: '7.mkv',
      title: '样片',
      subtitle: 'DM84 · 7',
    );
    addTearDown(task.dispose);
    expect(episodeLabel(task), '第 7 集');
    expect(
      completedSourceIds([
        {'id': 'abc', 'sourceId': 'episode7'},
      ]),
      {'episode7'},
    );
    expect(
      completedSourceIds(
        [
          {
            'id': 5,
            'title': 'Baka-2x-样片 · DM84 · 7 · GPU-48fps-12345678.mkv',
            'legacy': true,
          },
        ],
        [task],
      ),
      {'episode7'},
    );
    expect(stageProgress('ANVIL · 插帧并编码 63%'), .63);
    expect(stageProgress('校验轨道…'), isNull);
  });
  testWidgets('逐集进度、封面和成功后退出待补帧列表', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      Job.channel,
      (call) async => call.method == 'list2x'
          ? [
              {'sourceId': 'done'},
            ]
          : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(Job.channel, null));
    DownloadTask task(String id, int episode) => DownloadTask(
      id: id,
      title: '测试 $episode',
      url: '',
      filename: '$id.mkv',
      episodeNumber: episode,
      filePath: '/local/$id.mkv',
      status: DownloadStatus.completed,
    );
    final tasks = ValueNotifier([
      task('done', 5),
      task('six', 6),
      task('seven', 7),
    ]);
    addTearDown(() {
      for (final item in tasks.value) {
        item.dispose();
      }
      tasks.dispose();
    });
    final jobs = <_UiJob>[];
    await tester.pumpWidget(
      MaterialApp(
        home: FrameExportPage(
          tasks: tasks,
          jobFactory: (_) {
            final job = _UiJob();
            jobs.add(job);
            return job;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('测试 5'), findsNothing);
    expect(find.byType(FrameCover), findsNWidgets(2));
    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    await tester.tap(find.text('开始 2× 补帧'));
    await tester.pump();
    expect(find.text('测试 6 · 第 6 集'), findsOneWidget);
    expect(find.text('ANVIL · 插帧并编码 63%'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      .63,
    );
    jobs[0].done.complete(FrameExportResult.created);
    await tester.pump();
    expect(find.text('测试 6'), findsNothing);
    expect(find.text('测试 7 · 第 7 集'), findsOneWidget);
    jobs[1].done.complete(FrameExportResult.created);
    await tester.pumpAndSettle();
    expect(find.text('没有可补帧的已下载视频'), findsOneWidget);
    expect(tasks.value.length, 3);
  });
  testWidgets('成品默认在应用内，只有显式按钮才导入相册', (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var exports = 0;
    messenger.setMockMethodCallHandler(Job.channel, (call) async {
      if (call.method == 'list2x')
        return [
          {
            'id': 'private-id',
            'sourceId': 'ep7',
            'title': '样片',
            'episode': '第 7 集',
            'fps': '48fps',
            'backend': 'GPU',
            'path': '/local/video.mkv',
            'size': 100,
          },
        ];
      if (call.method == 'exportGallery2x') {
        expect(call.arguments, 'private-id');
        exports++;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(Job.channel, null));
    await tester.pumpWidget(const MaterialApp(home: FrameResultsPage()));
    await tester.pumpAndSettle();
    expect(find.textContaining('第 7 集'), findsOneWidget);
    expect(find.byType(FrameCover), findsOneWidget);
    expect(exports, 0);
    await tester.tap(find.text('导入相册'));
    await tester.pumpAndSettle();
    expect(exports, 1);
  });
  test('快速与精细模式保持真实运动补偿及轨道映射', () {
    final fast = interpolate(
      'in.mkv',
      'out.mkv',
      1,
      '48/1',
      mode: FrameMode.fast,
    );
    final quality = interpolate(
      'in.mkv',
      'out.mkv',
      1,
      '48/1',
      mode: FrameMode.quality,
    );
    expect(fast, contains('copy'));
    expect(fast, contains('libx264'));
    expect(fast.join(' '), contains('mi_mode=mci:mc_mode=obmc:me_mode=bilat'));
    expect(
      quality.join(' '),
      contains('mi_mode=mci:mc_mode=aobmc:me_mode=bidir'),
    );
    final hw = interpolate(
      'in.mkv',
      'out.mkv',
      1,
      '60000/1001',
      mode: FrameMode.hardware,
      hardware: const HardwareEncoder('c2.qti.avc.encoder', 'nv12', 10000000),
    );
    expect(
      hw,
      containsAll([
        'h264_mediacodec',
        'c2.qti.avc.encoder',
        'nv12',
        '10000000',
        'copy',
      ]),
    );
    expect(hw, isNot(contains('libx264')));
    expect(hw, isNot(contains('-crf')));
    expect(hw.join(' '), contains('fps=60000/1001:mi_mode=mci'));
  });
  test('本地 2× 保留 NTSC 分数，已达高帧率就跳过', () {
    expect(doubledRate('24/1', '24/1'), '48/1');
    expect(doubledRate('30/1', '30/1'), '60/1');
    expect(doubledRate('24000/1001', '24000/1001'), '48000/1001');
    expect(doubledRate('30000/1001', '30000/1001'), '60000/1001');
    expect(doubledRate('24/1', '30/1'), isNull);
    expect(doubledRate('25/1', '25/1'), '50/1');
    expect(doubledRate('24998/1000', '25/1'), '50/1');
    expect(doubledRate('15/1', '15/1'), '30/1');
    expect(doubledRate('20/1', '20/1'), '40/1');
    expect(doubledRate('40/1', '40/1'), '80/1');
    expect(doubledRate('40000/1001', '40000/1001'), '80000/1001');
    expect(doubledRate('25/1', '30/1'), isNull);
    expect(frameRateText('24000/1001'), '23.976');
    expect(frameRateText('40/1'), '40');
    expect(frameRateText('0/0'), '未知');
    for (final value in ['48000/1001', '48/1', '50/1', '60/1']) {
      expect(alreadySmooth(value), isTrue);
      expect(doubledRate(value, value), isNull);
    }
    expect(alreadySmooth('0/0'), isFalse);
    expect(matchesRate('60/1', '60000/1001'), isFalse);
    expect(matchesRate('60000/1001', '60000/1001'), isTrue);
  });
  test('滑选经过的集数都被选中，反向滑动可按同一规则取消', () {
    final s = FrameSelection();
    const order = ['1', '2', '3', '4'];
    s.toggle('4');
    s.begin(order, 0);
    s.move(order, 2);
    s.finish();
    expect(s.ids, {'1', '2', '3', '4'});
    s.begin(order, 3);
    s.move(order, 1);
    s.finish();
    expect(s.ids, {'1'});
  });
  test('截短 MKV 即使成功退出也不标完成', () {
    expect(completeDecode('out_time_us=458333\nprogress=end', 1), isFalse);
    expect(completeDecode('out_time_us=1000000\nprogress=end', 1), isTrue);
    expect(
      completeDecode('out_time_us=1000000\nprogress=continue', 1),
      isFalse,
    );
  });
  test('拒绝伪装为视频的 HLS 和登录页', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final f = File('${dir.path}/x.mp4');
    for (final bad in ['#EXTM3U\n#EXTINF:2', '<html>login</html>']) {
      await f.writeAsString(bad);
      await expectLater(container(f.path), throwsA(isA<String>()));
    }
  });
}
