import 'package:baka/emby/emby_client.dart';
import 'package:baka/models/download_task.dart';
import 'package:baka/pages/download/download_page.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeDownloadService extends DownloadService {
  final rows = ValueNotifier<List<DownloadTask>>([]);
  int initCalls = 0;
  bool failFirst = false;
  int restarts = 0;
  final pauses = <String>[], resumes = <String>[];
  @override
  void pause([DownloadTask? selected]) {
    if (selected != null) {
      pauses.add(selected.id);
      selected.status = DownloadStatus.paused;
      rows.value = List.of(rows.value);
    }
  }

  @override
  void resume([DownloadTask? selected]) {
    if (selected != null) {
      resumes.add(selected.id);
      selected.status = DownloadStatus.waiting;
      rows.value = List.of(rows.value);
    }
  }

  @override
  List<DownloadTask> get tasks => rows.value;
  @override
  ValueNotifier<List<DownloadTask>> get tasksListenable => rows;
  @override
  Future<void> init() async {
    initCalls++;
    if (failFirst && initCalls == 1) throw StateError('fixture');
  }

  final deletedBatches = <Set<String>>[];
  @override
  Future<({int deleted, int failed})> deleteCompletedTasks(
    Iterable<DownloadTask> selected,
  ) async {
    final ids = selected.map((t) => t.id).toSet();
    deletedBatches.add(ids);
    rows.value = rows.value.where((t) => !ids.contains(t.id)).toList();
    return (deleted: ids.length, failed: 0);
  }

  @override
  void restartDownload(DownloadTask task) => restarts++;

  @override
  Future<void> dispose() async {
    rows.dispose();
    await super.dispose();
  }
}

DownloadTask _row(
  String id,
  String group,
  String subtitle, {
  DownloadStatus status = DownloadStatus.completed,
}) => DownloadTask(
  id: id,
  url: 'https://download.test/$id',
  filename: '$id.mp4',
  title: '同名电影',
  subtitle: subtitle,
  groupKey: group,
  status: status,
  failure: status == DownloadStatus.failed
      ? '${downloadRestartRequiredPrefix}测试旧文件'
      : null,
);

void main() {
  testWidgets(
    'completed bulk deletion select all, clear, cancellation and exact confirmation',
    (tester) async {
      final service = _FakeDownloadService();
      downloads = service;
      final one = _row('one', 'a', '第一集');
      final two = _row('two', 'a', '第二集');
      one.progress.value = (
        bytes: 4 * 1024 * 1024,
        total: 4 * 1024 * 1024,
        fraction: 1.0,
      );
      two.progress.value = (
        bytes: 8 * 1024 * 1024,
        total: 8 * 1024 * 1024,
        fraction: 1.0,
      );
      final paused = _row('partial', 'b', '未完成', status: DownloadStatus.paused);
      service.rows.value = [one, two, paused];
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const MaterialApp(home: DownloadManagerPage()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('批量删除'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('select-partial')), findsNothing);
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项 · 仅删除已下载原片'), findsOneWidget);
      await tester.tap(find.text('取消全选'));
      await tester.pumpAndSettle();
      expect(find.text('已选 0 项 · 仅删除已下载原片'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '删除所选'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除所选'));
      await tester.pumpAndSettle();
      expect(find.textContaining('共 2 个已下载视频，约 12.0 MB'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(service.deletedBatches, isEmpty);
      await tester.tap(find.text('删除所选'));
      await tester.pumpAndSettle();
      // A newly finished download during the dialog is not part of the confirmation.
      service.rows.value = [...service.rows.value, _row('new', 'c', '新完成')];
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除'));
      await tester.pumpAndSettle();
      expect(service.deletedBatches.single, {'one', 'two'});
      expect(service.rows.value.map((t) => t.id), ['partial', 'new']);
      expect(find.text('已删除 2 项'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await service.dispose();
    },
  );

  testWidgets(
    'selected task management never silently restarts or deletes files',
    (tester) async {
      final service = _FakeDownloadService();
      downloads = service;
      service.rows.value = [
        _row('active', 'a', '正在下载', status: DownloadStatus.waiting),
        _row('paused', 'b', '已暂停', status: DownloadStatus.paused),
        _row('costly', 'c', '需要确认', status: DownloadStatus.failed),
        _row('completed', 'd', '原片已完成'),
      ];
      await tester.pumpWidget(const MaterialApp(home: DownloadManagerPage()));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(PopupMenuButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('选择任务'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('select-completed')), findsNothing);
      await tester.tap(find.text('全选任务'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('暂停所选'));
      await tester.pumpAndSettle();
      expect(service.pauses, ['active']);
      await tester.tap(find.text('继续所选'));
      await tester.pumpAndSettle();
      expect(service.resumes, ['active', 'paused']);
      expect(service.restarts, 0);
      expect(service.rows.value.map((t) => t.id), contains('completed'));
      expect(
        service.rows.value.singleWhere((t) => t.id == 'costly').status,
        DownloadStatus.failed,
      );
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('select-costly')), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await service.dispose();
    },
  );

  testWidgets('download page shows load failure and recovers via retry', (
    tester,
  ) async {
    final service = downloads = _FakeDownloadService()..failFirst = true;
    await tester.pumpWidget(const MaterialApp(home: DownloadManagerPage()));
    await tester.pumpAndSettle();
    expect(find.text('无法读取下载记录，原文件未删除'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('暂时没有任何下载'), findsOneWidget);
    expect((service as _FakeDownloadService).initCalls, 2);
    await tester.pumpWidget(const SizedBox());
    await service.dispose();
  });

  testWidgets('same-title source groups remain separate when opening a group', (
    tester,
  ) async {
    final service = _FakeDownloadService();
    downloads = service;
    service.rows.value = [
      _row('one', 'source-a', '线路A'),
      _row('two', 'source-b', '线路B'),
    ];
    await tester.pumpWidget(const MaterialApp(home: DownloadManagerPage()));
    await tester.pumpAndSettle();
    expect(find.text('同名电影'), findsNWidgets(2));
    await tester.tap(find.byKey(const ValueKey('source-a')));
    await tester.pumpAndSettle();
    expect(find.text('线路A'), findsOneWidget);
    expect(find.text('线路B'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await service.dispose();
  });

  testWidgets(
    'costly restart requires explicit confirmation on the download card',
    (tester) async {
      final service = _FakeDownloadService();
      downloads = service;
      service.rows.value = [
        _row('bad', 'source-a', '无法续传', status: DownloadStatus.failed),
      ];
      await tester.pumpWidget(const MaterialApp(home: DownloadManagerPage()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('无法续传'));
      await tester.pumpAndSettle();
      expect(find.text('确认重新下载？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(service.restarts, 0);
      await tester.tap(find.text('无法续传'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新下载'));
      await tester.pumpAndSettle();
      expect(service.restarts, 1);
      await tester.pumpWidget(const SizedBox());
      await service.dispose();
    },
  );
}
