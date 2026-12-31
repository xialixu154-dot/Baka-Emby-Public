import 'dart:io';
import 'package:baka/core/app_storage.dart';
import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/storage/shared_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

PlaybackRequest request(
  String id, {
  String source = '_shared',
  String url = 'http://127.0.0.1:12345/privateFixtureCapability/media',
}) => PlaybackRequest(
  source: source,
  episodes: [
    PlaybackEpisode(title: '第 1 集', lines: [url]),
  ],
  metadata: {
    'title': 'fixture show',
    'episodeTitle': '第 1 集',
    'sharedIdentity': id,
  },
  episodeIndex: 0,
  lineIndex: 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'switched shared episode saves and resumes its own revision identity',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'shared-episode-history-',
      );
      Hive.init(dir.path);
      final box = await Hive.openBox<List>(AppStorage.playHistoryBoxName);
      final a = List.filled(64, 'a').join(), b = List.filled(64, 'b').join();
      final request = PlaybackRequest(
        source: '_shared',
        episodeIndex: 1,
        episodes: const [
          PlaybackEpisode(
            title: '季 1 · 第 9 集',
            lines: ['http://127.0.0.1:12345/capA/media'],
          ),
          PlaybackEpisode(
            title: '季 2 · 第 1 集',
            lines: ['http://127.0.0.1:12345/capB/media'],
          ),
        ],
        metadata: {
          'sharedIdentity': b,
          'sharedStartOver': true,
          'title': 'original title',
          'episodeTitle': '第 1 集',
          'sharedEpisodeHistory': [
            {
              'identity': a,
              'title': 'actual title A',
              'episode': '季 1 · 第 9 集',
            },
            {
              'identity': b,
              'title': 'actual title B',
              'episode': '季 2 · 第 1 集',
            },
          ],
        },
      );
      const history = SharedHistoryStore();
      try {
        await history.record(
          request,
          const Duration(minutes: 2),
          const Duration(minutes: 20),
          rememberPosition: true,
        );
        expect(history.resumeFor(request), Duration.zero);
        expect(
          history.resumeFor(request, honorStartOver: false),
          const Duration(minutes: 2),
        );
        request.select(0);
        await history.record(
          request,
          const Duration(minutes: 3),
          const Duration(minutes: 20),
          rememberPosition: true,
        );
        expect(history.resumeFor(request), const Duration(minutes: 3));
        expect(history.find(a)?.title, 'actual title A');
        expect(history.find(a)?.episode, '季 1 · 第 9 集');
        expect(history.find(b)?.positionMs, 120000);
        expect(history.find(b)?.episode, '季 2 · 第 1 集');
        expect(
          box.get(SharedHistoryStore.watchKey).toString(),
          isNot(contains('capA')),
        );
        expect(
          box.get(SharedHistoryStore.watchKey).toString(),
          isNot(contains('capB')),
        );
        expect(
          SharedHistoryStore.requestIdentity(
            request.copyWith(
              metadataUpdates: {
                'sharedEpisodeHistory': [
                  {'identity': b},
                ],
              },
            ),
          ),
          isNull,
        );
      } finally {
        await Hive.close();
        await dir.delete(recursive: true);
      }
    },
  );
  test(
    'local shared history stores only safe labels and session hash, never capability URL',
    () async {
      final dir = await Directory.systemTemp.createTemp('shared-history-test');
      Hive.init(dir.path);
      final box = await Hive.openBox<List>(AppStorage.playHistoryBoxName);
      const history = SharedHistoryStore();
      final old = List.filled(64, 'a').join(),
          next = List.filled(64, 'b').join();
      try {
        await box.put('history', [
          {'title': 'existing'},
        ]);
        await history.recordSearch('影片');
        await history.recordSearch('其他');
        await history.recordSearch('影片');
        await history.recordSearch('http://127.0.0.1/token');
        expect(history.searches, ['影片', '其他']);
        await history.record(
          request(old),
          const Duration(minutes: 2),
          const Duration(minutes: 20),
          rememberPosition: true,
        );
        expect(history.resumeFor(request(old)), const Duration(minutes: 2));
        expect(history.resumeFor(request(next)), Duration.zero);
        expect(
          history.resumeFor(
            request(old).copyWith(metadataUpdates: {'sharedStartOver': true}),
          ),
          Duration.zero,
        );
        await history.record(
          request(next, source: '_local'),
          const Duration(minutes: 3),
          const Duration(minutes: 20),
          rememberPosition: true,
        );
        await history.record(
          request(next, url: 'https://fixture.test/private'),
          const Duration(minutes: 3),
          const Duration(minutes: 20),
          rememberPosition: true,
        );
        expect(history.watches.length, 1);
        expect(
          box.get(SharedHistoryStore.watchKey).toString(),
          isNot(contains('privateFixtureCapability')),
        );
        expect(
          box.get(SharedHistoryStore.searchKey).toString(),
          isNot(contains('http')),
        );
        expect(box.get('history'), [
          {'title': 'existing'},
        ]);
        await history.record(
          request(next),
          const Duration(minutes: 1),
          const Duration(minutes: 20),
          rememberPosition: false,
        );
        expect(history.resumeFor(request(next)), Duration.zero);
        await history.removeWatch(old);
        expect(history.watches.single.identity, next);
        await history.clearWatches();
        await history.clearSearches();
        expect(history.watches, isEmpty);
        expect(history.searches, isEmpty);
      } finally {
        await Hive.close();
        await dir.delete(recursive: true);
      }
    },
  );
}
