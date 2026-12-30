import 'dart:convert';
import 'dart:io';

import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_catalog_store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const root = 'https://fixture.test/dav';
final scope = sha256.convert(utf8.encode('$root\nfixture')).toString();

WebDavCatalog sample(int count) {
  final c = WebDavCatalog(root)
    ..pending.clear()
    ..pending.add(const CatalogFolder('$root/remaining'))
    ..visited.add(root);
  final title = WebDavTitle('movie', 'Fixture film', false);
  for (var i = 0; i < count; i++) {
    title.episodes.add(
      WebDavEpisode('episode$i.mp4', '$root/episode$i.mp4', null, null),
    );
  }
  c.titles[title.key] = title;
  c.noteMetadataChanged(title);
  c.fileCount = count;
  return c;
}

void main() {
  test(
    'same-source older 127782 video checkpoint survives newer 20003 checkpoint',
    () async {
      final dir = await Directory.systemTemp.createTemp('baka-highwater');
      addTearDown(() => dir.delete(recursive: true));
      final folder = Directory('${dir.path}/baka_webdav_catalog_v3');
      await folder.create();
      final large = sample(127782)..pending.clear();
      final small = sample(20003);
      Future<void> write(
        int slot,
        int generation,
        WebDavCatalog catalog,
      ) async {
        final text = await catalog.encodeJson();
        await File('${folder.path}/$scope.$slot.json.gz').writeAsBytes(
          gzip.encode(
            utf8.encode(
              '{"_storageGeneration":$generation,${text.substring(1)}',
            ),
          ),
        );
      }

      await write(0, 7, large);
      await write(1, 8, small);
      final store = WebDavCatalogStore(dir, scope);
      final restored = (await store.load(root)).catalog;
      expect(restored.fileCount, 127782);
      expect(restored.complete, isTrue);
      await expectLater(
        store.save(small),
        throwsA(isA<CatalogRecoveryException>()),
      );
      await expectLater(
        WebDavCatalogStore(dir, scope).save(small),
        throwsA(isA<CatalogRecoveryException>()),
      );
      expect(await store.save(restored), 127782);
      final fresh = (await WebDavCatalogStore(dir, scope).load(root)).catalog;
      expect(fresh.fileCount, 127782);
      expect(fresh.complete, isTrue);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'two hundred thousand files retain count and completed cursor on reopen',
    () async {
      final dir = await Directory.systemTemp.createTemp('baka-200k');
      addTearDown(() => dir.delete(recursive: true));
      final store = WebDavCatalogStore(dir, scope);
      expect(await store.save(sample(200000)..pending.clear()), 200000);
      final restored = (await WebDavCatalogStore(
        dir,
        scope,
      ).load(root)).catalog;
      expect(restored.fileCount, 200000);
      expect(restored.complete, isTrue);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    '400000 files with long paths restore all works and completed cursor',
    () async {
      final dir = await Directory.systemTemp.createTemp('baka-400k');
      addTearDown(() => dir.delete(recursive: true));
      final catalog = WebDavCatalog(root)
        ..pending.clear()
        ..visited.add(root);
      final segment = List.filled(12, 'Archive.Collection.2026').join('.');
      for (var i = 0; i < 400000; i++) {
        final group = i ~/ 6;
        final series = group.isEven;
        final key = 'fixture:$group';
        final title = catalog.titles.putIfAbsent(
          key,
          () => WebDavTitle(key, 'Fixture work $group', series, year: '2026'),
        );
        final name = 'file-$i.mkv';
        title.episodes.add(
          WebDavEpisode(
            name,
            '$root/$segment/group$group/season-1/$name',
            1,
            i % 6 + 1,
          ),
        );
      }
      for (final title in catalog.titles.values) {
        catalog.noteMetadataChanged(title);
      }
      catalog.fileCount = 400000;
      // The fixture crosses the old 128 MiB limit (uncompressed).
      expect(
        utf8.encode(await catalog.encodeJson()).length,
        greaterThan(128 * 1024 * 1024),
      );
      final store = WebDavCatalogStore(dir, scope);
      expect(await store.save(catalog), 400000);
      final restored = (await WebDavCatalogStore(
        dir,
        scope,
      ).load(root)).catalog;
      expect(restored.fileCount, 400000);
      expect(restored.complete, isTrue);
      expect(restored.titles.length, 66667);
      expect(restored.sortedTitles.where((t) => t.series).length, 33334);
      expect(restored.sortedTitles.where((t) => !t.series).length, 33333);
      expect(
        restored.titles['fixture:66666']!.episodes.last.name,
        'file-399999.mkv',
      );
      expect(restored.fileCount, 400000);
      expect(restored.complete, isTrue);
      await expectLater(
        store.save(sample(200000)),
        throwsA(isA<CatalogRecoveryException>()),
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'recover larger valid archived snapshot without changing original',
    () async {
      final dir = await Directory.systemTemp.createTemp('baka-archive');
      addTearDown(() => dir.delete(recursive: true));
      final store = WebDavCatalogStore(dir, scope);
      await store.save(sample(2));
      final file = File(
        '${dir.path}/baka_webdav_catalog_v3/$scope.1.json.gz.unreadable.1234',
      );
      final older = sample(10)..pending.clear();
      final bytes = gzip.encode(utf8.encode(await older.encodeJson()));
      await file.writeAsBytes(bytes);
      final reopened = WebDavCatalogStore(dir, scope);
      final recovered = (await reopened.load(root)).catalog;
      expect(recovered.fileCount, 10);
      expect(recovered.complete, isTrue);
      await reopened.save(recovered);
      expect(await file.readAsBytes(), bytes);
    },
  );

  test('unreadable slot is preserved before replacement', () async {
    final dir = await Directory.systemTemp.createTemp('baka-corrupt-slot');
    addTearDown(() => dir.delete(recursive: true));
    final store = WebDavCatalogStore(dir, scope);
    await store.save(sample(4));
    await store.save(sample(5));
    final bad = File('${dir.path}/baka_webdav_catalog_v3/$scope.1.json.gz');
    final original = utf8.encode('unreadable checkpoint');
    await bad.writeAsBytes(original);
    final reopened = WebDavCatalogStore(dir, scope);
    expect((await reopened.load(root)).catalog.fileCount, 4);
    await reopened.save(sample(6));
    final backups = await bad.parent
        .list()
        .where((entry) => entry.path.startsWith('${bad.path}.unreadable.'))
        .toList();
    expect(backups, hasLength(1));
    expect(await (backups.single as File).readAsBytes(), original);
  });

  test(
    'read previous valid Hive generation without changing old data, recover backup after corrupted newest snapshot',
    () async {
      final dir = await Directory.systemTemp.createTemp('baka-index-recovery-');
      addTearDown(() async {
        await Hive.close();
        await dir.delete(recursive: true);
      });
      Hive.init(dir.path);
      final box = await Hive.openBox<String>('webdav_catalog_v2');
      await box.put('online:$scope', 'false');
      await box.put(scope, await sample(60000).encodeJson());
      await box.put(scope, await sample(60001).encodeJson());
      await box.flush();
      await box.close();
      final legacy = File('${dir.path}/webdav_catalog_v2.hive');
      final raf = await legacy.open(mode: FileMode.append);
      // Append a damaged/incomplete frame exactly as a force-stop can leave.
      await raf.writeFrom([0xff, 0xff, 0xff, 0x7f, 1, 64, 0, 0]);
      await raf.flush();
      await raf.close();
      final oldLength = await legacy.length();
      final oldHash = await sha256.bind(legacy.openRead()).first;
      final store = WebDavCatalogStore(dir, scope);
      final loaded = await store.load(root);
      expect(loaded.migrated, true);
      expect(loaded.catalog.fileCount, 60001);
      expect(loaded.online, false);
      expect(loaded.catalog.pending.single.path, '$root/remaining');
      expect(loaded.catalog.visited, contains(root));
      expect(await legacy.length(), oldLength);
      expect(await sha256.bind(legacy.openRead()).first, oldHash);
      await store.save(loaded.catalog);
      await store.save(sample(60002));
      final latest = File(
        '${dir.path}/baka_webdav_catalog_v3/$scope.1.json.gz',
      );
      await latest.writeAsString('broken');
      final fresh = WebDavCatalogStore(dir, scope);
      final recovered = await fresh.load(root);
      expect(recovered.catalog.fileCount, 60001);
      expect(await sha256.bind(legacy.openRead()).first, oldHash);
      await fresh.save(sample(60003));
      final previous = File(
        '${dir.path}/baka_webdav_catalog_v3/$scope.0.json.gz',
      );
      final equalTime = DateTime.utc(2025, 1, 1);
      await previous.setLastModified(equalTime);
      await latest.setLastModified(equalTime);
      expect(
        (await WebDavCatalogStore(dir, scope).load(root)).catalog.fileCount,
        60003,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'equal slot mtimes do not hide the newest generation after restart',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'baka-index-generation-',
      );
      addTearDown(() async => dir.delete(recursive: true));
      final store = WebDavCatalogStore(dir, scope);
      await store.save(sample(4));
      await store.save(sample(5));
      final older = File('${dir.path}/baka_webdav_catalog_v3/$scope.0.json.gz');
      final newer = File('${dir.path}/baka_webdav_catalog_v3/$scope.1.json.gz');
      final fixed = DateTime.utc(2025, 1, 1);
      await older.setLastModified(fixed);
      await newer.setLastModified(fixed);
      expect(await older.lastModified(), await newer.lastModified());
      final reopened = WebDavCatalogStore(dir, scope);
      expect((await reopened.load(root)).catalog.fileCount, 5);
      await older.setLastModified(fixed.add(const Duration(days: 1)));
      expect((await reopened.load(root)).catalog.fileCount, 5);
      // Then corrupt the newest, recover the older, and checkpoint again to
      // the reused slot. Equal/coarse mtimes must not roll this back either.
      await newer.writeAsString('broken');
      expect((await reopened.load(root)).catalog.fileCount, 4);
      await reopened.save(sample(6));
      await older.setLastModified(fixed);
      await newer.setLastModified(fixed);
      expect(
        (await WebDavCatalogStore(dir, scope).load(root)).catalog.fileCount,
        6,
      );
    },
  );

  test(
    'legacy equal-time snapshots retain the larger intact index and upgrade in place',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'baka-index-legacy-slots-',
      );
      addTearDown(() async => dir.delete(recursive: true));
      final path = Directory('${dir.path}/baka_webdav_catalog_v3');
      await path.create();
      final first = File('${path.path}/$scope.0.json.gz');
      final second = File('${path.path}/$scope.1.json.gz');
      final firstBytes = gzip.encode(utf8.encode(await sample(4).encodeJson()));
      final secondBytes = gzip.encode(
        utf8.encode(await sample(5).encodeJson()),
      );
      await first.writeAsBytes(firstBytes);
      await second.writeAsBytes(secondBytes);
      final fixed = DateTime.utc(2025, 1, 1);
      await first.setLastModified(fixed);
      await second.setLastModified(fixed);
      final reopened = WebDavCatalogStore(dir, scope);
      expect((await reopened.load(root)).catalog.fileCount, 5);
      expect(await first.readAsBytes(), firstBytes);
      expect(await second.readAsBytes(), secondBytes);
      await reopened.save(sample(6));
      expect(await second.readAsBytes(), secondBytes);
      await first.setLastModified(fixed);
      expect(
        (await WebDavCatalogStore(dir, scope).load(root)).catalog.fileCount,
        6,
      );
      // Prior catalog decoder still accepts the marked version-2 payload.
      expect(
        (await WebDavCatalog.restoreJson(
          root,
          utf8.decode(gzip.decode(await first.readAsBytes())),
        )).fileCount,
        6,
      );
    },
  );

  test(
    'corrupted latest legacy CRC does not discard a valid prior snapshot',
    () async {
      final dir = await Directory.systemTemp.createTemp('baka-index-crc-');
      addTearDown(() async {
        await Hive.close();
        await dir.delete(recursive: true);
      });
      Hive.init(dir.path);
      final box = await Hive.openBox<String>('webdav_catalog_v2');
      await box.put(scope, await sample(4).encodeJson());
      await box.put(scope, await sample(5).encodeJson());
      await box.flush();
      await box.close();
      final f = File('${dir.path}/webdav_catalog_v2.hive');
      final bytes = await f.readAsBytes();
      bytes[bytes.length - 1] ^= 0xff;
      await f.writeAsBytes(bytes, flush: true);
      final recovered = await WebDavCatalogStore(dir, scope).load(root);
      expect(recovered.catalog.fileCount, 4);
      expect(await f.readAsBytes(), bytes);
    },
  );
  test('new short legacy snapshot cannot hide an older intact index', () async {
    final dir = await Directory.systemTemp.createTemp('baka-index-shrunk-');
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    Hive.init(dir.path);
    final box = await Hive.openBox<String>('webdav_catalog_v2');
    await box.put(scope, await sample(1000).encodeJson());
    await box.put(scope, await sample(4).encodeJson());
    await box.flush();
    await box.close();
    final recovered = await WebDavCatalogStore(dir, scope).load(root);
    expect(recovered.catalog.fileCount, 1000);
  });
}
