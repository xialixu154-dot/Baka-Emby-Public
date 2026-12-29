import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late SharedPreferences prefs;
  EmbyHistory history([String server = 'a', String user = 'u']) => EmbyHistory(
    prefs,
    EmbyAccount(Uri.parse('https://$server'), user, 'name', 'secret', 'device'),
  );
  test(
    'ask again only for new targets, revoked grants and one-time consent',
    () async {
      var prompts = 0;
      Future<RouteConsent?> ask() async {
        prompts++;
        return RouteConsent.remember;
      }

      final target = Uri.parse('https://cdn.test:8443');
      expect(await history().authorize(target, ask), isTrue);
      await prefs.reload();
      expect(await history().authorize(target, ask), isTrue);
      expect(prompts, 1);
      await history().authorize(Uri.parse('https://cdn.test'), ask);
      await history().authorize(Uri.parse('https://a.cdn.test:8443'), ask);
      await history('b').authorize(target, ask);
      expect(prompts, 4);
      await history().revoke(target.origin);
      expect(
        await history().authorize(target, () async => RouteConsent.once),
        isTrue,
      );
      expect(await history().authorize(target, () async => null), isFalse);
      expect(
        await history().authorize(Uri.parse('http://cdn.test'), ask),
        isFalse,
      );
    },
  );
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });
  test(
    'search trims, moves duplicates, caps and isolates after reload',
    () async {
      for (int i = 0; i < 25; i++) {
        await history().submit('$i');
      }
      await history().submit(' 8 ');
      await history().submit('   ');
      await prefs.reload();
      expect(history().terms.length, 20);
      expect(history().terms.take(2), ['8', '24']);
      expect(history('b').terms, isEmpty);
      expect(history('a', 'v').terms, isEmpty);
    },
  );
  test(
    'route consent matches exact origin and server and can be revoked',
    () async {
      final target = Uri.parse('https://cdn.test:8456/movie?sig=secret');
      await history().remember(target);
      await prefs.reload();
      expect(history('a', 'v').approved, ['https://cdn.test:8456']);
      expect(history().approved, isNot(contains('https://cdn.test')));
      expect(history('b').approved, isEmpty);
      await history().revoke(target.origin);
      expect(history().approved, isEmpty);
    },
  );
  test(
    'versions share history, hiding preserves progress, incompatible cuts cannot resume',
    () async {
      final item = EmbyItem({'Id': 'film', 'Name': 'movie'});
      EmbySource source(String id, [int seconds = 120, String edition = '']) =>
          EmbySource(
            {'Id': id, 'RunTimeTicks': seconds * 10000000, 'Edition': edition},
            'mkv',
            null,
          );
      history().record(item, source('a'), 60000, 120000, false);
      history().record(
        EmbyItem({'Id': 'other'}),
        source('a'),
        1000,
        120000,
        false,
      );
      history().record(item, source('b'), 62000, 120000, false);
      await history().submit('flush');
      await prefs.reload();
      expect(history().recent, ['film', 'other']);
      expect(history('b').recent, isEmpty);
      expect(history('a', 'v').get('film'), isNull);
      await history().hide('film');
      expect(history().recent, ['other']);
      final saved = history().get('film');
      expect(resumePosition(item, source('a'), saved), 62000);
      expect(resumePosition(item, source('c', 120, 'extended'), saved), 0);
      expect(resumePosition(item, source('c', 60), saved), 0);
      expect(resumePosition(item, source('b', 60), saved), 0);
      history().record(item, source('b'), 120000, 120000, true);
      expect(resumePosition(item, source('b'), history().get('film')), 0);
    },
  );
  test('season and episode numbers are server values, gaps stay gaps', () {
    EmbyItem row(int season, int? n) => EmbyItem({
      'Type': 'Episode',
      'Name': '片名',
      'IndexNumber': n,
      'ParentIndexNumber': season,
    });
    final rows = [row(2, 1), row(1, null), row(1, 3), row(1, 1)]
      ..sort(EmbyItem.compare);
    expect(rows.map((e) => e.label), [
      '第 1 集 · 片名',
      '第 3 集 · 片名',
      '片名',
      '第 1 集 · 片名',
    ]);
  });
}
