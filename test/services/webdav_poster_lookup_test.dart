import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_poster_lookup.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> movie(
  String id,
  String name,
  String year, {
  String host = 'images.metahub.space',
}) => {
  'id': id,
  'type': 'movie',
  'name': name,
  'releaseInfo': year,
  'poster': 'https://' + host + '/poster/small/' + id + '/img',
};

class FixtureAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    if (options.uri.host == 'v3-cinemeta.strem.io') {
      return ResponseBody.fromString(
        jsonEncode(
          options.uri.path.startsWith('/meta/')
              ? {'meta': movie('tt0816692', 'Interstellar', '2014')}
              : {
                  'metas': [movie('tt0816692', 'Interstellar', '2014')],
                },
        ),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    if (options.uri.host == 'images.metahub.space') {
      return ResponseBody.fromBytes(
        [255, 216, 255, 217],
        200,
        headers: {
          Headers.contentTypeHeader: ['image/jpeg'],
        },
      );
    }
    return ResponseBody.fromString('{}', 404);
  }

  @override
  void close({bool force = false}) {}
}

class FailureAdapter extends FixtureAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (options.uri.host == 'v3-cinemeta.strem.io') {
      return ResponseBody.fromString(
        '{}',
        503,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    if (options.uri.host == 'api.bgm.tv') {
      return ResponseBody.fromString(
        jsonEncode({
          'data': [
            {
              'id': 10,
              'type': 2,
              'name': 'Frieren',
              'name_cn': '葬送的芙莉莲',
              'date': '2023-09-29',
              'nsfw': false,
              'images': {'medium': 'https://lain.bgm.tv/pic/m/image.jpg'},
            },
          ],
        }),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    return ResponseBody.fromString('{}', 404);
  }
}

class RedirectFixture extends FixtureAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (options.uri.path.contains('/small/')) {
      requests.add(options);
      return ResponseBody.fromString(
        '',
        307,
        headers: {
          'location': ['https://unknown.invalid/private'],
        },
      );
    }
    return super.fetch(options, stream, cancel);
  }
}

class ActualTitleFixture extends FixtureAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    final id = options.uri.pathSegments.last.replaceAll('.json', '');
    final titles = {
      'tt20752228': ('Eternally Younger Than Those Idiots', '2021'),
      'tt1935859': ("Miss Peregrine's Home for Peculiar Children", '2016'),
      'tt0059029': ('The Enchanting Shadow', '1960'),
    };
    if (options.uri.host == 'v3-cinemeta.strem.io' && id == 'tt0059029') {
      requests.add(options);
      return ResponseBody.fromString(
        '',
        307,
        headers: {
          'location': [
            'https://cinemeta-live.strem.io/meta/movie/tt0059029.json',
          ],
        },
      );
    }
    final title = titles[id];
    if (title != null) {
      requests.add(options);
      return ResponseBody.fromString(
        jsonEncode({
          'meta': movie(
            id,
            title.$1,
            title.$2,
            host: id == 'tt0059029'
                ? 'live.metahub.space'
                : 'images.metahub.space',
          ),
        }),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    return super.fetch(options, stream, cancel);
  }
}

class CooldownFixture extends FixtureAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (options.uri.host == 'www.wikidata.org') {
      requests.add(options);
      return ResponseBody.fromString(
        '{}',
        429,
        headers: {
          'retry-after': ['120'],
        },
      );
    }
    if (options.uri.host == 'v3-cinemeta.strem.io' ||
        options.uri.host == 'api.bgm.tv') {
      requests.add(options);
      return ResponseBody.fromString(
        options.uri.host == 'v3-cinemeta.strem.io'
            ? '{"metas":[]}'
            : '{"data":[]}',
        200,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }
    return super.fetch(options, stream, cancel);
  }
}

class NetflixFixture extends FixtureAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (options.uri.path == '/meta/series/tt13016388.json') {
      requests.add(options);
      if (requests.where((r) => r.uri.path == options.uri.path).length == 1) {
        return ResponseBody.fromString(
          '',
          307,
          headers: {
            'location': ['/meta/series/tt13016388.json?redirect=1'],
          },
        );
      }
      return ResponseBody.fromString(
        jsonEncode({
          'meta': {
            'id': 'tt13016388',
            'type': 'series',
            'name': '3 Body Problem',
            'releaseInfo': '2024',
            'poster':
                'https://images.metahub.space/poster/small/tt13016388/img',
          },
        }),
        200,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }
    return super.fetch(options, stream, cancel);
  }
}

