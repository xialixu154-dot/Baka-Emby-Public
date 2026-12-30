import 'dart:io';

import 'package:baka/core/app_storage.dart';
import 'package:baka/pages/media_library/webdav_catalog_page.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_catalog_store.dart';
import 'package:baka/storage/webdav_history.dart';
import 'package:baka/storage/webdav_playback_request.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

const fixtureConfig = StorageConfig(
  name: 'Fixture server',
  type: StorageProviderType.webdav,
  path: 'https://fixture.test/dav',
  username: 'fixture-account',
  password: 'fixture-secret',
);

WebDavTitle fixtureTitle() =>
    WebDavTitle('series:https://fixture.test/dav/星际', '星际故事', true)
      ..episodes.addAll(const [
        WebDavEpisode('S01E01.mkv', 'https://fixture.test/dav/one.mkv', 1, 1),
        WebDavEpisode('S02E03.mkv', 'https://fixture.test/dav/two.mkv', 2, 3),
      ]);

class HistoryFixtureDav extends WebDavStorageProvider {
  HistoryFixtureDav() : super(fixtureConfig);
  int reads = 0;
  @override
  Future<StorageDirectory> listDirectory(String path) async {
    reads++;
    return StorageDirectory([], hasOtherFiles: false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'durable scoped histories contain no media paths or credentials',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'baka-history-data',
      );
      Hive.init(directory.path);
      final historyBox = await Hive.openBox<List>(
        AppStorage.playHistoryBoxName,
      );
      final provider = HistoryFixtureDav();
      final title = fixtureTitle();
      final scope = provider.routeScope;
      final other = webDavHistoryId('other server account');
      const store = WebDavHistoryStore();
      try {
        await historyBox.put('history', [
          {'source': 'bgm', 'title': 'existing'},
        ]);
        await store.recordSearch(scope, '片名');
        await store.recordSearch(scope, '另一个');
        await store.recordSearch(scope, '片名');
        await store.recordSearch(scope, 'https://fixture.test/token');
        await store.recordSearch(other, 'other query');
        final request = createWebDavPlaybackRequest(
          provider,
          title,
          title.episodes.first,
        )!;
        await store.recordWatch(
          request,
          Duration.zero,
          const Duration(minutes: 10),
        );
        expect(store.watches(scope), isEmpty);
        request.select(1);
        await store.recordWatch(
          request,
          const Duration(minutes: 3),
          const Duration(minutes: 10),
        );
        expect(store.watches(scope).single.episode, '季 2 · 集 3');
        await store.recordWatch(
          PlaybackRequest(
            source: '_shared',
            episodes: request.episodes,
            episodeIndex: 1,
            metadata: request.metadata,
          ),
          const Duration(minutes: 4),
          const Duration(minutes: 10),
        );
        expect(store.watches(scope).single.positionMs, 180000);
        expect(store.watches(other), isEmpty);
        for (final key in historyBox.keys.whereType<String>().where(
          (k) => k.startsWith('webdav-history'),
        )) {
          final record = '$key ${historyBox.get(key)}';
          expect(record, isNot(contains('fixture.test')));
          expect(record, isNot(contains('fixture-account')));
          expect(record, isNot(contains('fixture-secret')));
          expect(record, isNot(contains('Basic ')));
        }
        await historyBox.close();
        final reopened = await Hive.openBox<List>(
          AppStorage.playHistoryBoxName,
        );
        expect(store.searches(scope), ['片名', '另一个']);
        expect(store.watches(scope).single.positionMs, 180000);
        expect(store.watches(scope).single.durationMs, 600000);
        expect(store.watches(scope).single.updatedAt, greaterThan(0));
        await store.removeSearch(scope, '另一个');
        expect(store.searches(scope), ['片名']);
        await store.clearSearches(scope);
        expect(store.searches(scope), isEmpty);
        expect(store.searches(other), ['other query']);
        await store.removeWatch(scope, store.watches(scope).single);
        expect(store.watches(scope), isEmpty);
        expect(reopened.get('history')?.single['title'], 'existing');
      } finally {
        provider.dispose();
        await Hive.close();
        await directory.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'compact wall search and viewing history opens exact cached episode without scan',
    (tester) async {
      final directory = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('baka-history-ui'),
      ))!;
      final provider = HistoryFixtureDav();
      final title = fixtureTitle();
      final played = <PlaybackRequest>[];
      const store = WebDavHistoryStore();
      await tester.runAsync(() async {
        Hive.init(directory.path);
        await Hive.openBox<List>(AppStorage.playHistoryBoxName);
        await Hive.openBox<String>('webdav_metadata_poster_v1');
        final catalog = WebDavCatalog(provider.rootPath)
          ..pending.clear()
          ..visited.add(provider.rootPath);
        catalog.titles[title.key] = title;
        catalog.noteMetadataChanged(title);
        catalog.fileCount = 2;
        final index = WebDavCatalogStore(
          directory,
          webDavHistoryId('${provider.rootPath}\n${fixtureConfig.username}'),
        );
        await index.save(catalog);
        await index.setOnline(false);
        await store.recordWatch(
          createWebDavPlaybackRequest(provider, title, title.episodes.last)!,
          const Duration(minutes: 2),
          const Duration(minutes: 10),
        );
      });
      SharedPreferences.setMockInitialValues({
        'webdav_metadata_background_v1': false,
      });
      FlutterSecureStorage.setMockInitialValues({});
      tester.view.physicalSize = const Size(320, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: WebDavCatalogPage(
              config: fixtureConfig,
              inHome: true,
              providerOverride: provider,
              catalogDirectoryOverride: directory,
              onPlaybackRequested: played.add,
            ),
          ),
        );
        for (
          var i = 0;
          i < 50 && find.byKey(ValueKey(title.key)).evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(find.byKey(ValueKey(title.key)), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(
          tester
              .getSize(find.byKey(const ValueKey('webdav-compact-header')))
              .height,
          lessThan(135),
        );
        expect(find.byType(TextField), findsNothing);
        await tester.tap(find.byKey(const ValueKey('webdav-open-search')));
        await tester.pumpAndSettle();
        final search = find.byType(TextField);
        expect(find.text('搜索历史'), findsOneWidget);
        await tester.enterText(search, '星');
        await tester.pump();
        expect(store.searches(provider.routeScope), isEmpty);
        await tester.enterText(search, '星际');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
        expect(store.searches(provider.routeScope), ['星际']);
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('webdav-open-search')));
        await tester.pumpAndSettle();
        await tester.enterText(search, '无结果');
        await tester.tap(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('星际'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey(title.key)), findsOneWidget);
        // Empty results still offer a direct exit on the wall; do not
        // require reopening search or remove the stored search history.
        await tester.tap(find.byKey(const ValueKey('webdav-open-search')));
        await tester.pumpAndSettle();
        await tester.enterText(search, '没有匹配的片名');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey(title.key)), findsNothing);
        expect(find.byTooltip('退出搜索'), findsOneWidget);
        tester.view.physicalSize = const Size(320, 740);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.tap(find.byTooltip('退出搜索'));
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey(title.key)), findsOneWidget);
        expect(find.byTooltip('退出搜索'), findsNothing);
        expect(find.byType(BottomSheet), findsNothing);
        expect(store.searches(provider.routeScope), ['没有匹配的片名', '星际']);
        expect(provider.reads, 0);
        await tester.tap(find.byTooltip('历史记录'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('观看记录'));
        await tester.pumpAndSettle();
        expect(find.textContaining('02:00 / 10:00'), findsOneWidget);
        expect(find.textContaining('季 2 · 集 3'), findsOneWidget);
        await tester.tap(find.textContaining('02:00 / 10:00'));
        await tester.pumpAndSettle();
        expect(played, hasLength(1));
        expect(played.single.episodeIndex, 1);
        expect(played.single.episodes, hasLength(2));
        expect(played.single.episodeAt(1)?.lineAt(1), title.episodes.last.path);
        expect(provider.reads, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        // Same as the existing wall fixture: do not close Hive from fake
        // time while a widget disposal checkpoint or query write is pending.
        // The test worker owns this isolated directory and closes handles.
        addTearDown(() {
          try {
            directory.deleteSync(recursive: true);
          } catch (_) {}
        });
      }
    },
  );
}
