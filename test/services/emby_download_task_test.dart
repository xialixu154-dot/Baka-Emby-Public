import 'dart:convert';
import 'package:baka/emby/emby_client.dart';
import 'package:baka/models/download_task.dart';
import 'package:baka/services/download/emby_download_task.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'Emby download keeps prior item ID and groups only explicit same account series',
    () {
      final a = EmbyAccount(
        Uri.parse('https://fixture.test'),
        'user',
        'name',
        'token',
        'device',
      );
      final b = EmbyAccount(
        a.server,
        'other-user',
        'name',
        'other-token',
        'device',
      );
      EmbyItem episode(String id, String series, int season, int ep) =>
          EmbyItem({
            'Id': id,
            'Name': 'episode $ep',
            'Type': 'Episode',
            'SeriesId': series,
            'SeriesName': 'same title',
            'ParentIndexNumber': season,
            'IndexNumber': ep,
          });
      final first = createEmbyDownloadTask(a, episode('one', 'series-a', 1, 4));
      final second = createEmbyDownloadTask(
        a,
        episode('two', 'series-a', 2, 4),
      );
      final different = createEmbyDownloadTask(
        a,
        episode('three', 'series-b', 1, 4),
      );
      final other = createEmbyDownloadTask(b, episode('one', 'series-a', 1, 4));
      final owner = sha256
          .convert(utf8.encode(jsonEncode([a.server.toString(), a.user])))
          .toString();
      expect(
        first.id,
        sha256.convert(utf8.encode('emby://$owner/one')).toString(),
      );
      expect(first.collectionKey, second.collectionKey);
      expect(first.collectionKey, isNot(different.collectionKey));
      expect(first.collectionKey, isNot(other.collectionKey));
      expect(first.title, 'same title');
      expect(second.seasonNumber, 2);
      expect(second.episodeNumber, 4);
      expect(DownloadTask.fromJson(second.toJson()).seasonNumber, 2);
      final raw = second.toJson()..remove('seasonNumber');
      expect(DownloadTask.fromJson(raw).seasonNumber, isNull);
      for (final row in [first, second, different, other]) {
        row.dispose();
      }
    },
  );
}
