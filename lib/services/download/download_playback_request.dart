import 'package:baka/models/download_task.dart';
import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';

/// Only completed, source-specific siblings may be offered for offline playback.
PlaybackRequest createDownloadedPlaybackRequest(
  DownloadTask selected, Iterable<DownloadTask> tasks,
) {
  final entries = [
    for (final task in tasks)
      if (task.status == DownloadStatus.completed &&
          task.filePath != null && task.collectionKey == selected.collectionKey)
        task,
  ];
  if (!entries.contains(selected)) entries.add(selected);
  entries.sort((a, b) {
    final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
    if (season != 0) return season;
    final episode = (a.episodeNumber ?? a.episodeIndex ?? 0x7fffffff)
        .compareTo(b.episodeNumber ?? b.episodeIndex ?? 0x7fffffff);
    return episode != 0 ? episode : a.id.compareTo(b.id);
  });
  final multiSeason = entries.map((t) => t.seasonNumber ?? 1).toSet().length > 1;
  String label(DownloadTask t) {
    final number = t.episodeNumber ?? t.episodeIndex;
    if (number == null) return t.subtitle ?? t.filename;
    if (multiSeason) return '季 ${t.seasonNumber ?? 1} · 集 $number';
    return '第 $number 集';
  }
  return PlaybackRequest(
    source: '_local',
    episodes: entries.map((t) => PlaybackEpisode(title: label(t), lines: [t.filePath!])).toList(growable: false),
    episodeIndex: entries.indexOf(selected),
    metadata: {
      'title': selected.title,
      'episodeTitle': selected.subtitle,
      'localFilePath': selected.filePath!,
      'danmakuPath': selected.danmakuPath,
      'downloadedEpisodeDanmakuPaths': entries.map((t) => t.danmakuPath).toList(growable: false),
      'episodeSeries': selected.episodeNumber != null || selected.episodeIndex != null || entries.length > 1,
      if (multiSeason) 'episodeSeasons': entries.map((t) => t.seasonNumber ?? 1).toList(growable: false),
      'id': 0,
    },
  );
}
