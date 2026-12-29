import 'dart:io';

import 'package:baka/core/app_storage.dart';
import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_history.dart';
import 'package:baka/playback/data/cross_source_history.dart';
import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hive/hive.dart';

void main() {
  late Directory temp;
  late EmbyHistory history;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    history = EmbyHistory(
      prefs,
      EmbyAccount(
        Uri.parse('https://fixture.example'),
        'u',
        'name',
        'token',
        'device',
      ),
    );
    temp = await Directory.systemTemp.createTemp('baka-emby-cross-');
    Hive.init(temp.path);
    await Hive.openBox<Map>(AppStorage.videoProgressBoxName);
  });
  tearDown(() async {
    await Hive.close();
    await temp.delete(recursive: true);
  });

  EmbySource source(int ms, {String edition = ''}) => EmbySource(
    {'Id': 'emby-source', 'RunTimeTicks': ms * 10000, 'Edition': edition},
    'mkv',
    null,
  );

  test('only official series provider IDs propagate through authorized season parents', () async {
    final show = EmbyItem({
      'Id': 'show',
      'Type': 'Series',
      'Name': 'Show',
      'ProviderIds': {'Imdb': 'tt1234567', 'Tmdb': '42'},
    });
    final season = EmbyHistory.withSeriesParent(
      EmbyItem({
        'Id': 'season',
        'Type': 'Season',
        'IndexNumber': 2,
        'SeriesId': 'show',
      }),
      show,
    );
    final e1 = EmbyHistory.withSeriesParent(
      EmbyItem({
        'Id': 'e1',
        'Type': 'Episode',
        'IndexNumber': 1,
        'ParentIndexNumber': 2,
        'SeriesId': 'show',
        'ProviderIds': {'Imdb': 'tt9876543'},
      }),
      season,
    );
    final e2 = EmbyHistory.withSeriesParent(
      EmbyItem({
        'Id': 'e2',
        'Type': 'Episode',
        'IndexNumber': 2,
        'ParentIndexNumber': 2,
        'SeriesId': 'show',
      }),
      season,
    );
    final work = history.canonicalRequest(e1, source(60000))!;
    expect(
      CrossSourceIdentity.workIdsFor(work),
      contains('imdb:series:tt1234567'),
    );
    expect(
      CrossSourceIdentity.workIdsFor(work),
      isNot(contains('imdb:series:tt9876543')),
    );
    expect(CrossSourceIdentity.episodeKey(work, 0), 's2e1');
    final wrong = EmbyHistory.withSeriesParent(
      EmbyItem({
        'Id': 'wrong',
        'Type': 'Episode',
        'IndexNumber': 1,
        'ParentIndexNumber': 2,
        'SeriesId': 'different',
        'ProviderIds': {'Imdb': 'tt9876543'},
      }),
      season,
    );
    expect(history.canonicalRequest(wrong, source(60000)), isNull);
    expect(
      history.canonicalRequest(
        EmbyItem({
          'Id': 'NO_PARENT',
          'Type': 'Episode',
          'IndexNumber': 1,
          'ParentIndexNumber': 2,
          'ProviderIds': {'Imdb': 'tt9876543'},
        }),
        source(60000),
      ),
      isNull,
    );
    final web = PlaybackRequest(
      source: '_local',
      episodes: const [
        PlaybackEpisode(title: 'Episode 1', lines: ['fixture']),
      ],
      metadata: const {
        'historyWorkId': 'tmdb:series:42',
        'historyEpisodeKeys': ['s2e1'],
      },
    );
    await const CrossSourceHistory().save(
      request: web,
      videoKey: 'local-key',
      position: const Duration(seconds: 30),
      duration: const Duration(minutes: 1),
    );
    expect(history.resumeEpisode([e2, e1])?.id, 'e1');
    expect(
      history
          .crossResumeFor(e1, source(60000))
          ?.positionFor(const Duration(minutes: 1)),
      const Duration(seconds: 30),
    );
    expect(history.crossResumeFor(e2, source(60000)), isNull);
  });

  test('Emby movie resumes through local verified aliases and validates actual duration separately', () async {
    final film = EmbyItem({
      'Id': 'movie',
      'Type': 'Movie',
      'Name': 'Movie',
      'ProviderIds': {'Imdb': 'tt1234567', 'Tmdb': '42'},
    });
    final web = PlaybackRequest(
      source: '_local',
      episodes: const [
        PlaybackEpisode(title: 'Movie', lines: ['fixture']),
      ],
      metadata: const {
        'historyWorkId': 'tmdb:movie:42',
        'historyEpisodeKeys': ['movie'],
      },
    );
    await const CrossSourceHistory().save(
      request: web,
      videoKey: 'local-key',
      position: const Duration(seconds: 40),
      duration: const Duration(minutes: 2),
    );
    expect(history.resumeFor(film, source(120000)), 40000);
    final candidate = history.crossResumeFor(film, source(120000));
    expect(candidate?.positionFor(Duration.zero), isNull);
    expect(candidate?.positionFor(const Duration(minutes: 3)), isNull);
    expect(
      candidate?.positionFor(const Duration(minutes: 2)),
      const Duration(seconds: 40),
    );
    expect(
      history.crossResumeFor(film, source(120000, edition: 'director cut')),
      isNull,
    );
  });
  test(
    'Emby throttles extra canonical writes but flushes explicit exit position',
    () async {
      final film = EmbyItem({
        'Id': 'movie',
        'Type': 'Movie',
        'Name': 'Movie',
        'ProviderIds': {'Tmdb': '42'},
      });
      final version = source(120000);
      final web = PlaybackRequest(
        source: '_local',
        episodes: const [
          PlaybackEpisode(title: 'Movie', lines: ['fixture']),
        ],
        metadata: const {
          'historyWorkId': 'tmdb:movie:42',
          'historyEpisodeKeys': ['movie'],
        },
      );
      history.record(film, version, 10000, 120000, false);
      // Queue behind any pending canonical save using the same serial lock.
      await const CrossSourceHistory().remember(web);
      history.record(film, version, 11000, 120000, false);
      await const CrossSourceHistory().remember(web);
      expect(
        const CrossSourceHistory()
            .resume(request: web, videoKey: 'fixture')
            ?.positionFor(const Duration(minutes: 2)),
        const Duration(seconds: 10),
      );
      expect(history.get(film.id)?['position'], 11000);
      history.record(film, version, 12000, 120000, false, forceCanonical: true);
      await const CrossSourceHistory().remember(web);
      expect(
        const CrossSourceHistory()
            .resume(request: web, videoKey: 'fixture')
            ?.positionFor(const Duration(minutes: 2)),
        const Duration(seconds: 12),
      );
    },
  );
}
