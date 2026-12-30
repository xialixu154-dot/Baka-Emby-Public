import 'package:baka/emby/emby_facets.dart';
import 'package:baka/services/media/media_facets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'Emby catalog uses only returned genres, production locations and year',
    () {
      final item = embyFacets({
        'Genres': ['Documentary', 'Animation'],
        'ProductionLocations': ['Japan', 'LA', 'Toronto', 'FR'],
        'ProductionYear': 2024,
        'OriginalLanguage': 'zh',
        'Name': '中国电影',
      });
      expect(item.categories, {
        MediaCategory.documentary,
        MediaCategory.animation,
      });
      expect(item.countryCodes, {'JP', 'FR'});
      expect(item.decade, 2020);
      expect(
        const MediaFacetFilter(
          categories: {MediaCategory.documentary},
          countries: {'JP'},
          decades: {2020},
        ).matches(item),
        isTrue,
      );
      expect(
        embyFacets({'Name': '美国影片', 'OriginalLanguage': 'en'}).countryCodes,
        isEmpty,
      );
    },
  );
}
