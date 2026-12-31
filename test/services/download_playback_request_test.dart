import 'package:baka/models/download_task.dart';
import 'package:baka/services/download/download_playback_request.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('completed offline episodes are ordered and scoped; sidecars follow selected file', () {
    DownloadTask row(String id, int season, int number, {String group = 'webdav:fixture', DownloadStatus status = DownloadStatus.completed}) => DownloadTask(
      id: id, url: 'https://example.invalid/$id', title: '同名剧集',
      filename: '$id.mkv', groupKey: group, episodeNumber: number, seasonNumber: season,
      filePath: '/fixture/$id.mkv', danmakuPath: '/fixture/$id.json', status: status,
    );
    final first = row('first', 1, 2), second = row('second', 2, 1);
    final foreign = row('foreign', 1, 1, group: 'webdav:other');
    final pending = row('pending', 2, 2, status: DownloadStatus.waiting);
    addTearDown(() { for (final t in [first, second, foreign, pending]) { t.dispose(); } });
    final request = createDownloadedPlaybackRequest(second, [second, foreign, pending, first]);
    expect(request.episodes.map((e) => e.lines.single), ['/fixture/first.mkv', '/fixture/second.mkv']);
    expect(request.selection.episodeIndex, 1);
    expect(request.metadata['episodeSeasons'], [1, 2]);
    expect(request.metadata['downloadedEpisodeDanmakuPaths'], ['/fixture/first.json', '/fixture/second.json']);
    expect(request.numbering.previousIndex(1), 0);
    request.select(0);
    expect(request.episodeAt(request.selection.episodeIndex)!.lineAt(1), '/fixture/first.mkv');
  });
}
