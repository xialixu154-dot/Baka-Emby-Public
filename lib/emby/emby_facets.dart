import 'package:baka/services/media/media_facets.dart';

/// The pinned official SDK documents Genres and ProductionYear on the DTO.
/// ProductionLocations, when present, can contain non-country locations, so
/// accept only a recognized country label/code. Never derive a region from
/// language, title, filename, or server address.
MediaFacets embyFacets(Map raw) {
  final genres = raw['Genres'];
  final locations = raw['ProductionLocations'];
  final recognized = MediaFacets(
    productionCountries: locations is List ? locations : const [],
  ).countryCodes.where(countryLabels.containsKey);
  return MediaFacets(
    genreNames: genres is List ? genres : const [],
    productionCountries: recognized,
    year: raw['ProductionYear'],
  );
}
