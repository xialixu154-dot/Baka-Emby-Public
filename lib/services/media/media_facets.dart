/// Classification supplements (never replaces) the existing movie/series type.
/// Missing metadata stays unknown. One film can have several categories.
enum MediaCategory { documentary, animation, variety, concert }

extension MediaCategoryLabel on MediaCategory {
  String get label => switch (this) {
    MediaCategory.documentary => '纪录片',
    MediaCategory.animation => '动画',
    MediaCategory.variety => '综艺',
    MediaCategory.concert => '演唱会',
  };
}

String? _label(Object? value) {
  if (value is! String) return null;
  final trimmed = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  if (trimmed.isEmpty || trimmed.length > 120) return null;
  return trimmed;
}

// Names are interpreted only when explicitly returned by the production
// country field in NFO/authorized metadata, never by language or filename.
const countryLabels = <String, String>{
  'CN': '中国',
  'HK': '中国香港',
  'TW': '中国台湾',
  'MO': '中国澳门',
  'JP': '日本',
  'KR': '韩国',
  'US': '美国',
  'GB': '英国',
  'FR': '法国',
  'DE': '德国',
  'IT': '意大利',
  'CA': '加拿大',
  'AU': '澳大利亚',
  'IN': '印度',
  'TH': '泰国',
  'SG': '新加坡',
  'ES': '西班牙',
  'RU': '俄罗斯',
  'NZ': '新西兰',
};
const _countryNames = <String, String>{
  'china': 'CN',
  '中国': 'CN',
  '中国大陆': 'CN',
  'mainland china': 'CN',
  'hong kong': 'HK',
  '中国香港': 'HK',
  '香港': 'HK',
  'taiwan': 'TW',
  '台湾': 'TW',
  '中国台湾': 'TW',
  'macau': 'MO',
  'macao': 'MO',
  '澳门': 'MO',
  'japan': 'JP',
  '日本': 'JP',
  'south korea': 'KR',
  'republic of korea': 'KR',
  'korea, republic of': 'KR',
  '韩国': 'KR',
  'united states': 'US',
  'united states of america': 'US',
  'usa': 'US',
  '美国': 'US',
  'united kingdom': 'GB',
  'uk': 'GB',
  '英国': 'GB',
  'france': 'FR',
  '法国': 'FR',
  'germany': 'DE',
  '德国': 'DE',
  'italy': 'IT',
  '意大利': 'IT',
  'canada': 'CA',
  '加拿大': 'CA',
  'australia': 'AU',
  '澳大利亚': 'AU',
  'india': 'IN',
  '印度': 'IN',
  'thailand': 'TH',
  '泰国': 'TH',
  'singapore': 'SG',
  '新加坡': 'SG',
  'spain': 'ES',
  '西班牙': 'ES',
  'russia': 'RU',
  '俄罗斯': 'RU',
  'new zealand': 'NZ',
  '新西兰': 'NZ',
};
String? _countryCode(Object? value) {
  if (value is! String) return null;
  final name = value.trim().toLowerCase();
  final mapped = _countryNames[name];
  if (mapped != null) return mapped;
  final code = name.toUpperCase();
  return RegExp(r'^[A-Z]{2}$').hasMatch(code) && code != 'ZZ' ? code : null;
}

String mediaCountryLabel(String code) => countryLabels[code] ?? code;

int? _year(Object? value) {
  final n = value is int
      ? value
      : value is String
      ? int.tryParse(value)
      : null;
  return n != null && n >= 1800 && n <= 2200 ? n : null;
}

/// Only pass provider fields with confirmed meaning: genres, explicit media
/// category/type, production countries. Never pass filename tokens, interface
/// language, subtitle languages, or network location as country metadata.
class MediaFacets {
  MediaFacets({
    Iterable<Object?> genreNames = const [],
    Iterable<Object?> explicitCategories = const [],
    Iterable<Object?> productionCountries = const [],
    Object? year,
  }) : genres = Set.unmodifiable(
         genreNames.take(128).map(_label).whereType<String>().take(32),
       ),
       countryCodes = Set.unmodifiable(
         productionCountries
             .take(128)
             .map(_countryCode)
             .whereType<String>()
             .take(32),
       ),
       year = _year(year),
       categories = Set.unmodifiable(
         _classify([...genreNames.take(64), ...explicitCategories.take(64)]),
       );

  final Set<String> genres, countryCodes;
  final Set<MediaCategory> categories;
  final int? year;

