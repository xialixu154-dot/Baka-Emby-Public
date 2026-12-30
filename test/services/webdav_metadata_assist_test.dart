import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/storage/webdav_metadata_assist.dart';
import 'package:baka/storage/webdav_poster_disk_cache.dart';
import 'package:baka/storage/webdav_poster_lookup.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

class MetadataFixture implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  bool outage = false;
  bool directMatch = false;
  bool tmdb = false;
  bool tmdbAlias = false;
  bool aliasCandidate = false;
  bool aliasVerified = true;
  int aiCalls = 0;
  ResponseBody jsonResult(Object value, {int code = 200}) =>
      ResponseBody.fromString(
        jsonEncode(value),
        code,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    if (options.uri.host == 'api.deepseek.com') {
      aiCalls++;
      final request = options.data as Map;
      final messages = request['messages'] as List;
      final entries =
          (jsonDecode((messages.last as Map)['content'] as String)
                  as Map)['items']
              as List;
      final output = [
        for (final e in entries)
          {
            'id': (e as Map)['id'],
            'title': aliasCandidate
                ? 'Arrival'
                : e['title'].toString().split(' ')[0],
          },
      ];
      return jsonResult({
        'choices': [
          {
            'finish_reason': 'stop',
            'message': {
              'content': jsonEncode({'items': output}),
            },
          },
        ],
        'usage': {'total_tokens': 123},
      });
    }
    if (outage) return jsonResult({}, code: 503);
    if (options.uri.host == 'www.wikidata.org' && aliasCandidate) {
      if (options.uri.queryParameters['action'] == 'wbgetentities') {
        return jsonResult({
          'entities': {
            'Q1': {
              'labels': {
                'zh': {'value': aliasVerified ? '降临' : '其他影片'},
              },
              'aliases': {},
              'claims': {
                'P345': [
                  {
                    'mainsnak': {
                      'datavalue': {'value': 'tt2543164'},
                    },
                  },
                ],
              },
            },
          },
        });
      }
      final search = options.uri.queryParameters['search'];
      return jsonResult({
        'search': search == 'Arrival'
            ? [
                {'id': 'Q1', 'label': 'Arrival'},
              ]
            : [],
      });
    }
    if (options.uri.host == 'v3-cinemeta.strem.io') {
      if (aliasCandidate && options.uri.path.endsWith('tt2543164.json')) {
        return jsonResult({
          'meta': {
            'id': 'tt2543164',
            'name': 'Arrival',
            'type': 'movie',
            'releaseInfo': '2016',
            'poster': 'https://images.metahub.space/poster/small/tt2543164/img',
          },
        });
      }
      if (directMatch || options.uri.path.endsWith('Interstellar.json')) {
        return jsonResult({
          'metas': [
            {
              'id': 'tt0816692',
              'name': 'Interstellar',
              'type': 'movie',
              'releaseInfo': '2014',
              'poster': 'https://images.metahub.space/poster/test/img',
            },
          ],
        });
      }
      return jsonResult({'metas': []});
    }
    if (options.uri.host == 'api.bgm.tv') return jsonResult({'data': []});
    if (options.uri.host == 'api.themoviedb.org' && tmdb) {
      final row = {
        'id': 123,
        'title': tmdbAlias ? '星際效應' : '星际穿越',
        'original_title': 'Interstellar',
        'release_date': '2014-11-07',
        'poster_path': '/real.jpg',
        'overview': '经验证的测试简介',
        'genres': [
          {'name': '纪录片'},
        ],
        'production_countries': [
          {'iso_3166_1': 'US'},
        ],
        'origin_country': ['JP'],
        'adult': false,
        'external_ids': {'imdb_id': 'tt0816692'},
        if (tmdbAlias)
          'alternative_titles': {
            'titles': [
              {'title': '星际穿越'},
            ],
          },
      };
      if (options.uri.path.contains('/search/'))
        return jsonResult({
          'results': [row],
          'total_pages': 1,
        });
      return jsonResult(row);
    }
    if (options.uri.host == 'image.tmdb.org')
      return ResponseBody.fromBytes(
        [1, 2, 3],
        200,
        headers: {
          Headers.contentTypeHeader: ['image/jpeg'],
        },
      );
    return jsonResult({}, code: 404);
  }

  @override
  void close({bool force = false}) {}
}

