import 'package:baka/storage/webdav_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'one damaged or foreign cached record does not discard valid library',
    () {
      const root = 'https://example.invalid/dav/';
      final data = <String, dynamic>{
        'version': 2,
        'pending': [
          {'path': 'https://foreign.invalid/dav/'},
        ],
        'visited': [root],
        'failed': [],
        'titles': [
          {
            'key': 'valid',
            'title': 'Valid',
            'series': false,
            'episodes': [
              {
                'name': 'Valid.mp4',
                'path': '${root}Valid.mp4',
                'season': null,
                'episode': null,
              },
            ],
          },
          {'bad': 'record'},
          {
            'key': 'foreign',
            'title': 'Foreign',
            'series': false,
            'episodes': [
              {
                'name': 'Other.mp4',
                'path': 'https://foreign.invalid/dav/Other.mp4',
                'season': null,
                'episode': null,
              },
            ],
          },
          {
            'key': 'duplicate',
            'title': 'Duplicate',
            'series': false,
            'episodes': [
              {
                'name': 'Valid.mp4',
                'path': '${root}Valid.mp4',
                'season': null,
                'episode': null,
              },
            ],
          },
        ],
      };
      final result = WebDavCatalog.fromJson(root, data);
      expect(result.titles.keys, ['valid']);
      expect(result.fileCount, 1);
      expect(result.pending, isEmpty);
      expect(result.recoveredDiscarded, greaterThan(0));
    },
  );
  test('restore 60k existing episodes without a new scan; update ordered index and save in worker', () async {
    const root = 'https://example.invalid/dav/';
    final data = <String, dynamic>{
      'version': 2,
      'pending': [],
      'visited': [for (var i = 0; i < 4333; i++) '${root}dir$i/'],
      'failed': [],
      'titles': [
        for (var i = 0; i < 24653; i++)
          {
            'key': 'tv:$i',
            'title': 'Fixture $i',
            'series': true,
            'episodes': [
              for (var j = 0; j < (i < 10715 ? 3 : 2); j++)
                {
                  'name': 'Episode $j',
                  'path': '${root}dir$i/S01E${j + 1}.mp4',
                  'season': 1,
                  'episode': j + 1,
                },
            ],
          },
      ],
    };
    final catalog = WebDavCatalog.fromJson(root, data);
    expect(catalog.titles.length, 24653);
    expect(catalog.fileCount, 60021);
    expect(catalog.scanned, 4333);
    expect(catalog.pending, isEmpty);
    expect(catalog.sortedTitles.length, 24653);
    final chosen = catalog.titles['tv:9999']!;
    final initialRevision = catalog.titleRevision;
    chosen.imdb = 'tt1234567';
    chosen.year = '2024';
    catalog.noteMetadataChanged(chosen);
    expect(catalog.titleRevision, initialRevision + 1);
    expect(catalog.sortedTitles.first, chosen);
    final raw = await catalog.encodeJson();
    final restored = await WebDavCatalog.restoreJson(root, raw);
    expect(restored.pending, isEmpty);
    expect(restored.fileCount, 60021);
    expect(restored.titles.length, 24653);
    expect(restored.sortedTitles.first.imdb, 'tt1234567');
    expect(restored.sortedTitles.first.orderedEpisodes.length, 3);
    restored.queueIncremental();
    expect(restored.titles.length, 24653);
    expect(restored.pending.single.refresh, isTrue);
    expect(restored.fileCount, 60021);
  });
}