class _OfflineMetadataFixture extends FixtureAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    throw DioException(
      requestOptions: options,
      type: DioExceptionType.connectionTimeout,
    );
  }
}

class _EmptyMetadataFixture extends FixtureAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      jsonEncode(
        options.uri.host == 'api.bgm.tv' ? {'data': []} : {'metas': []},
      ),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }
}

class SplitNetworkFixture extends FixtureAdapter {
  SplitNetworkFixture({this.conflict = false});
  final bool conflict;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (options.uri.host == 'api.themoviedb.org') {
      requests.add(options);
      if (!conflict) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionTimeout,
        );
      }
      return ResponseBody.fromString(
        jsonEncode({
          'id': 157336,
          'title': 'Interstellar',
          'release_date': '2014-11-07',
          'poster_path': '/fixture.jpg',
          'external_ids': {'imdb_id': 'tt9999999'},
        }),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }
    return super.fetch(options, stream, cancel);
  }
}

void main() {
  test(
    'dual verified IDs recover via exact IMDb when TMDB times out',
    () async {
      final adapter = SplitNetworkFixture();
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = adapter,
        tmdbToken: 'fixture',
      );
      addTearDown(lookup.dispose);
      final result = await lookup.lookupResult(
        title: '星际穿越',
        series: false,
        year: '2014',
        imdb: 'tt0816692',
        tmdb: '157336',
      );
      expect(result.state, PosterLookupState.matched);
      expect(result.match?.verifiedImdb, 'tt0816692');
      expect(result.match?.verifiedTmdb, isNull);
      expect(adapter.requests.map((r) => r.uri.host), [
        'api.themoviedb.org',
        'v3-cinemeta.strem.io',
      ]);
      expect(adapter.requests.last.uri.path, '/meta/movie/tt0816692.json');
      expect(adapter.requests.last.headers['Authorization'], isNull);
    },
  );

  test(
    'reachable TMDB reports conflicting IDs: never substitute by title',
    () async {
      final adapter = SplitNetworkFixture(conflict: true);
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = adapter,
        tmdbToken: 'fixture',
      );
      addTearDown(lookup.dispose);
      final result = await lookup.lookupResult(
        title: '星际穿越',
        series: false,
        year: '2014',
        imdb: 'tt0816692',
        tmdb: '157336',
      );
      expect(result.match, isNull);
      expect(adapter.requests.map((r) => r.uri.host), ['api.themoviedb.org']);
    },
  );

  test(
    'timeouts and provider cooldown are deferred, never a real no-match',
    () async {
      final adapter = _OfflineMetadataFixture();
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = adapter,
        tmdbToken: 'fixture',
      );
      addTearDown(lookup.dispose);
      final first = await lookup.lookupResult(
        title: 'Interstellar',
        series: false,
      );
      expect(first.state, PosterLookupState.deferred);
      expect(first.match, isNull);
      final count = adapter.requests.length;
      final second = await lookup.lookupResult(
        title: 'Another Film',
        series: false,
      );
      expect(second.state, PosterLookupState.deferred);
      expect(adapter.requests.length, count);
      expect(WebDavPosterLookup.diagnostics.last, endsWith('match deferred'));
    },
  );

  test('successful empty responses produce confirmed no-match', () async {
    final lookup = WebDavPosterLookup(
      client: Dio()..httpClientAdapter = _EmptyMetadataFixture(),
    );
    addTearDown(lookup.dispose);
    final result = await lookup.lookupResult(
      title: 'Not a real title',
      series: false,
    );
    expect(result.state, PosterLookupState.noMatch);
    expect(result.match, isNull);
  });

  test(
    'a concurrent successful match is not contaminated by another attempt',
    () async {
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = FixtureAdapter(),
      );
      addTearDown(lookup.dispose);
      final results = await Future.wait([
        lookup.lookupResult(title: 'Interstellar', year: '2014', series: false),
        lookup.lookupResult(title: 'Unknown film', series: false),
      ]);
      expect(results.first.state, PosterLookupState.matched);
      expect(results.first.match?.id, 'tt0816692');
      expect(results.last.match, isNull);
    },
  );

  test(
    'actual Chinese film names and old adaptation preserve exact year; official Cinemeta redirect',
    () async {
      final f = ActualTitleFixture();
      final lookup = WebDavPosterLookup(client: Dio()..httpClientAdapter = f);
      addTearDown(lookup.dispose);
      for (final row in [
        ('你永远比那些家伙年轻', '2021', 'tt20752228'),
        ('佩小姐的奇幻城堡', '2016', 'tt1935859'),
        ('倩女幽魂', '1960', 'tt0059029'),
      ]) {
        expect(
          (await lookup.lookup(
            title: row.$1,
            series: false,
            year: row.$2,
          ))?.verifiedImdb,
          row.$3,
        );
      }
      expect(
        f.requests.any((r) => r.uri.host == 'cinemeta-live.strem.io'),
        true,
      );
      expect(
        WebDavPosterLookup.allowedImage(
          'https://live.metahub.space/poster/small/tt0059029/img',
        ),
        true,
      );
      expect(
        (await lookup.lookup(
          title: '倩女幽魂',
          series: false,
          year: '1987',
        ))?.verifiedImdb,
        isNot('tt0059029'),
      );
    },
  );

  test(
    'explicit Netflix Chinese edition resolves only its canonical series through a same-origin redirect',
    () async {
      final adapter = NetflixFixture();
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = adapter,
      );
      addTearDown(lookup.dispose);
      final match = await lookup.lookup(title: '三体奈飞版', series: true);
      expect(match?.verifiedImdb, 'tt13016388');
      expect(match?.year, '2024');
      expect(adapter.requests.length, 2);
      expect(
        adapter.requests.every((r) => r.uri.host == 'v3-cinemeta.strem.io'),
        true,
      );
    },
  );
  test(
    'unrecognized image redirect uses only approved alternate size',
    () async {
      final adapter = RedirectFixture();
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = adapter,
      );
      addTearDown(lookup.dispose);
      expect(
        await lookup.image(
          'https://images.metahub.space/poster/small/tt0816692/img',
        ),
        [255, 216, 255, 217],
      );
      expect(adapter.requests.map((r) => r.uri.host).toSet(), {
        'images.metahub.space',
      });
      expect(adapter.requests.last.uri.path, '/poster/medium/tt0816692/img');
    },
  );
  test('cooldown prevents subsequent Wikidata calls', () async {
    final adapter = CooldownFixture();
    final lookup = WebDavPosterLookup(
      client: Dio()..httpClientAdapter = adapter,
    );
    addTearDown(lookup.dispose);
    await Future.wait([
      lookup.lookup(title: '三体', series: true),
      lookup.lookup(title: '流浪地球', series: false),
      lookup.lookup(title: '繁花', series: true),
    ]);
    expect(
      adapter.requests.where((r) => r.uri.host == 'www.wikidata.org').length,
      1,
    );
  });

  test(
    'fixed public poster test records both metadata and image success',
    () async {
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = FixtureAdapter(),
      );
      addTearDown(lookup.dispose);
      expect(await lookup.testKnownPoster(), [255, 216, 255, 217]);
      expect(
        WebDavPosterLookup.diagnostics.any(
          (v) => v.contains('selfTest complete'),
        ),
        isTrue,
      );
      expect(
        WebDavPosterLookup.diagnostics.any((v) => v.contains('tt0816692')),
        isFalse,
      );
    },
  );
  test(
    'a failed provider does not prevent independent Bangumi match',
    () async {
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = FailureAdapter(),
      );
      addTearDown(lookup.dispose);
      final result = await lookup.lookup(
        title: '葬送的芙莉莲',
        series: true,
        year: '2023',
      );
      expect(result?.source, 'Bangumi');
      expect(
        WebDavPosterLookup.diagnostics.any(
          (v) => v.contains('Cinemeta badResponse HTTP 503'),
        ),
        isTrue,
      );
      expect(
        WebDavPosterLookup.diagnostics.any((v) => v.contains('葬送的芙莉莲')),
        isFalse,
      );
    },
  );

  test(
    'complete metadata and poster request use only the cleaned title and public image URL',
    () async {
      final adapter = FixtureAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final lookup = WebDavPosterLookup(client: dio);
      addTearDown(lookup.dispose);
      final match = await lookup.lookup(
        title: 'Interstellar (2014)',
        series: false,
        year: '2014',
      );
      expect(match?.id, 'tt0816692');
      expect(await lookup.image(match!.url), [255, 216, 255, 217]);
      expect(adapter.requests.length, 2);
      expect(
        adapter.requests.first.uri.path,
        '/catalog/movie/top/search=Interstellar.json',
      );
      expect(adapter.requests.last.uri.host, 'images.metahub.space');
      expect(
        adapter.requests.any(
          (r) => r.headers.keys.any((k) => k.toLowerCase() == 'authorization'),
        ),
        isFalse,
      );
    },
  );
  test(
    'exact title and year choose real poster and do not accept unrelated or foreign image origin',
    () {
      final rows = [
        movie('tt0816692', 'Interstellar', '2014'),
        movie('tt5083736', 'Interstellar Wars', '2016'),
      ];
      expect(
        WebDavPosterLookup.selectCinemeta(
          rows,
          title: 'Interstellar (2014)',
          series: false,
          year: '2014',
        )?.id,
        'tt0816692',
      );
      expect(
        WebDavPosterLookup.selectCinemeta(
          rows,
          title: 'Interstellar',
          series: false,
          year: '2025',
        ),
        isNull,
      );
      expect(
        WebDavPosterLookup.selectCinemeta(
          rows,
          title: 'Interstellar',
          series: true,
        ),
        isNull,
      );
      expect(
        WebDavPosterLookup.selectCinemeta(
          [
            movie('tt0000001', 'Same', '2020'),
            movie('tt0000002', 'Same', '2021'),
          ],
          title: 'Same',
          series: false,
        ),
        isNull,
      );
      expect(
        WebDavPosterLookup.selectCinemeta(
          [movie('tt0816692', 'Interstellar', '2014', host: 'evil.example')],
          title: 'Interstellar',
          series: false,
        ),
        isNull,
      );
      expect(
        WebDavPosterLookup.allowedImage(
          'http://images.metahub.space/poster/small/x/img',
        ),
        isFalse,
      );
      expect(
        WebDavPosterLookup.allowedImage(
          'https://images.metahub.space.evil.example/poster/img',
        ),
        isFalse,
      );
      expect(WebDavPosterLookup.validTitle('001'), isFalse);
      expect(WebDavPosterLookup.validTitle('001【公众号：资源分享】'), isFalse);
    },
  );
  test('Chinese anime exact title and public image origin', () {
    final rows = [
      {
        'id': 123,
        'type': 2,
        'name': '葬送のフリーレン',
        'name_cn': '葬送的芙莉莲',
        'date': '2023-09-29',
        'nsfw': false,
        'images': {'medium': 'https://lain.bgm.tv/pic/cover/m/test.jpg'},
      },
    ];
    expect(
      WebDavPosterLookup.selectBangumi(rows, title: '葬送的芙莉莲', year: '2023')?.id,
      '123',
    );
    expect(
      WebDavPosterLookup.selectBangumi(rows, title: '葬送的芙莉莲', year: '2024'),
      isNull,
    );
    expect(WebDavPosterLookup.selectBangumi(rows, title: '芙莉莲'), isNull);
  });
  test(
    'file recognition filters junk and extracts clean titles, IMDb from NFO',
    () {
      expect(WebDavCatalog.isJunk('00 导读'), isTrue);
      expect(WebDavCatalog.isJunk('001 【公众号：阿白随手盘】'), isTrue);
      expect(WebDavCatalog.titleUsable('001'), isFalse);
      expect(
        WebDavCatalog.normalTitle('Interstellar.2014.2160p.BluRay'),
        'Interstellar',
      );
      expect(
        WebDavCatalog.parseNfo(
          '<movie><title>星际穿越</title><uniqueid type="imdb">tt0816692</uniqueid><year>2014</year></movie>',
        ).imdb,
        'tt0816692',
      );
    },
  );
}
