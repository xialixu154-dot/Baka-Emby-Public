import 'dart:convert';
import 'dart:io';

import 'package:baka/pages/media_library/webdav_catalog_page.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart' show StorageProviderType;
import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_poster_lookup.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'webdav_catalog_page_test.dart' show FixtureDav, FixturePoster;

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
      debugPrint('poster recovery fixture: seeded cache');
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
        debugPrint(
          'poster recovery fixture: verified cached match after outage',
        );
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
        debugPrint('poster recovery fixture: cached match restored');
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        // Hive writes initiated by widget disposal can be queued in fake
        // time; synchronously closing the real box inside runAsync deadlocks.
        // Like the wall fixture, this file runs in its own test isolate.
        addTearDown(() {
          try {
            dir.deleteSync(recursive: true);
          } catch (_) {}
        });
      }
    },
  );
}
