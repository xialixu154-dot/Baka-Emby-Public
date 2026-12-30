import 'package:baka/pages/media_library/media_facet_sheet.dart';
import 'package:baka/services/media/media_facets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('advanced filters are local and applied only on confirmation', (
    tester,
  ) async {
    MediaFacetFilter? selected;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                selected = await showModalBottomSheet<MediaFacetFilter>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) => const MediaFacetSheet(
                    initial: MediaFacetFilter(),
                    countries: ['JP', 'US'],
                    genres: ['动画'],
                    decades: [2020],
                  ),
                );
              },
              child: const Text('高级筛选'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('高级筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('纪录片'));
    await tester.tap(find.text('日本'));
    expect(selected, isNull);
    await tester.tap(find.text('应用筛选'));
    await tester.pumpAndSettle();
    expect(selected!.categories, {MediaCategory.documentary});
    expect(selected!.countries, {'JP'});
    expect(
      selected!.matches(
        MediaFacets(genreNames: ['Documentary'], productionCountries: ['JP']),
      ),
      true,
    );
    expect(
      selected!.matches(
        MediaFacets(genreNames: ['Documentary'], productionCountries: ['US']),
      ),
      false,
    );
  });
}
