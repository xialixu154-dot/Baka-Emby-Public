import 'dart:io';
import 'package:baka/services/media/media_facets.dart';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:baka/storage/webdav_diagnostics.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

String entry(String href, {bool folder = false}) =>
    '<response><href>' +
    href +
    '</href><propstat><prop><resourcetype>' +
    (folder ? '<collection/>' : '') +
    '</resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>';

class PublicArtworkFixture implements HttpClientAdapter {
  RequestOptions? request;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    request = options;
    return ResponseBody.fromBytes(
      [1, 2, 3],
      200,
      headers: {
        Headers.contentTypeHeader: ['image/jpeg'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('synthetic DNS range and private targets remain blocked', () {
    WebDavSidecarFault? classify(List<String> addresses) =>
        WebDavStorageProvider.sidecarAddressFault(
          addresses.map(InternetAddress.new).toList(),
        );
    expect(classify(['198.18.0.3']), WebDavSidecarFault.dnsSyntheticRange);
    expect(
      classify(['198.19.255.255', '8.8.8.8']),
      WebDavSidecarFault.dnsSyntheticRange,
    );
    expect(
      classify(['198.18.0.3', '192.168.1.2']),
      WebDavSidecarFault.privateHost,
    );
    for (final ip in [
      '127.0.0.1',
      '169.254.169.254',
      '10.0.0.1',
      '100.64.0.1',
      '::1',
      'fd00::1',
    ]) {
      expect(classify([ip]), WebDavSidecarFault.privateHost);
    }
    expect(classify([]), WebDavSidecarFault.privateHost);
    expect(classify(['8.8.8.8', '2606:4700:4700::1111']), isNull);
  });

  test(
    'metadata accepts gateway direct children without self; ordinary browse and escape remain strict',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        await req.drain<void>();
        if (req.method == 'PROPFIND') {
          req.response.statusCode = 207;
          final href = req.uri.path.contains('Foreign')
              ? '/dav/Other/movie.nfo'
              : '/dav/Film/movie.nfo';
          req.response.write(
            '<multistatus xmlns="DAV:">${entry(href)}</multistatus>',
          );
        } else if (req.uri.path.endsWith('poster.jpg')) {
          req.response.statusCode = 307;
          req.response.headers.set('location', '/dav/Film/cover.jpg');
        } else if (req.uri.path.endsWith('cover.jpg')) {
          req.response.add([1, 2, 3]);
        } else if (req.uri.path.endsWith('outside.jpg')) {
          req.response.statusCode = 302;
          req.response.headers.set('location', '/outside/secret.jpg');
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final provider = WebDavStorageProvider(
        StorageConfig(
          name: 'test',
          type: StorageProviderType.webdav,
          path: '$origin/dav',
        ),
      );
      addTearDown(() async {
        provider.dispose();
        await server.close(force: true);
      });
      final metadata = await provider.listMetadataDirectory(
        '$origin/dav/Film/',
      );
      expect(metadata.sidecars.single.name, 'movie.nfo');
      await expectLater(
        provider.listDirectory('$origin/dav/Film/'),
        throwsFormatException,
      );
      await expectLater(
        provider.listMetadataDirectory('$origin/dav/Foreign/'),
        throwsFormatException,
      );
      expect(await provider.readSidecar('$origin/dav/Film/poster.jpg'), [
        1,
        2,
        3,
      ]);
      await expectLater(
        provider.readSidecar('$origin/dav/Film/outside.jpg'),
        throwsFormatException,
      );
      final title = WebDavTitle('movie:foreign', 'Unknown', false)
        ..episodes.add(
          WebDavEpisode('a.mkv', '$origin/dav/Foreign/a.mkv', null, null),
        );
      bool retry = false;
      await WebDavCatalog(
        provider.rootPath,
      ).repairTitle(provider, title, onRetry: () => retry = true);
      expect(retry, true);
    },
  );

  test(
    'public HTTPS CDN sidecar redirect strips WebDAV auth and rejects secrets',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://127.0.0.1:${server.port}';
      String? originAuth;
      server.listen((req) async {
        originAuth = req.headers.value('authorization');
        req.response.statusCode = 302;
        req.response.headers.set(
          'location',
          'https://cdn.example.com/signed%2F%E6%B5%B7%E6%8A%A5.jpg?sig=abc%25token',
        );
        await req.response.close();
      });
      final fixture = PublicArtworkFixture();
      final provider = WebDavStorageProvider(
        StorageConfig(
          name: 'test',
          type: StorageProviderType.webdav,
          path: '$origin/dav',
          username: 'testuser',
          password: 'fixturepass',
        ),
        publicAssetClient: Dio()..httpClientAdapter = fixture,
      );
      addTearDown(() async {
        provider.dispose();
        await server.close(force: true);
      });
      expect(await provider.readSidecar('$origin/dav/poster.jpg'), [1, 2, 3]);
      expect(originAuth, startsWith('Basic '));
      expect(
        fixture.request?.uri.toString(),
        'https://cdn.example.com/signed%2F%E6%B5%B7%E6%8A%A5.jpg?sig=abc%25token',
      );
      expect(
        fixture.request?.headers.keys.any(
          (k) => k.toLowerCase() == 'authorization',
        ),
        false,
      );
      for (final url in [
        'http://cdn.example.com/a',
        'https://127.0.0.1/a',
        'https://abc.local/a',
        'https://cdn.example.com/a?value=fixturepass',
        'https://cdn.example.com/%E5%BD%B1%25invalid?secret=%2566%2569%2578%2574%2575%2572%2565%2570%2561%2573%2573',
      ]) {
        expect(
          WebDavStorageProvider.publicSidecarRedirect(
            Uri.parse(url),
            provider.httpHeaders,
          ),
          false,
        );
      }
    },
  );

  test(
    'signed gateway redirect keeps auth at DAV endpoint and NFO errors do not hide poster',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://127.0.0.1:${server.port}';
      String? signedAuth;
      server.listen((req) async {
        await req.drain<void>();
        if (req.method == 'PROPFIND') {
          req.response.statusCode = 207;
          req.response.write(
            '<multistatus xmlns="DAV:">' +
                entry('/dav/Film/', folder: true) +
                entry('/dav/Film/movie.nfo') +
                entry('/dav/Film/poster.jpg') +
                entry('/dav/Film/Film.mkv') +
                '</multistatus>',
          );
        } else if (req.uri.path.endsWith('movie.nfo')) {
          req.response.statusCode = 404;
        } else if (req.uri.path == '/dav/Film/poster.jpg') {
          req.response.statusCode = 302;
          req.response.headers.set(
            'location',
            '/d/Film/poster.jpg?sign=fixture',
          );
        } else if (req.uri.path == '/d/Film/poster.jpg') {
          signedAuth = req.headers.value('authorization');
          req.response.add([1, 2, 3]);
        }
        await req.response.close();
      });
      final p = WebDavStorageProvider(
        StorageConfig(
          name: 'test',
          type: StorageProviderType.webdav,
          path: '$origin/dav',
          username: 'tester',
          password: 'fixturepass',
        ),
      );
      addTearDown(() async {
        p.dispose();
        await server.close(force: true);
      });
      final title = WebDavTitle('movie:film', 'Film', false)
        ..episodes.add(
          WebDavEpisode('Film.mkv', '$origin/dav/Film/Film.mkv', null, null),
        );
      var retry = false;
      expect(
        await WebDavCatalog(
          p.rootPath,
        ).repairTitle(p, title, onRetry: () => retry = true),
        true,
      );
      expect(retry, true);
      expect(title.poster, '$origin/dav/Film/poster.jpg');
      expect(await p.readSidecar(title.poster!), [1, 2, 3]);
      expect(signedAuth, isNull);
    },
  );

  test('clean known release tags without stripping meaningful titles', () {
    expect(WebDavCatalog.normalTitle('【4K】三体（2024）【国语中字】'), '三体');
    expect(WebDavCatalog.normalTitle('[REC] 2007'), '[REC]');
    expect(WebDavCatalog.titleUsable('国产电影'), false);
    expect(WebDavCatalog.titleUsable('001'), false);
    expect(WebDavCatalog.titleUsable('三体'), true);
  });
  test(
    'real WebDAV scanning preserves file browser, groups seasons, reads only same-origin metadata and artwork',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://127.0.0.1:' + server.port.toString();
      final files = <String, List<String>>{
        '/dav/': ['/dav/', '/dav/Film/', '/dav/Show/'],
        '/dav/Film/': [
          '/dav/Film/',
          '/dav/Film/Film.2025.1080p.mkv',
          '/dav/Film/movie.nfo',
          '/dav/Film/poster.jpg',
        ],
        '/dav/Show/': [
          '/dav/Show/',
          '/dav/Show/tvshow.nfo',
          '/dav/Show/poster.jpg',
          '/dav/Show/Season%201/',
          '/dav/Show/%E7%AC%AC%E4%BA%8C%E5%AD%A3/',
        ],
        '/dav/Show/Season 1/': [
          '/dav/Show/Season%201/',
          '/dav/Show/Season%201/Show.S01E02.mkv',
        ],
        '/dav/Show/第二季/': [
          '/dav/Show/%E7%AC%AC%E4%BA%8C%E5%AD%A3/',
          '/dav/Show/%E7%AC%AC%E4%BA%8C%E5%AD%A3/%E7%AC%AC%E4%B8%80%E9%9B%86.mkv',
        ],
      };
      var getCount = 0;
      server.listen((req) async {
        await req.drain<void>();
        if (req.method == 'PROPFIND') {
          final list = files[Uri.decodeFull(req.uri.path)] ?? [];
          req.response.statusCode = 207;
          req.response.write(
            '<multistatus xmlns="DAV:">' +
                list.map((f) => entry(f, folder: f.endsWith('/'))).join() +
                '</multistatus>',
          );
        } else if (req.method == 'GET') {
          getCount++;
          if (req.uri.path.endsWith('movie.nfo'))
            req.response.write(
              '<movie><title>Movie title</title><year>2025</year><genre>Documentary</genre><country>United States</country></movie>',
            );
          else if (req.uri.path.endsWith('tvshow.nfo'))
            req.response.write(
              '<tvshow><title>Series title</title><year>2024</year><uniqueid type="imdb">tt1234567</uniqueid><uniqueid type="tmdb">54321</uniqueid><language>zh-CN</language><genre>动画</genre><country>日本</country></tvshow>',
            );
          else if (req.uri.path.endsWith('poster.jpg'))
            req.response.add([1, 2, 3]);
          else
            req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final p = WebDavStorageProvider(
        StorageConfig(
          name: 'test',
          type: StorageProviderType.webdav,
          path: origin + '/dav',
        ),
      );
      addTearDown(() async {
        p.dispose();
        await server.close(force: true);
      });
      final film = await p.listDirectory(origin + '/dav/Film/');
      expect(film.items.length, 1);
      expect(film.sidecars.length, 2);
      final catalog = WebDavCatalog(p.rootPath);
      while (catalog.pending.isNotEmpty) {
        await catalog.step(p);
      }
      expect(catalog.errors, 0);
      expect(catalog.scanned, 5);
      expect(catalog.titles.length, 2);
      expect(catalog.fileCount, 3);
      final movie = catalog.titles.values.singleWhere((t) => !t.series);
      final series = catalog.titles.values.singleWhere((t) => t.series);
      expect(movie.title, 'Movie title');
      expect(series.title, 'Series title');
      expect(series.imdb, 'tt1234567');
      expect(series.tmdb, '54321');
      expect(series.verifiedImdb, isTrue);
      expect(series.verifiedTmdb, isTrue);
      expect(series.language, 'zh-CN');
      expect(series.year, '2024');
      expect(movie.filterFacets.categories, {MediaCategory.documentary});
      expect(movie.filterFacets.countryCodes, {'US'});
      expect(series.filterFacets.categories, {MediaCategory.animation});
      expect(series.filterFacets.countryCodes, {
        'JP',
      }); // explicit country, not zh-CN language
      expect(series.filterFacets.decade, 2020);
      expect(
        MediaFacetFilter(
          categories: {MediaCategory.animation},
          countries: {'JP'},
        ).matches(series.filterFacets),
        true,
      );
      expect(
        MediaFacetFilter(
          categories: {MediaCategory.animation},
          countries: {'JP'},
        ).matches(movie.filterFacets),
        false,
      );
      expect(series.orderedEpisodes.map((e) => e.season), [1, 2]);
      expect(series.orderedEpisodes.map((e) => e.episode), [2, 1]);
      expect(movie.poster, origin + '/dav/Film/poster.jpg');
      expect(series.poster, origin + '/dav/Show/poster.jpg');
      expect(await p.readSidecar(movie.poster!), [1, 2, 3]);
      expect(getCount, 3);
      await expectLater(
        p.readSidecar(origin + '/outside/poster.jpg'),
        throwsFormatException,
      );
      await expectLater(
        p.readSidecar('http://example.com/dav/poster.jpg'),
        throwsFormatException,
      );
      expect(p.isAuthorizedMediaPath(movie.episodes.single.path), isTrue);
      expect(
        p.isAuthorizedMediaPath('http://example.com/dav/film.mkv'),
        isFalse,
      );
      final restored = WebDavCatalog.fromJson(p.rootPath, catalog.toJson());
      expect(restored.fileCount, 3);
      expect(restored.pending, isEmpty);
      expect(restored.titles.length, 2);
      final oldSeries = restored.titles.values.singleWhere((t) => t.series);
      expect(oldSeries.imdb, 'tt1234567');
      expect(oldSeries.filterFacets.countryCodes, {'JP'});
      oldSeries.facets = null;
      // Simulate a v2 index from 0.2.19 with no inherited metadata.
      oldSeries.imdb = 'tt7654321';
      oldSeries.tmdb = '99999';
      oldSeries.verifiedImdb = false;
      oldSeries.verifiedTmdb = false;
      oldSeries.year = null;
      oldSeries.poster = null;
      final concurrent = p.listDirectory(origin + '/dav/Film/');
      final repaired = restored.repairTitle(p, oldSeries);
      expect((await concurrent).items.length, 1);
      expect(await repaired, isTrue);
      expect(oldSeries.imdb, 'tt1234567');
      expect(oldSeries.tmdb, '54321');
      expect(oldSeries.poster, origin + '/dav/Show/poster.jpg');
      expect(restored.fileCount, 3);
      final countBefore = restored.scanned;
      // Check a newly added episode without throwing away cards/progress.
      files['/dav/Show/第二季/']!.add(
        '/dav/Show/%E7%AC%AC%E4%BA%8C%E5%AD%A3/%E7%AC%AC%E4%B8%89%E9%9B%86.mkv',
      );
      restored.queueIncremental();
      expect(restored.titles.length, 2);
      // Resume incrementally after app restart while preserving pending refresh flags.
      await restored.step(p);
      final resumed = WebDavCatalog.fromJson(p.rootPath, restored.toJson());
      while (resumed.pending.isNotEmpty) {
        await resumed.step(p);
      }
      expect(resumed.errors, 0);
      expect(resumed.scanned, countBefore);
      expect(resumed.titles.length, 2);
      expect(resumed.fileCount, 4);
      expect(
        resumed.titles.values
            .singleWhere((t) => t.series)
            .orderedEpisodes
            .map((e) => e.episode),
        [2, 1, 3],
      );
      resumed.queueIncremental();
      while (resumed.pending.isNotEmpty) {
        await resumed.step(p);
      }
      expect(resumed.fileCount, 4);
    },
  );
}
