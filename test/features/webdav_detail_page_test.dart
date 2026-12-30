import 'dart:convert';
import 'package:baka/pages/media_library/webdav_detail_page.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('full poster only loads following explicit detail tap', (
    tester,
  ) async {
    final title = WebDavTitle('movie', '测试电影', false);
    final thumb = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAMCAIAAADQ/GvKAAAAFElEQVR4nGNkYPjPgA0wYRUd0RIANyIBFxljf6YAAAAASUVORK5CYII=',
    );
    var requested = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: WebDavDetailPage(
          title: title,
          episodes: const [
            WebDavEpisode('原片', 'https://fixture.test/movie.mkv', null, null),
          ],
          poster: Future.value(thumb),
          onOriginalPoster: () async {
            requested++;
            return null;
          },
          onPlay: (_) {},
          onDownload: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requested, 0);
    await tester.tap(find.byKey(const ValueKey('webdav-detail-poster')));
    await tester.pumpAndSettle();
    expect(requested, 1);
    expect(find.text('原图暂不可用，保留本地海报'), findsOneWidget);
    expect(find.byType(Image), findsWidgets);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(requested, 1);
  });

  testWidgets(
    'batch download keeps exact multi-season checks and waits for explicit queue',
    (tester) async {
      final title = WebDavTitle('series', '测试剧集', true);
      const a = WebDavEpisode('a', 'https://fixture.test/a.mkv', 1, 1);
      const b = WebDavEpisode('b', 'https://fixture.test/b.mkv', 2, 1);
      const c = WebDavEpisode('c', 'https://fixture.test/c.mkv', 2, 2);
      final queued = <List<WebDavEpisode>>[];
      var plays = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: WebDavDetailPage(
            title: title,
            episodes: const [a, b, c],
            onPlay: (_) => plays++,
            onDownload: (items) async => queued.add(items),
          ),
        ),
      );
      await tester.tap(find.text('批量下载'));
      await tester.pumpAndSettle();
      expect(queued, isEmpty);
      expect(plays, 0);
      await tester.tap(find.widgetWithText(CheckboxListTile, '第 1 季 · 第 1 集'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('webdav-batch-season')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第 2 季').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('选择本季'));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 集'), findsOneWidget);
      await tester.tap(find.widgetWithText(CheckboxListTile, '第 2 季 · 第 1 集'));
      await tester.pumpAndSettle();
      expect(queued, isEmpty);
      await tester.tap(find.text('加入下载（2）'));
      await tester.pumpAndSettle();
      expect(queued, [
        [a, c],
      ]);
      expect(plays, 0);
    },
  );

  testWidgets('verified lazy synopsis is displayed without opening media', (
    tester,
  ) async {
    final title = WebDavTitle('movie', '测试电影', false);
    const e = WebDavEpisode('原片', 'https://fixture.test/movie.mkv', null, null);
    var plays = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: WebDavDetailPage(
          title: title,
          episodes: const [e],
          synopsisFuture: Future.value('已验证简介'),
          onPlay: (_) => plays++,
          onDownload: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('已验证简介'), findsOneWidget);
    expect(plays, 0);
  });
  testWidgets(
    'series uses explicit season selection, exact resume, and download of selected episode',
    (tester) async {
      final t = WebDavTitle('series', '测试剧集', true, year: '2026');
      const one = WebDavEpisode('第一季', 'https://fixture.test/a.mkv', 1, 1);
      const two = WebDavEpisode('第二季', 'https://fixture.test/b.mkv', 2, 1);
      final played = <WebDavEpisode>[];
      final downloads = <WebDavEpisode>[];
      await tester.pumpWidget(
        MaterialApp(
          home: WebDavDetailPage(
            title: t,
            episodes: const [one, two],
            resume: one,
            synopsis: '测试简介',
            onPlay: played.add,
            onDownload: (items) async => downloads.addAll(items),
          ),
        ),
      );
      expect(find.text('测试简介'), findsOneWidget);
      expect(find.text('第二季'), findsNothing);
      expect(played, isEmpty);
      expect(downloads, isEmpty);
      await tester.tap(find.text('选集'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('第 2 季').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('第 2 季 · 第 1 集'));
      await tester.pumpAndSettle();
      expect(played, isEmpty);
      await tester.tap(find.text('下载'));
      await tester.pumpAndSettle();
      expect(downloads, [two]);
      await tester.tap(find.text('播放'));
      await tester.pumpAndSettle();
      expect(played, [two]);
      await tester.tap(find.text('继续观看'));
      await tester.pumpAndSettle();
      expect(played, [two, one]);
    },
  );
  testWidgets('movie detail has no season picker and no fabricated synopsis', (
    tester,
  ) async {
    final title = WebDavTitle('movie', '测试电影', false);
    const episode = WebDavEpisode(
      '原片',
      'https://fixture.test/movie.mkv',
      null,
      null,
    );
    var plays = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: WebDavDetailPage(
          title: title,
          episodes: const [episode],
          onPlay: (_) => plays++,
          onDownload: (_) async {},
        ),
      ),
    );
    expect(plays, 0);
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('选集'), findsNothing);
    expect(find.text('简介'), findsNothing);
  });
}
