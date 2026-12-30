import 'package:baka/models/download_task.dart';
import 'package:path/path.dart' as paths;

import 'shared_media_server.dart';

/// Enumerate only completed, app-owned download records, never their upstream
/// URLs, IDs, source scopes, tokens, thumbnail or subtitle file paths.
List<SharedLibraryItem> downloadShareCandidates(
  Iterable<DownloadTask> tasks, {
  bool Function(DownloadTask)? isTaskStillOwned,
}) {
  final result = <SharedLibraryItem>[];
  for (final task in tasks) {
    final path = task.filePath;
    if (path == null || path.isEmpty) continue;
    bool safe() =>
        (isTaskStillOwned?.call(task) ?? true) &&
        task.status == DownloadStatus.completed &&
        task.filePath == path &&
        task.partialPath == null &&
        task.progress.value.fraction == 1;
    if (!safe()) continue;
    final number = task.episodeNumber;
    final subtitle = task.subtitle;
    // WebDAV catalog emits explicit season/episode labels in this form;
    // distinguish it from a guessed number parsed out of a filename.
    final explicit = task.webDavScope != null && subtitle != null
        ? RegExp(r'季\s*(\d+)\s*·\s*集\s*(\d+)\s*$').firstMatch(subtitle)
        : null;
    result.add(
      SharedLibraryItem(
        filePath: path,
        title: task.title,
        filename: paths.basename(path),
        season:
            task.seasonNumber ??
            (explicit == null ? null : int.tryParse(explicit.group(1)!)),
        episode: explicit != null
            ? '第 ${explicit.group(2)} 集'
            : number != null && number >= 0
            ? '第 $number 集'
            : subtitle == null || subtitle.isEmpty
            ? null
            : sharedMediaLabel(subtitle, fallback: '分集', limit: 100),
        groupKey:
            task.id.startsWith('_local_0_') ||
                task.groupKey?.startsWith('series:_local_0_') == true
            ? null
            : task.groupKey,
        expectedSize: task.progress.value.bytes > 0
            ? task.progress.value.bytes
            : null,
        isStillAuthorized: safe,
      ),
    );
  }
  return result;
}