  static Set<MediaCategory> _classify(Iterable<Object?> names) {
    final output = <MediaCategory>{};
    for (final raw in names) {
      final name = _label(raw)?.toLowerCase();
      switch (name) {
        case 'documentary':
        case '纪录片':
        case '紀錄片':
          output.add(MediaCategory.documentary);
        case 'animation':
        case '动画':
        case '動畫':
        case '动漫':
        case '動漫':
          output.add(MediaCategory.animation);
        case 'variety':
        case 'variety show':
        case 'reality':
        case 'reality tv':
        case '真人实境秀':
        case '真人秀节目':
        case 'talk show':
        case 'talk':
        case '脱口秀':
        case '谈话节目':
        case '综艺':
        case '綜藝':
        case '真人秀':
          output.add(MediaCategory.variety);
        case 'concert':
        case 'live concert':
        case '演唱会':
        case '演唱會':
        case '音乐会':
        case '音樂會':
          output.add(MediaCategory.concert);
      }
    }
    return output;
  }

  int? get decade => year == null ? null : (year! ~/ 10) * 10;
  bool get hasMetadata =>
      genres.isNotEmpty || countryCodes.isNotEmpty || categories.isNotEmpty;
  Map<String, Object?> toJson() => {
    if (genres.isNotEmpty) 'genres': genres.toList(),
    if (countryCodes.isNotEmpty) 'countries': countryCodes.toList(),
    if (categories.isNotEmpty)
      'categories': categories.map((e) => e.name).toList(),
  };
  static MediaFacets? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final value = MediaFacets(
      genreNames: raw['genres'] is List ? raw['genres'] as List : const [],
      explicitCategories: raw['categories'] is List
          ? raw['categories'] as List
          : const [],
      productionCountries: raw['countries'] is List
          ? raw['countries'] as List
          : const [],
    );
    return value.hasMetadata ? value : null;
  }

  static MediaFacets? fromTmdb(Map row) {
    final genres = row['genres'];
    final countries = row['production_countries'];
    // origin_country and original_language have different meanings.
    final metadata = MediaFacets(
      genreNames: genres is List
          ? genres.whereType<Map>().map((g) => g['name'])
          : const [],
      productionCountries: countries is List
          ? countries.whereType<Map>().map((c) => c['iso_3166_1'])
          : const [],
    );
    return metadata.hasMetadata ? metadata : null;
  }

  MediaFacets withYear(Object? value) {
    final next = _year(value);
    if (next == year) return this;
    return MediaFacets(
      genreNames: genres,
      productionCountries: countryCodes,
      explicitCategories: categories.map((e) => e.name),
      year: next,
    );
  }

  /// NFO/current provider data already accepted for this identity takes
  /// precedence. Fill absent dimensions; do not merge conflicting claims.
  MediaFacets mergeMissing(MediaFacets? other) {
    if (other == null) return this;
    final nextGenres = genres.isEmpty ? other.genres : genres;
    final nextCountries = countryCodes.isEmpty
        ? other.countryCodes
        : countryCodes;
    final nextCategories = categories.isEmpty ? other.categories : categories;
    if (identical(nextGenres, genres) &&
        identical(nextCountries, countryCodes) &&
        identical(nextCategories, categories))
      return this;
    return MediaFacets(
      genreNames: nextGenres,
      productionCountries: nextCountries,
      explicitCategories: nextCategories.map((e) => e.name),
      year: year,
    );
  }
}

/// Across dimensions use AND. Within a dimension use OR. Unknown options
/// match only items without that specific information, not every item.
class MediaFacetFilter {
  const MediaFacetFilter({
    this.categories = const {},
    this.countries = const {},
    this.genres = const {},
    this.decades = const {},
    this.unknownCategory = false,
    this.unknownCountry = false,
    this.unknownGenre = false,
    this.unknownYear = false,
  });

  final Set<MediaCategory> categories;
  final Set<String> countries, genres;
  final Set<int> decades;
  final bool unknownCategory, unknownCountry, unknownGenre, unknownYear;

  bool get active =>
      categories.isNotEmpty ||
      countries.isNotEmpty ||
      genres.isNotEmpty ||
      decades.isNotEmpty ||
      unknownCategory ||
      unknownCountry ||
      unknownGenre ||
      unknownYear;

  bool matches(MediaFacets item) {
    bool dimension<T>(Set<T> selection, Set<T> actual, bool unknown) =>
        (selection.isEmpty && !unknown) ||
        selection.any(actual.contains) ||
        (unknown && actual.isEmpty);
    return dimension(categories, item.categories, unknownCategory) &&
        dimension(countries, item.countryCodes, unknownCountry) &&
        dimension(genres, item.genres, unknownGenre) &&
        dimension(decades, {
          if (item.decade != null) item.decade!,
        }, unknownYear);
  }
}