void noLog(String stage, String result, {int? status, int? ms}) {}
DeepSeekMetadataAssist helper(
  MetadataFixture fixture,
  Map<String, String> cache, {
  int limit = 10000,
}) => DeepSeekMetadataAssist(
  token: 'fixture-token',
  client: Dio()..httpClientAdapter = fixture,
  readCache: (k) => cache[k],
  writeCache: (k, v) async {
    cache[k] = v;
  },
  diagnostic: noLog,
  dailyLimit: limit,
  delay: const Duration(milliseconds: 10),
);

void main() {
  test(
    'durable posters survive 512 threshold and legacy temp cache removal',
    () async {
      final dir = await Directory.systemTemp.createTemp('durable-art');
      addTearDown(() => dir.delete(recursive: true));
      final oldDir = Directory('${dir.path}/temp');
      final newDir = Directory('${dir.path}/documents');
      await WebDavPosterDiskCache(
        oldDir,
      ).write('original', Uint8List.fromList([1, 2, 3]));
      final disk = WebDavPosterDiskCache(
        newDir,
        legacyDirectory: oldDir,
        byteLimit: null,
        fileLimit: null,
      );
      await disk.migrateLegacy();
      for (var i = 0; i < 520; i++) {
        await disk.write('art-$i', Uint8List.fromList([4, 5, 6]));
      }
      await oldDir.delete(recursive: true);
      final reopened = WebDavPosterDiskCache(
        newDir,
        byteLimit: null,
        fileLimit: null,
      );
      expect(await reopened.read('original'), [1, 2, 3]);
      expect(await reopened.read('art-0'), [4, 5, 6]);
      expect(await reopened.read('art-519'), [4, 5, 6]);
      expect(await newDir.list().length, 521);
    },
  );

  test(
    'TMDB alternative title is independently verified on details endpoint',
    () async {
      final f = MetadataFixture()
        ..tmdb = true
        ..tmdbAlias = true;
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        tmdbToken: 'fixture-token',
      );
      addTearDown(lookup.dispose);
      final result = await lookup.lookup(
        title: '星际穿越',
        series: false,
        year: '2014',
      );
      expect(result?.verifiedTmdb, '123');
      expect(
        f.requests.any(
          (r) =>
              r.uri.queryParameters['append_to_response']?.contains(
                'alternative_titles',
              ) ==
              true,
        ),
        true,
      );
    },
  );

  test(
    'clean title misses do not waste AI tokens on a candidate that cannot change',
    () async {
      final f = MetadataFixture(), cache = <String, String>{};
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        assist: helper(f, cache),
      );
      addTearDown(lookup.dispose);
      expect(await lookup.lookup(title: 'Unknown Film', series: false), isNull);
      expect(f.aiCalls, 0);
    },
  );

  test(
    'AI alternate language is independently verified against original title',
    () async {
      final f = MetadataFixture()..aliasCandidate = true;
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        assist: helper(f, <String, String>{}),
      );
      addTearDown(lookup.dispose);
      final match = await lookup.lookup(
        title: '降临',
        series: false,
        year: '2016',
      );
      expect(match?.verifiedImdb, 'tt2543164');
      expect(f.aiCalls, 1);
    },
  );
  test(
    'AI alternate language with unrelated source title is rejected',
    () async {
      final f = MetadataFixture()
        ..aliasCandidate = true
        ..aliasVerified = false;
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        assist: helper(f, <String, String>{}),
      );
      addTearDown(lookup.dispose);
      expect(
        await lookup.lookup(title: '降临', series: false, year: '2016'),
        isNull,
      );
      expect(f.aiCalls, 1);
    },
  );
  test(
    'AI sends only safe batched titles, dedups and caches, then records real usage',
    () async {
      final fixture = MetadataFixture(), cache = <String, String>{};
      final ai = helper(fixture, cache);
      addTearDown(ai.dispose);
      const first = MetadataCandidate('Interstellar 1080p', '2014', false);
      const second = MetadataCandidate('Arrival 720p', '2016', false);
      final results = await Future.wait([
        ai.suggest(first),
        ai.suggest(first),
        ai.suggest(second),
      ]);
      expect(results, ['Interstellar', 'Interstellar', 'Arrival']);
      expect(fixture.aiCalls, 1);
      final payload = fixture.requests.single.data as Map;
      expect(payload['model'], 'deepseek-flash');
      expect(payload['thinking'], {'type': 'disabled'});
      final rows =
          (jsonDecode((payload['messages'] as List).last['content'] as String)
                  as Map)['items']
              as List;
      expect(rows.length, 2);
      expect(rows.first.keys.toSet(), {'id', 'title', 'year', 'type'});
      expect(await ai.suggest(first), 'Interstellar');
      expect(fixture.aiCalls, 1);
      expect(DeepSeekMetadataAssist.usageOf((k) => cache[k]).actual, 123);
      expect(
        await ai.suggest(
          const MetadataCandidate('C:/private/Film.mkv', null, false),
        ),
        isNull,
      );
      expect(fixture.aiCalls, 1);
      expect(cache.keys.any((k) => k.contains('Interstellar')), isFalse);
    },
  );
  test('AI budget and unsafe/invented candidate protections', () async {
    final f = MetadataFixture(), cache = <String, String>{};
    final ai = helper(f, cache, limit: 1000);
    addTearDown(ai.dispose);
    expect(
      await ai.suggest(
        const MetadataCandidate('Interstellar 1080p', '2014', false),
      ),
      isNull,
    );
    expect(f.aiCalls, 0);
    expect(
      DeepSeekMetadataAssist.accepts(
        const MetadataCandidate('Matrix Reloaded 1080p', '2003', false),
        'Matrix',
      ),
      isFalse,
    );
    expect(
      DeepSeekMetadataAssist.accepts(
        const MetadataCandidate('The Matrix WEB-DL 1080p', '1999', false),
        'The Matrix',
      ),
      isTrue,
    );
    expect(
      DeepSeekMetadataAssist.accepts(
        const MetadataCandidate('Interstellar 1080p', '2014', false),
        'https://example.com/movie',
      ),
      isFalse,
    );
  });
  test(
    'AI only after ordinary provider miss; recovered candidate is verified by ordinary provider',
    () async {
      final f = MetadataFixture(), cache = <String, String>{};
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        assist: helper(f, cache),
      );
      addTearDown(lookup.dispose);
      expect(
        (await lookup.lookup(
          title: 'Interstellar 1080p',
          series: false,
          year: '2014',
        ))?.verifiedImdb,
        'tt0816692',
      );
      expect(f.aiCalls, 1);
      final direct = await lookup.lookup(
        title: 'Interstellar',
        series: false,
        year: '2014',
      );
      expect(direct?.id, 'tt0816692');
      expect(f.aiCalls, 1);
    },
  );
  test(
    'offline and explicit manual search do not cause billable AI calls',
    () async {
      final f = MetadataFixture()..outage = true, cache = <String, String>{};
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        assist: helper(f, cache),
      );
      addTearDown(lookup.dispose);
      expect(
        await lookup.lookup(title: 'Interstellar 1080p', series: false),
        isNull,
      );
      expect(f.aiCalls, 0);
      f.outage = false;
      expect(
        await lookup.lookup(
          title: 'Arrival 720p',
          series: false,
          allowAi: false,
        ),
        isNull,
      );
      expect(f.aiCalls, 0);
    },
  );
  test(
    'lazy synopsis requests only verified title ID, no search or AI',
    () async {
      final f = MetadataFixture()..tmdb = true;
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        tmdbToken: 'fixture-read-token',
      );
      addTearDown(lookup.dispose);
      expect(
        await lookup.verifiedSynopsis(series: false, title: 'Unverified'),
        isNull,
      );
      expect(f.requests, isEmpty);
      expect(
        await lookup.verifiedSynopsis(
          series: false,
          title: 'Interstellar',
          year: '2014',
          tmdb: '123',
        ),
        '经验证的测试简介',
      );
      expect(f.requests.map((r) => r.uri.path).toList(), ['/3/movie/123']);
      expect(
        await lookup.verifiedSynopsis(
          series: false,
          title: 'Wrong',
          year: '2014',
          tmdb: '456',
        ),
        isNull,
      );
      expect(f.aiCalls, 0);
      expect(f.requests.every((r) => r.uri.host == 'api.themoviedb.org'), true);
      final roundTrip = PosterMatch.fromJson(
        const PosterMatch('x', 'TMDB', '123', synopsis: '简介').toJson(),
      );
      expect(roundTrip.synopsis, '简介');
    },
  );
  test(
    'TMDB strict exact names/type/year, bearer restricted to official API only',
    () async {
      final f = MetadataFixture()..tmdb = true;
      final lookup = WebDavPosterLookup(
        client: Dio()..httpClientAdapter = f,
        tmdbToken: 'fixture-read-token',
      );
      addTearDown(lookup.dispose);
      final match = await lookup.lookup(
        title: 'Interstellar',
        series: false,
        year: '2014',
      );
      expect(match?.verifiedTmdb, '123');
      expect(match?.facets?.countryCodes, {'US'});
      expect(match?.facets?.genres, {'纪录片'});
      expect(match?.verifiedImdb, 'tt0816692');
      expect(f.requests.any((r) => r.uri.path == '/3/movie/123'), isTrue);
      expect(await lookup.image(match!.url), [1, 2, 3]);
      expect(
        f.requests
            .where((r) => r.uri.host == 'api.themoviedb.org')
            .every(
              (r) => r.headers.values.contains('Bearer fixture-read-token'),
            ),
        isTrue,
      );
      expect(
        f.requests
            .where((r) => r.uri.host != 'api.themoviedb.org')
            .any((r) => r.headers.values.contains('Bearer fixture-read-token')),
        isFalse,
      );
      final row = {
        'id': 1,
        'title': 'Same',
        'release_date': '2020-01-01',
        'poster_path': '/x.jpg',
      };
      expect(
        WebDavPosterLookup.selectTmdb(
          [
            row,
            {...row, 'id': 2},
          ],
          title: 'Same',
          series: false,
        ),
        isNull,
      );
      expect(
        WebDavPosterLookup.selectTmdb(
          [row],
          title: 'Same',
          series: false,
          year: '2021',
        ),
        isNull,
      );
      expect(
        WebDavPosterLookup.selectTmdb([row], title: 'Same', series: true),
        isNull,
      );
    },
  );
  test(
    'explicit season suffixes derive the base title only for series metadata',
    () {
      expect(WebDavPosterLookup.seasonalName('三体 第二季'), ('三体', 2));
      expect(WebDavPosterLookup.seasonalName('Show Season 12'), ('Show', 12));
      expect(WebDavPosterLookup.seasonalName('陈情令 第十二季'), ('陈情令', 12));
      expect(WebDavPosterLookup.seasonalName('电影 第二部'), isNull);
      expect(WebDavPosterLookup.seasonalName('Interstellar 2'), isNull);
    },
  );
  test(
    'bounded persistent poster cache evicts oldest and does not save raw keys',
    () async {
      final dir = await Directory.systemTemp.createTemp('poster-test');
      addTearDown(() => dir.delete(recursive: true));
      final one = WebDavPosterDiskCache(dir, fileLimit: 2, byteLimit: 12);
      for (final key in ['a', 'b', 'c']) {
        await one.write(key, Uint8List(6));
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await one.read('a'), isNull);
      expect((await WebDavPosterDiskCache(dir).read('c'))?.length, 6);
      expect((await dir.list().toList()).length, 2);
      expect(
        (await dir.list().toList()).every(
          (f) => RegExp(r'[0-9a-f]{64}\.poster$').hasMatch(f.path),
        ),
        isTrue,
      );
    },
  );
}
