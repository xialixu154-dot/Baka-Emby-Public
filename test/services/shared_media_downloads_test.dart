import 'package:baka/models/download_task.dart';
import 'package:baka/services/shared_media/shared_media_downloads.dart';
import 'package:flutter_test/flutter_test.dart';

DownloadTask task(
  String id, {
  DownloadStatus status = DownloadStatus.completed,
  String? filePath,
  String? partial,
  double fraction = 1,
}) => DownloadTask(
  id: id,
  url: 'https://upstream.example/movie?token=source-secret',
  filename: 'movie.mp4',
  title: '影片 $id',
  episodeNumber: 6,
  filePath: filePath,
  partialPath: partial,
  status: status,
  progress: (bytes: 123, total: 123, fraction: fraction),
);

void main() {
  test('WebDAV episode labels preserve season and do not guess non-WebDAV labels', () {
    DownloadTask media(String id, {String? scope}) => DownloadTask(
      id: id, url: 'https://fixture.test/movie.mkv', filename: 'movie.mkv',
      title: 'same-name', subtitle: 'WebDAV · 季 2 · 集 4',
      filePath: '/private/downloads/$id.mkv', webDavScope: scope,
      episodeNumber: 8, groupKey: 'explicit-group',
      status: DownloadStatus.completed, progress: (bytes: 123, total: 123, fraction: 1));
    final a = media('a', scope: 'fixture'), b = media('b');
    addTearDown(() {a.dispose();b.dispose();});
    final rows = downloadShareCandidates([a,b]);
    expect(rows[0].season, 2);
    expect(rows[0].episode, '第 4 集');
    expect(rows[0].groupKey, 'explicit-group');
    expect(rows[1].season, isNull);
    expect(rows[1].episode, '第 8 集');
  });
  test('only completed final paths are candidates; source URL and token never forwarded', () {
    final tasks = [
      task('one', filePath: '/private/downloads/one.mp4'),
      task(
        'paused',
        filePath: '/private/downloads/two.mp4',
        status: DownloadStatus.paused,
      ),
      task(
        'partial',
        filePath: '/private/downloads/partial.mp4',
        partial: '/private/downloads/partial.part',
      ),
      task(
        'incomplete',
        filePath: '/private/downloads/three.mp4',
        fraction: .5,
      ),
      task('missing'),
    ];
    addTearDown(() {
      for (final t in tasks) {
        t.dispose();
      }
    });
    final owned = tasks.toSet();
    final candidates = downloadShareCandidates(
      tasks,
      isTaskStillOwned: owned.contains,
    );
    expect(candidates, hasLength(1));
    final item = candidates.single;
    expect(item.title, '影片 one');
    expect(item.episode, '第 6 集');
    expect(item.filename, 'one.mp4');
    expect(item.expectedSize, 123);
    expect(item.title, isNot(contains('source-secret')));
    expect(item.filename, isNot(contains('source-secret')));
    expect(item.isStillAuthorized(), true);
    tasks.first.status = DownloadStatus.paused;
    expect(item.isStillAuthorized(), false);
    tasks.first.status = DownloadStatus.completed;
    expect(item.isStillAuthorized(), true);
    owned.remove(tasks.first);
    expect(item.isStillAuthorized(), false);
  });
}
