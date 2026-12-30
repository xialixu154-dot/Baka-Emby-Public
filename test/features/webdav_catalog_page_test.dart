import 'package:baka/services/media/media_facets.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/pages/media_library/webdav_catalog_page.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_catalog_store.dart';
import 'package:baka/storage/webdav_poster_lookup.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FixtureDav extends WebDavStorageProvider {
  FixtureDav(super.config);
  int sidecarReads = 0, directoryReads = 0;
  Completer<StorageDirectory>? scanGate;
  final browsedPaths = <String>[];
  @override
  Future<Uint8List> readSidecar(
    String path, {
    int maxBytes = 3 * 1024 * 1024,
  }) async {
    sidecarReads++;
    return Uint8List.fromList([
      1,
      2,
      3,
      4,
    ]); // invalid image despite nonempty bytes
  }

  @override
  Future<StorageDirectory> listDirectory(String path) async {
    directoryReads++;
    browsedPaths.add(path);
    if (scanGate != null) return scanGate!.future;
    return StorageDirectory([], hasOtherFiles: false);
  }

  @override
  Future<StorageDirectory> listMetadataDirectory(String path) async {
    directoryReads++;
    return StorageDirectory([], hasOtherFiles: false);
  }
}

class FixturePoster extends WebDavPosterLookup {
  int lookups = 0, images = 0;
  bool failImages = false;
  @override
  Future<PosterMatch?> lookup({
    required String title,
    required bool series,
    String? year,
    String? imdb,
    String? tmdb,
    bool visible = true,
    bool onlyId = false,
    bool allowAi = true,
    Set<String> excludedSources = const {},
  }) async {
    lookups++;
    if (title != '测试电影') return null;
    return const PosterMatch(
      'https://images.metahub.space/poster/fixture/img',
      'Cinemeta',
      'tt0816692',
      title: '测试电影',
      year: '2014',
      imdb: 'tt0816692',
    );
  }

  @override
  Future<PosterLookupResult> lookupResult({
    required String title,
    required bool series,
    String? year,
    String? imdb,
    String? tmdb,
    bool visible = true,
    bool onlyId = false,
    bool allowAi = true,
    Set<String> excludedSources = const {},
  }) async {
    final match = await lookup(
      title: title,
      series: series,
      year: year,
      imdb: imdb,
      tmdb: tmdb,
      visible: visible,
      onlyId: onlyId,
      allowAi: allowAi,
      excludedSources: excludedSources,
    );
    return PosterLookupResult(
      match == null ? PosterLookupState.noMatch : PosterLookupState.matched,
      match,
    );
  }

