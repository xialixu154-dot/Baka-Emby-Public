import 'dart:io';

import 'package:baka/pages/media_library/media_library_page.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'deleting a numeric storage row preserves unrelated rows on disk',
    () async {
      final root = Directory.systemTemp.createTempSync('media-source-disk-');
      Hive.init(root.path);
      const keep = StorageConfig(
        name: '保留来源',
        type: StorageProviderType.local,
        path: '/fixture/media',
      );
      try {
        final box = await openStorageConfigs();
        await box.put('filmSelectedSource', 0);
        await box.put(0, keep.toJson());
        await box.put(1, keep.toJson());
        await box.put(2, {'type': 'bad', 'name': '损坏来源'});
        await box.delete(0);
        await box.close();
        final reopened = await openStorageConfigs();
        expect(reopened.keys.toSet(), {'filmSelectedSource', 1, 2});
        expect(reopened.get(1), keep.toJson());
        expect(reopened.get(2), {'type': 'bad', 'name': '损坏来源'});
        expect(reopened.get('filmSelectedSource'), 0);
        await reopened.close();
      } finally {
        root.deleteSync(recursive: true);
      }
    },
  );

  testWidgets('metadata-only storage box shows source empty state', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('media-source-ui-');
    Hive.init(root.path);
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    late Box<dynamic> box;
    await tester.runAsync(() async {
      box = await openStorageConfigs();
      await box.put('filmSelectedSource', -1);
    });
    await tester.pumpWidget(const MaterialApp(home: MediaLibraryPage()));
    for (var i = 0; i < 100 && find.text('还没有添加存储源').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('还没有添加存储源'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(box.get('filmSelectedSource'), -1);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => box.close());
  });

  testWidgets(
    'mixed storage rows only render valid configurations; deletion preserves metadata and malformed rows',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('media-source-ui-');
      Hive.init(root.path);
      addTearDown(() {
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      late Box<dynamic> box;
      const first = StorageConfig(
        name: '删除目标',
        type: StorageProviderType.webdav,
        path: 'https://fixture.invalid/dav',
      );
      const keep = StorageConfig(
        name: '保留来源',
        type: StorageProviderType.local,
        path: '/fixture/media',
      );
      await tester.runAsync(() async {
        box = await openStorageConfigs();
        await box.put('filmSelectedSource', 0);
        await box.put(0, first.toJson());
        await box.put(1, keep.toJson());
        await box.put(2, {'type': 'bad', 'name': '损坏来源'});
      });
      await tester.pumpWidget(const MaterialApp(home: MediaLibraryPage()));
      for (var i = 0; i < 100 && find.text('删除目标').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('删除目标'), findsOneWidget);
      expect(find.text('保留来源'), findsOneWidget);
      expect(find.text('损坏来源'), findsNothing);
      expect(tester.takeException(), isNull);
      final target = find.ancestor(
        of: find.text('删除目标'),
        matching: find.byType(ListTile),
      );
      await tester.tap(
        find.descendant(
          of: target,
          matching: find.byType(PopupMenuButton<String>),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('删除')));
      await tester.pumpAndSettle();
      expect(find.text('删除存储源'), findsOneWidget);
      await tester.runAsync(() => tester.tap(find.text('删除')));
      for (var i = 0; i < 100 && box.containsKey(0); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();
      expect(find.text('删除目标'), findsNothing);
      expect(find.text('保留来源'), findsOneWidget);
      expect(box.containsKey(0), isFalse);
      expect(box.get(1), keep.toJson());
      expect(box.get(2), {'type': 'bad', 'name': '损坏来源'});
      expect(box.get('filmSelectedSource'), 0);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
