import 'dart:convert';
import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_page.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _BatchClient extends EmbyClient {
  _BatchClient(super.server, super.device);
  static final requests = <String>[];
  static bool longSeason = false;
  @override
  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async => [
    EmbyItem({'Id': 'series', 'Type': 'Series', 'Name': '测试剧集'}),
  ];
  @override
  Future<EmbyItem> itemDetails(EmbyAccount account, EmbyItem item) async =>
      EmbyItem({...item.raw, 'Overview': '测试简介', 'ProductionYear': 2024});
  @override
  Future<List<EmbyItem>> library(
    EmbyAccount account, {
    String? parent,
    int start = 0,
  }) async {
    requests.add('$parent:$start');
    if (parent == 'series')
      return [
        EmbyItem({
          'Id': 's1',
          'Type': 'Season',
          'Name': '第一季',
          'IndexNumber': 1,
          'SeriesId': 'series',
        }),
        EmbyItem({
          'Id': 's2',
          'Type': 'Season',
          'Name': '第二季',
          'IndexNumber': 2,
          'SeriesId': 'series',
        }),
      ];
    if (parent == 's1' || parent == 's2')
      return [
        for (final n
            in (longSeason
                ? List.generate(start == 0 ? 50 : 11, (i) => start + i + 1)
                : [1, 2]))
          EmbyItem({
            'Id': '$parent-e$n',
            'Type': 'Episode',
            'Name': '第$n集示例',
            'SeriesId': 'series',
            'ParentIndexNumber': parent == 's1' ? 1 : 2,
            'IndexNumber': n,
          }),
      ];
    return [];
  }
}

class _BatchDownloads extends DownloadService {
  final batches = <List<String>>[];
  @override
  Future<int> enqueueEmbyBatch(
    EmbyAccount account,
    List<EmbyItem> items,
  ) async {
    batches.add(items.map((i) => i.id).toList());
    return items.length;
  }
}

void main() {
  testWidgets(
    'episode sheet automatically continues beyond 50 with no manual load control',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([
          EmbyAccount(
            Uri.parse('https://fixture.test'),
            'uid',
            'name',
            'token',
            'device',
          ).toJson(),
        ]),
      });
      _BatchClient.longSeason = true;
      _BatchClient.requests.clear();
      addTearDown(() => _BatchClient.longSeason = false);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmbyPage(inHome: true, clientFactory: _BatchClient.new),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试剧集').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('选集'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第一季'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(_BatchClient.requests, ['series:0', 's1:0', 's1:50']);
      await tester.scrollUntilVisible(
        find.text('第 51 集 · 第51集示例'),
        400,
        scrollable: find.byType(Scrollable).last,
        maxScrolls: 40,
      );
      await tester.pumpAndSettle();
      expect(_BatchClient.requests, ['series:0', 's1:0', 's1:50']);
      expect(find.text('加载更多'), findsNothing);
    },
  );

  testWidgets(
    'Emby batch selects only loaded authorized episodes and preserves season checks',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([
          EmbyAccount(
            Uri.parse('https://fixture.test'),
            'uid',
            'name',
            'token',
            'device',
          ).toJson(),
        ]),
      });
      final service = _BatchDownloads();
      downloads = service;
      addTearDown(service.dispose);
      _BatchClient.requests.clear();
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmbyPage(inHome: true, clientFactory: _BatchClient.new),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试剧集').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('批量下载'));
      await tester.pumpAndSettle();
      expect(_BatchClient.requests, ['series:0']);
      await tester.tap(find.text('第一季'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选已加载'));
      await tester.pumpAndSettle();
      expect(service.batches, isEmpty);
      expect(find.text('已选 2 集 · 仅已加载条目'), findsOneWidget);
      await tester.tap(find.widgetWithIcon(IconButton, Icons.arrow_back).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('第二季'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CheckboxListTile).first);
      await tester.pumpAndSettle();
      expect(service.batches, isEmpty);
      await tester.tap(find.text('加入下载（3）'));
      await tester.pumpAndSettle();
      expect(service.batches, [
        ['s1-e1', 's1-e2', 's2-e1'],
      ]);
      expect(_BatchClient.requests, ['series:0', 's1:0', 'series:0', 's2:0']);
    },
  );
}
