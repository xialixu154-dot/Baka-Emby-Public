import 'dart:convert';
import 'package:baka/emby/emby_client.dart';
import 'package:baka/models/download_task.dart';
import 'package:crypto/crypto.dart';

String embyDownloadOwner(EmbyAccount account) => sha256
    .convert(utf8.encode(jsonEncode([account.server.toString(), account.user])))
    .toString();

/// Retain the same item/download identity, but persist the explicit series
/// and episode metadata supplied by the authorized server. No title guessing.
DownloadTask createEmbyDownloadTask(EmbyAccount a, EmbyItem item) {
  final owner = embyDownloadOwner(a);
  final key = 'emby://$owner/${Uri.encodeComponent(item.id)}';
  final id = sha256.convert(utf8.encode(key)).toString();
  final isEpisode = item.type == 'Episode';
  final rawSeries = item.raw['SeriesId'],
      rawSeriesName = item.raw['SeriesName'];
  final series =
      isEpisode &&
          rawSeries is String &&
          rawSeries.isNotEmpty &&
          rawSeries.length <= 512
      ? rawSeries
      : null;
  final seriesName =
      series != null &&
          rawSeriesName is String &&
          rawSeriesName.trim().isNotEmpty
      ? rawSeriesName.trim()
      : item.title;
  int? bounded(Object? value, int max) =>
      isEpisode && value is int && value >= 0 && value <= max ? value : null;
  final season = bounded(item.raw['ParentIndexNumber'], 999);
  final episode = bounded(item.raw['IndexNumber'], 9999);
  final group = series == null
      ? null
      : 'emby-series:' +
            sha256.convert(utf8.encode(jsonEncode([owner, series]))).toString();
  return DownloadTask(
    id: id,
    url: key,
    filename: 'emby-$id.video',
    title: seriesName,
    subtitle: season != null && episode != null
        ? '季 $season · 集 $episode'
        : isEpisode
        ? item.title
        : null,
    episodeIndex: episode,
    episodeNumber: episode,
    seasonNumber: season,
    groupKey: group,
    kind: DownloadTaskKind.file,
  );
}
