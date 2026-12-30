import 'package:baka/pages/download/shared_library_detail_page.dart';
import 'package:baka/sharing/shared_library_client.dart';
import 'package:baka/storage/shared_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'shared details do not autoplay; group selects explicit item and preserves resume',
    (tester) async {
      const a = SharedLibraryItem(
        id: 'fixture-id-000001',
        title: '剧集',
        episode: '第 1 集',
        size: 1000,
        filename: 'a.mkv',
        group: 'fixture-group-001',
      );
      const b = SharedLibraryItem(
        id: 'fixture-id-000002',
        title: '剧集',
        episode: '第 2 集',
        size: 2000,
        filename: 'b.mkv',
        group: 'fixture-group-001',
      );
      final played = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: SharedLibraryDetailPage(
            initial: a,
            entries: const [a, b],
            watchFor: (item) => item.id == b.id
                ? const SharedWatchRecord(
                    identity: 'fixture',
                    title: '剧集',
                    episode: '第 2 集',
                    positionMs: 120000,
                    durationMs: 900000,
                    updatedAt: 1,
                  )
                : null,
            onPlay: (item, startOver) async {
              played.add('${item.id}:$startOver');
            },
            onReceive: (_) async {},
          ),
        ),
      );
      expect(played, isEmpty);
      await tester.tap(find.text('选集'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第 2 集'));
      await tester.pumpAndSettle();
      expect(played, isEmpty);
      expect(find.text('继续观看'), findsOneWidget);
      await tester.tap(find.text('继续观看'));
      await tester.pumpAndSettle();
      expect(played, ['fixture-id-000002:false']);
      await tester.tap(find.text('播放'));
      await tester.pumpAndSettle();
      expect(played.last, 'fixture-id-000002:true');
    },
  );
}
