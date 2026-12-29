import 'dart:io';
import 'dart:convert';

import 'package:baka/core/app_storage.dart';
import 'package:baka/playback/data/cross_source_history.dart';
import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const series = 'imdb:series:tt1234567';
const tmdb = 'tmdb:series:42';
const length = Duration(minutes: 40);

PlaybackRequest route(
  String source,
  String work,
  List<String?> keys, {
  List<String>? aliases,
  String? edition,
  int index = 0,
  String scope = 'account-private',
}) => PlaybackRequest(
  source: source,
  episodeIndex: index,
  episodes: [
    for (var i = 0; i < keys.length; i++)
      PlaybackEpisode(
        title: 'Episode $i',
        lines: ['https://private.example/path?credential=secret-$i'],
      ),
  ],
  metadata: {
    'title': 'Same title regardless of identifier',
    'historyWorkId': work,
    'historyWorkIds': ?aliases,
    'historyEpisodeKeys': keys,
    'historyEdition': ?edition,
    'historyRouteScope': scope,
  },
);

void main() {
  late Directory directory;
  const history = CrossSourceHistory();
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('baka-cross-history-');
    Hive.init(directory.path);
    await Hive.openBox<Map>(AppStorage.videoProgressBoxName);
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });
  Future<void> record(
    PlaybackRequest request,
    int time, {
    Duration position = const Duration(minutes: 12),
    Duration duration = length,
    String key = 'https://private.example/path?credential=secret',
  }) => history.save(
    request: request,
    videoKey: key,
    position: position,
    duration: duration,
    updatedAt: time,
  );
  CrossSourceResume? resume(
    PlaybackRequest request, {
    String key = 'other-private-source',
  }) => history.resume(request: request, videoKey: key);

  test('verified series aliases preserve season and correct reordered index; survive app reopen', () async {
    final a = route(
      '_local',
      series,
      ['s1e2', 's2e1', 's2e2'],
      aliases: [series, tmdb],
      index: 1,
    );
    await record(a, 100);
    final b = route('emby', tmdb, ['s2e2', 's1e2', 's2e1'], index: 2);
    expect(history.getResumeIndex(b), 2);
    expect(resume(b)?.positionFor(length), const Duration(minutes: 12));
    await Hive.close();
    Hive.init(directory.path);
    await Hive.openBox<Map>(AppStorage.videoProgressBoxName);
    expect(history.getResumeIndex(b), 2);
    expect(resume(b)?.positionFor(length), const Duration(minutes: 12));
    final dump = jsonEncode([
      AppStorage.videoProgressBox.keys.toList(),
      AppStorage.videoProgressBox.values.toList(),
    ]);
    for (final secret in [
      'private.example',
      'credential=',
      'account-private',
      'secret-',
    ]) {
      expect(dump.contains(secret), isFalse);
    }
  });
  test(
    'incorrect titles, season, missing and duplicate episode ids never share',
    () async {
      final a = route('_local', series, ['s2e1']);
      await record(a, 100);
      for (final b in [
        route('emby', 'imdb:series:tt7654321', ['s2e1']),
        route('emby', series, ['s1e1']),
        route('emby', series, [null]),
        route('emby', series, ['s2e1', 's2e1']),
        route('emby', 'imdb:movie:tt1234567', ['movie']),
        route('emby', 'title:identical', ['s2e1']),
      ]) {
        expect(history.getResumeIndex(b), isNull);
        expect(resume(b), isNull);
      }
    },
  );
  test(
    'conflicting provider ids fail closed; only known bridges merge',
    () async {
      final a = route('_local', series, ['s2e1'], aliases: [series, tmdb]);
      await record(a, 100);
      final contradictory = route(
        'emby',
        tmdb,
        ['s2e1'],
        aliases: [tmdb, 'imdb:series:tt7654321'],
      );
      expect(history.getResumeIndex(contradictory), isNull);
      expect(resume(contradictory), isNull);
      final invalid = route(
        'emby',
        series,
        ['s2e1'],
        aliases: [series, 'imdb:series:tt7654321'],
      );
      expect(CrossSourceIdentity.fromRequest(invalid), isNull);
      expect(resume(invalid), isNull);
      final byTmdb = route('emby', tmdb, ['s2e1']);
      expect(resume(byTmdb)?.positionFor(length), const Duration(minutes: 12));
    },
  );
  test('runtime duration and edition guard cross-source seeks', () async {
    final a = route('_local', series, ['s2e1'], edition: 'Extended');
    await record(a, 100);
    final b = route('emby', series, ['s2e1'], edition: 'extended');
    final candidate = resume(b)!;
    expect(candidate.positionFor(Duration.zero), isNull);
    expect(
      candidate.positionFor(length + const Duration(milliseconds: 2000)),
      const Duration(minutes: 12),
    );
    expect(
      candidate.positionFor(length + const Duration(milliseconds: 2001)),
      isNull,
    );
    expect(candidate.positionFor(const Duration(minutes: 45)), isNull);
    expect(resume(route('emby', series, ['s2e1'])), isNull);
    expect(
      resume(route('emby', series, ['s2e1'], edition: 'theatrical')),
      isNull,
    );
  });
  test(
    'exact route wins over old rival, newer rewind beats old progress',
    () async {
      final a = route('_local', series, ['s2e1']);
      final b = route('_local', series, ['s2e1'], scope: 'second-account');
      await record(a, 100, key: 'same-url');
      await record(
        b,
        200,
        key: 'same-url',
        position: const Duration(minutes: 15),
      );
      expect(resume(b, key: 'same-url'), isNull);
      expect(
        history.exact(request: b, videoKey: 'same-url')?.positionMs,
        15 * 60000,
      );
      expect(
        resume(a, key: 'same-url')?.positionFor(length),
        const Duration(minutes: 15),
      );
      await record(a, 300, key: 'same-url', position: Duration.zero);
      expect(resume(b, key: 'same-url')?.positionFor(length), Duration.zero);
      expect(history.exact(request: a, videoKey: 'same-url')?.positionMs, 0);
    },
  );
  test(
    'multiple cuts on one verified work retain their own compatible positions',
    () async {
      final first = route('_local', series, ['s2e1']);
      final second = route('emby', series, ['s2e1']);
      final target = route('third', series, ['s2e1']);
      await record(
        first,
        100,
        key: 'first',
        duration: length,
        position: const Duration(minutes: 5),
      );
      await record(
        second,
        200,
        key: 'second',
        duration: const Duration(minutes: 45),
        position: const Duration(minutes: 9),
      );
      final candidate = resume(target)!;
      expect(candidate.positionFor(length), const Duration(minutes: 5));
      expect(
        candidate.positionFor(const Duration(minutes: 45)),
        const Duration(minutes: 9),
      );
      expect(candidate.positionFor(const Duration(minutes: 50)), isNull);
    },
  );
  test(
    'movie and anime identifiers do not mingle even if title/number match',
    () async {
      final movie = route('_local', 'imdb:movie:tt1234567', ['movie']);
      await record(movie, 100);
      expect(
        resume(route('emby', 'imdb:movie:tt1234567', ['movie']))
            ?.positionFor(length),
        const Duration(minutes: 12),
      );
      final seriesSame = route('emby', series, ['s1e1']);
      expect(resume(seriesSame), isNull);
      final anime = PlaybackRequest(
        source: 'adapter',
        episodes: const [
          PlaybackEpisode(title: 'EP 1', lines: ['a']),
        ],
        metadata: const {
          'bgmId': 42,
          'title': 'Same title regardless of identifier',
        },
      );
      await record(anime, 200, key: 'anime');
      expect(resume(seriesSame), isNull);
      final anime2 = PlaybackRequest(
        source: 'other',
        episodes: const [
          PlaybackEpisode(title: 'EP 1', lines: ['b']),
        ],
        metadata: const {'bgmId': 42, 'title': 'Renamed'},
      );
      expect(resume(anime2)?.positionFor(length), const Duration(minutes: 12));
    },
  );
}
