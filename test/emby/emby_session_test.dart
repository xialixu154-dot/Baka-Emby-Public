import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_history.dart';
import 'package:baka/emby/emby_playback.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'playback timeline records actual playback and sends ordered Emby ticks',
    () async {
      SharedPreferences.setMockInitialValues({});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final reports = <String>[];
      final stopped = Completer<void>();
      server.listen((request) async {
        expect(request.headers.value('X-Emby-Token'), 'secret');
        final data = jsonDecode(await utf8.decoder.bind(request).join());
        expect(data['MediaSourceId'], 'v1');
        expect(data['ItemId'], 'film');
        reports.add('${request.uri.path} ${data['PositionTicks']}');
        request.response.statusCode = 204;
        await request.response.close();
        if (request.uri.path.endsWith('/Stopped')) stopped.complete();
      });
      final account = EmbyAccount(
        Uri.parse('http://127.0.0.1:${server.port}'),
        'user',
        'name',
        'secret',
        'device',
      );
      final history = EmbyHistory(
        await SharedPreferences.getInstance(),
        account,
      );
      final controller = PlaybackController();
      addTearDown(controller.dispose);
      final item = EmbyItem({'Id': 'film'});
      final session = EmbyPlayback(
        account,
        item,
        EmbySelection(
          EmbySource(
            {'Id': 'v1', 'RunTimeTicks': 1000000000},
            'mkv',
            'session',
          ),
        ),
        history,
        Duration.zero,
        fail,
      );
      session.attach(controller);
      controller.timeline.value = controller.timeline.value.copyWith(
        duration: const Duration(seconds: 100),
      );
      expect(history.recent, isEmpty);
      controller.core.value = controller.core.value.copyWith(playing: true);
      controller.timeline.value = controller.timeline.value.copyWith(
        position: const Duration(seconds: 2),
      );
      expect(history.get('film')?['position'], 2000);
      controller.core.value = controller.core.value.copyWith(playing: false);
      controller.timeline.value = controller.timeline.value.copyWith(
        position: const Duration(seconds: 20),
      );
      session.complete();
      session.detach();
      await stopped.future.timeout(const Duration(seconds: 5));
      expect(history.get('film')?['done'], true);
      expect(reports, [
        '/Sessions/Playing 20000000',
        '/Sessions/Playing/Progress 200000000',
        '/Sessions/Playing/Stopped 1000000000',
      ]);
    },
  );
}
