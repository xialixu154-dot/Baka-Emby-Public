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
