import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_history.dart';
import 'package:baka/emby/emby_playback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'normal playback honors remember preference; explicit continue overrides it',
    () async {
      SharedPreferences.setMockInitialValues({});
      final account = EmbyAccount(
        Uri.parse('https://fixture.invalid'),
        'fixture',
        'fixture',
        'test',
        'test',
      );
      final history = EmbyHistory(
        await SharedPreferences.getInstance(),
        account,
      );
      final item = EmbyItem({'Id': 'film'});
      final choice = EmbySelection(
        EmbySource(
          {'Id': 'source', 'RunTimeTicks': 1000000000},
          'mkv',
          'session',
        ),
      );
      EmbyPlayback playback(bool explicitResume, Duration position) =>
          EmbyPlayback(
            account,
            item,
            choice,
            history,
            position,
            fail,
            explicitResume: explicitResume,
          );
      const saved = Duration(seconds: 20);
      final normal = playback(false, saved);
      final continued = playback(true, saved);
      final restart = playback(false, Duration.zero);
      expect(normal.shouldResume(false), false);
      expect(normal.initialStart(false), Duration.zero);
      expect(normal.initialStart(true), saved);
      expect(continued.shouldResume(false), true);
      expect(continued.initialStart(false), saved);
      expect(continued.initialStart(true), saved);
      expect(restart.initialStart(true), Duration.zero);
      expect(restart.initialStart(false), Duration.zero);
    },
  );
}