  @override
  Future<Uint8List?> image(String url) async {
    images++;
    if (failImages) return null;
    return base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAMCAIAAADQ/GvKAAAAFElEQVR4nGNkYPjPgA0wYRUd0RIANyIBFxljf6YAAAAASUVORK5CYII=',
    ); // valid 8x12 PNG
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'failed CDN image preserves verified match and retries without rescan or title lookup',
    (tester) async {
      const config = StorageConfig(
        name: 'Fixture',
        type: StorageProviderType.webdav,
        path: 'https://fixture.test/dav',
      );
      final provider = FixtureDav(config),
          lookup = FixturePoster()..failImages = true;
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('poster-recovery'),
      ))!;
      final title = WebDavTitle('fixture-movie', '测试电影', false, year: '2014')
        ..episodes.add(
          const WebDavEpisode(
            '电影.mp4',
            'https://fixture.test/dav/movie.mp4',
            null,
            null,
          ),
        );
      final posterKey = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                '#',
                WebDavPosterLookup.normalize(title.title),
                '2014',
                false,
                '',
                '',
              ]),
            ),
          )
          .toString();
      await tester.runAsync(() async {
        Hive.init(dir.path);
        final index = await Hive.openBox<String>('webdav_catalog_v2');
        final posters = await Hive.openBox<String>('webdav_metadata_poster_v1');
        final catalog = WebDavCatalog(provider.rootPath)
          ..pending.clear()
          ..visited.add(provider.rootPath)
          ..fileCount = 1;
        catalog.titles[title.key] = title;
        catalog.noteMetadataChanged(title);
        final key = sha256
            .convert(utf8.encode(provider.rootPath + '\n' + config.username))
            .toString();
        await index.put(key, jsonEncode(catalog.toJson()));
        // Old versions wrote false misses during network outages.
        await posters.put(
          'miss:' + posterKey,
          DateTime.now().millisecondsSinceEpoch.toString(),
        );
        await index.flush();
      });
      SharedPreferences.setMockInitialValues({
        'webdav_metadata_background_v1': false,
      });
      FlutterSecureStorage.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: WebDavCatalogPage(
              config: config,
              inHome: true,
              providerOverride: provider,
              catalogDirectoryOverride: dir,
              lookupFactory: () => lookup,
            ),
          ),
        );
        for (var i = 0; i < 50 && lookup.images == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(lookup.images, greaterThan(0));
        final posters = Hive.box<String>('webdav_metadata_poster_v1');
        expect(posters.get(posterKey), isNotNull);
        expect(posters.get('miss:v3:' + posterKey), isNull);
        expect(provider.directoryReads, 0);
        // Reopening with a fresh lookup instance and a working image server
        // must use the cached identity and must not scan the restored index.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        final recovered = FixturePoster();
        await tester.pumpWidget(
          MaterialApp(
            home: WebDavCatalogPage(
              config: config,
              inHome: true,
              providerOverride: FixtureDav(config),
              catalogDirectoryOverride: dir,
              lookupFactory: () => recovered,
            ),
          ),
        );
        for (var i = 0; i < 50 && find.byType(Image).evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(find.byType(Image), findsOneWidget);
        expect(recovered.images, 1);
        expect(recovered.lookups, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.runAsync(() async {
          await Hive.close();
          await dir.delete(recursive: true);
        });
      }
    },
  );
  testWidgets(
    'restores existing wall, falls back from corrupt local image to decoded artwork; a movie taps straight to playback',
    (tester) async {
      const config = StorageConfig(
        name: 'Fixture',
        type: StorageProviderType.webdav,
        path: 'https://fixture.test/dav',
      );
      final provider = FixtureDav(config), lookup = FixturePoster();
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('webdav-wall-fixture'),
      );
      expect(dir, isNotNull);
      await tester.runAsync(() async {
        Hive.init(dir!.path);
        final index = await Hive.openBox<String>('webdav_catalog_v2');
        await Hive.openBox<String>('webdav_metadata_poster_v1');
        final catalog = WebDavCatalog(provider.rootPath)
          ..pending.clear()
          ..pending.add(
            const CatalogFolder('https://fixture.test/dav/remaining'),
          )
          ..visited.add(provider.rootPath);
        final movie =
            WebDavTitle(
                'fixture-movie',
                '测试电影',
                false,
                poster: 'https://fixture.test/dav/poster.jpg',
                year: '2014',
                imdb: 'tt0816692',
                verifiedImdb: true,
                facets: MediaFacets(
                  genreNames: ['纪录片'],
                  productionCountries: ['US'],
                ),
              )
              ..episodes.add(
                const WebDavEpisode(
                  '电影.mp4',
                  'https://fixture.test/dav/movie.mp4',
                  null,
                  null,
                ),
              );
        catalog.titles[movie.key] = movie;
        catalog.noteMetadataChanged(movie);
        catalog.fileCount = 1;
        final key = sha256
            .convert(utf8.encode(provider.rootPath + '\n' + config.username))
            .toString();
        await index.put(key, jsonEncode(catalog.toJson()));
        await index.flush();
      });
      SharedPreferences.setMockInitialValues({
        'webdav_metadata_background_v1': false,
      });
      FlutterSecureStorage.setMockInitialValues({});
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final played = <PlaybackRequest>[];
      final navKey = GlobalKey<NavigatorState>();
      try {
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: WebDavCatalogPage(
              config: config,
              inHome: true,
              providerOverride: provider,
              catalogDirectoryOverride: dir!,
              lookupFactory: () => lookup,
              onPlaybackRequested: played.add,
            ),
          ),
        );
        for (var i = 0; i < 50 && find.byType(Image).evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(find.byKey(const ValueKey('fixture-movie')), findsOneWidget);
        expect(find.byType(Image), findsOneWidget);
        expect(
          provider.directoryReads,
          0,
          reason: 'valid cached index must not rescan',
        );
        expect(provider.sidecarReads, 1);
        expect(lookup.lookups, 1);
        expect(lookup.images, 1);
        expect(tester.takeException(), isNull);
        final header = find.byKey(const ValueKey('webdav-compact-header'));
        final measuredHeader = tester.getSize(header).height;
        final firstPosterY = tester
            .getTopLeft(find.byKey(const ValueKey('fixture-movie')))
            .dy;
        debugPrint(
          'compact header: ${measuredHeader.toStringAsFixed(1)} dp; first poster y: ${firstPosterY.toStringAsFixed(1)} dp',
        );
        expect(measuredHeader, lessThan(135));
        tester.view.physicalSize = const Size(320, 740);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.getSize(header).height, lessThan(135));
        tester.view.physicalSize = const Size(360, 800);
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(find.byKey(const ValueKey('fixture-movie'))).dy,
          lessThan(155),
        );
        expect(find.byTooltip('海报匹配设置'), findsOneWidget);
        expect(find.byTooltip('一键复制 WebDAV 诊断'), findsOneWidget);
        expect(find.text('自动联网匹配海报'), findsNothing);
        expect(find.text('测试海报服务'), findsNothing);
        expect(find.text('重试海报'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('webdav-scan-details')));
        await tester.pumpAndSettle();
        expect(find.text('扫描详情'), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('海报匹配设置'));
        await tester.pumpAndSettle();
        expect(find.text('自动联网匹配海报'), findsOneWidget);
        expect(find.text('测试海报服务'), findsOneWidget);
        expect(find.text('重试海报'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('fixture-movie')), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byTooltip('高级筛选'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('动画'));
        await tester.tap(find.text('应用筛选'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('fixture-movie')), findsNothing);
        expect(provider.directoryReads, 0);
        await tester.tap(find.byTooltip('高级筛选（已启用）'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('重置'));
        await tester.tap(find.text('应用筛选'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('fixture-movie')), findsOneWidget);
        expect(provider.directoryReads, 0);
        await tester.tap(find.byKey(const ValueKey('fixture-movie')));
        await tester.pumpAndSettle();
        expect(played, isEmpty);
        expect(find.text('下载'), findsOneWidget);
        expect(find.text('选集'), findsNothing);
        await tester.tap(find.text('播放'));
        await tester.pump();
        expect(played, hasLength(1));
        expect(played.single.metadata['historyWorkId'], 'imdb:movie:tt0816692');
        expect(
          played.single.episodeAt(0)?.lineAt(1),
          'https://fixture.test/dav/movie.mp4',
        );
        expect(find.byType(BottomSheet), findsNothing);
        navKey.currentState!.pop();
        await tester.pumpAndSettle();
        expect(find.text('继续'), findsOneWidget);
        provider.scanGate = Completer<StorageDirectory>();
        await tester.tap(find.text('继续'));
        await tester.pump();
        for (var i = 0; i < 20 && provider.directoryReads == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(provider.directoryReads, 1);
        expect(find.text('暂停'), findsOneWidget);
        await tester.tap(find.text('暂停'));
        await tester.pump();
        expect(find.text('继续'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(find.byKey(const ValueKey('fixture-movie')), findsOneWidget);
        // Simulate going to Downloads immediately after pressing Pause.
        navKey.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('缓存')),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('缓存'), findsOneWidget);
        provider.scanGate!.complete(
          StorageDirectory([
            StorageItem(
              name: 'child',
              path: 'https://fixture.test/dav/remaining/child',
              isDirectory: true,
            ),
            StorageItem(
              name: '新测试电影 2025.mp4',
              path: 'https://fixture.test/dav/remaining/movie2025.mp4',
            ),
          ], hasOtherFiles: false),
        );
        for (var i = 0; i < 20; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        navKey.currentState!.pop();
        // Unmatched poster thumbnails may animate; settle the route itself,
        // not every background image spinner.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump();
        expect(provider.directoryReads, 1);
        expect(find.text('继续'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);

        // A route can also be disposed and rebuilt; the persisted cursor
        // must not return to the root or lose an already completed listing.
        await tester.pumpWidget(const SizedBox.shrink());
        final reopened = FixtureDav(config);
        await tester.pumpWidget(
          MaterialApp(
            home: WebDavCatalogPage(
              config: config,
              inHome: true,
              providerOverride: reopened,
              catalogDirectoryOverride: dir!,
              lookupFactory: FixturePoster.new,
            ),
          ),
        );
        for (var i = 0; i < 50 && find.text('继续').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(find.byKey(const ValueKey('fixture-movie')), findsOneWidget);
        expect(find.text('继续'), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        expect(reopened.directoryReads, 0);
        final saved = await tester.runAsync(() async {
          final key = sha256
              .convert(utf8.encode(reopened.rootPath + '\n' + config.username))
              .toString();
          final loaded = await WebDavCatalogStore(
            dir!,
            key,
          ).load(reopened.rootPath);
          return loaded.catalog.toJson();
        });
        expect(
          saved!['visited'],
          contains('https://fixture.test/dav/remaining'),
        );
        expect((saved!['pending'] as List).length, 1);
        expect((saved!['titles'] as List).length, 2);
        expect(saved['visited'], contains(reopened.rootPath));
        expect(
          saved['visited'],
          isNot(contains('https://fixture.test/dav/remaining/child')),
        );
        await tester.tap(find.text('继续'));
        for (var i = 0; i < 30 && reopened.browsedPaths.isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(reopened.browsedPaths, [
          'https://fixture.test/dav/remaining/child',
        ]);
        expect(tester.takeException(), isNull);

        // Brand-new library should also wait for an explicit scan command,
        // rather than accidentally starting when an index cannot be read.
        await tester.pumpWidget(const SizedBox.shrink());
        const newConfig = StorageConfig(
          name: 'New fixture',
          type: StorageProviderType.webdav,
          path: 'https://fixture.test/new-dav',
        );
        final newProvider = FixtureDav(newConfig);
        await tester.pumpWidget(
          MaterialApp(
            home: WebDavCatalogPage(
              config: newConfig,
              inHome: true,
              providerOverride: newProvider,
              catalogDirectoryOverride: dir!,
              lookupFactory: FixturePoster.new,
            ),
          ),
        );
        for (var i = 0; i < 50 && find.text('开始扫描').evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(find.text('开始扫描'), findsOneWidget);
        await tester.pump(const Duration(seconds: 3));
        expect(newProvider.directoryReads, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        // This fixture has a dedicated test isolate. Closing a real Hive box
        // here can wait on a save scheduled by widget dispose in fake time.
        // The worker closes its file handles when the test isolate terminates.
        addTearDown(() {
          try {
            dir!.deleteSync(recursive: true);
          } catch (_) {}
        });
      }
    },
  );
}
