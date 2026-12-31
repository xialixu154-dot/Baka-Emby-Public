import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:baka/storage/webdav_playback_request.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('series playback maintains selection and next episode across seasons; rejects foreign paths', () {
    final provider = WebDavStorageProvider(
      const StorageConfig(
        name: 'test',
        type: StorageProviderType.webdav,
        path: 'https://example.com/dav',
        username: 'fixture',
        password: 'fixture',
      ),
    );
    addTearDown(provider.dispose);
    final show = WebDavTitle(
      'show',
      'Show',
      true,
      imdb: 'tt1234567',
      tmdb: '12345',
      verifiedImdb: true,
      verifiedTmdb: true,
    );
    const first = WebDavEpisode(
      'S01E02.mkv',
      'https://example.com/dav/S01E02.mkv',
      1,
      2,
    );
    const second = WebDavEpisode(
      'S02E01.mkv',
      'https://example.com/dav/S02E01.mkv',
      2,
      1,
    );
    const foreign = WebDavEpisode(
      'S02E02.mkv',
      'https://other.example/dav/S02E02.mkv',
      2,
      2,
    );
    show.episodes.addAll([second, foreign, first]);
    final request = createWebDavPlaybackRequest(provider, show, first)!;
    expect(request.episodes.length, 2);
    expect(request.metadata['episodeSeries'], true);
    expect(request.metadata['episodeSeasons'], [1, 2]);
    expect(request.metadata['historyWorkId'], 'imdb:series:tt1234567');
    expect(request.metadata['historyWorkIds'], [
      'imdb:series:tt1234567',
      'tmdb:series:12345',
    ]);
    expect(request.metadata['historyEpisodeKeys'], ['s1e2', 's2e1']);
    expect(request.metadata['historyRouteScope'], provider.routeScope);
    expect(request.selection.episodeIndex, 0);
    expect(request.numbering.nextIndex(0), 1);
    expect(request.numbering.previousIndex(1), 0);
    expect(request.episodeAt(1)!.lineAt(1), second.path);
    expect(request.httpHeaders, provider.httpHeaders);
    final resumed = createWebDavPlaybackRequest(provider, show, second)!;
    expect(resumed.selection.episodeIndex, 1);
    expect(createWebDavPlaybackRequest(provider, show, foreign), isNull);
    show.verifiedImdb = false;
    show.verifiedTmdb = false;
    expect(
      createWebDavPlaybackRequest(
        provider,
        show,
        first,
      )!.metadata.containsKey('historyWorkId'),
      isFalse,
    );
  });
}
