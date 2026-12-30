import 'package:baka/services/media/media_facets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'external fields preserve production countries only and round trip the optional schema',
    () {
      final facets = MediaFacets.fromTmdb({
        'genres': [
          {'name': '纪录片'},
          {'name': '动画'},
        ],
        'production_countries': [
          {'iso_3166_1': 'JP'},
        ],
        'origin_country': ['CN'],
        'original_language': 'zh',
      });
      expect(facets!.countryCodes, {'JP'});
      expect(facets.categories, {
        MediaCategory.documentary,
        MediaCategory.animation,
      });
      expect(MediaFacets.fromJson(facets.toJson())!.countryCodes, {'JP'});
      expect(
        MediaFacets.fromJson(facets.toJson())!.categories,
        facets.categories,
      );
      expect(
        MediaFacets.fromJson({'countries': 'bad', 'genres': null}),
        isNull,
      );
      expect(
        MediaFacets.fromTmdb({
          'origin_country': ['CN'],
          'original_language': 'zh',
        }),
        isNull,
      );
    },
  );
  test(
    'documentary series and animation films can both keep overlapping tags',
    () {
      final facets = MediaFacets(
        genreNames: ['Documentary', 'Animation'],
        productionCountries: ['GB', 'CN'],
        year: '2024',
      );
      expect(facets.categories, {
        MediaCategory.documentary,
        MediaCategory.animation,
      });
      expect(facets.countryCodes, {'GB', 'CN'});
      expect(facets.decade, 2020);
    },
  );
  test(
    'music does not fabricate concert and language or filename cannot create country',
    () {
      final facets = MediaFacets(
        genreNames: ['Music', 'Drama'],
        productionCountries: ['zh-CN', 'unknown', null],
        year: 'unknown',
      );
      expect(facets.categories, isEmpty);
      expect(facets.countryCodes, isEmpty);
      expect(facets.year, isNull);
      expect(MediaFacets(explicitCategories: ['live concert']).categories, {
        MediaCategory.concert,
      });
    },
  );
  test(
    'AND across dimensions and OR within dimensions; unknown is independent',
    () {
      final a = MediaFacets(
        genreNames: ['Documentary'],
        productionCountries: ['US'],
        year: 2019,
      );
      final b = MediaFacets(
        genreNames: ['Animation'],
        productionCountries: ['JP'],
        year: 2020,
      );
      final c = MediaFacets(genreNames: ['Documentary'], year: 2019);
      final f = MediaFacetFilter(
        categories: {MediaCategory.documentary, MediaCategory.animation},
        countries: {'US', 'JP'},
        decades: {2010},
      );
      expect(f.matches(a), true);
      expect(f.matches(b), false);
      expect(f.matches(c), false);
      expect(
        const MediaFacetFilter(
          unknownCountry: true,
          categories: {MediaCategory.documentary},
        ).matches(c),
        true,
      );
      expect(const MediaFacetFilter(unknownCountry: true).matches(a), false);
      expect(const MediaFacetFilter().matches(c), true);
    },
  );
}
