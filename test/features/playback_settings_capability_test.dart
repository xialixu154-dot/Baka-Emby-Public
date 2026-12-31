import 'package:baka/instance.dart';
import 'package:baka/playback/application/playback_content.dart';
import 'package:baka/playback/application/playback_session.dart';
import 'package:baka/playback/data/history_repository.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/integrations/watch_party.dart';
import 'package:baka/playback/presentation/panels/player_settings_page.dart';
import 'package:baka/playback/presentation/panels/tv_settings_panel.dart';
import 'package:baka/services/collection/collection_repository.dart';
import 'package:baka/services/source/source_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_dependencies.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    Instances.sp = await SharedPreferences.getInstance();
    configurePlaybackServices();
  });

  PlaybackSession sessionFor(String source) {
    final controller = PlaybackController();
    final content = PlaybackContent(
      request: PlaybackRequest(source: source),
      sources: sourceRepository,
      collections: collections,
      history: historyRepository,
    );
    final party = WatchPartyService(session: historyRepository.session);
    final session = PlaybackSession(
      content: content,
      controller: controller,
      party: party,
      onNotice: (message, {isError = false}) => fail(message),
    );
    addTearDown(() async {
      await session.dispose();
      await party.dispose();
    });
    return session;
  }

  for (final source in ['_local', '_shared', 'moonci']) {
    final supported = source == 'moonci';
    test('$source only changes HLS setting for adapter sources', () async {
      final session = sessionFor(source);
      final controller = session.controller;
      expect(controller.supportsHlsAdFiltering, supported);
      await controller.updatePreferences(
        controller.preferences.value.copyWith(filterHlsAds: true),
      );
      expect(controller.preferences.value.filterHlsAds, supported);
      expect(Instances.sp.getBool('player_filterHlsAds') ?? false, supported);
    });

    for (final tv in [false, true]) {
      testWidgets('$source HLS setting visibility on ${tv ? 'TV' : 'mobile'}', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(900, 2500);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final controller = PlaybackController()
          ..hlsAdFilterCapability = () => supported;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: tv
                  ? TvSettingsPanel(controller: controller, onClose: () {})
                  : PlayerSettingsPage(controller: controller),
            ),
          ),
        );
        await tester.pump();
        expect(
          find.text('HLS 视频去广告'),
          supported ? findsOneWidget : findsNothing,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(controller.dispose);
      });
    }
  }
}
