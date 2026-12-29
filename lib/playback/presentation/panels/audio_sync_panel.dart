import 'package:flutter/material.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/presentation/controls/diagnostic_button.dart';
import 'package:baka/playback/presentation/panels/settings_panel.dart';
import 'package:baka/utils/toast_utils.dart';

class AudioSyncPanel extends StatefulWidget {
  const AudioSyncPanel({required this.controller, super.key});
  final PlaybackController controller;

  static Future<void> show(
    BuildContext context,
    PlaybackController controller,
  ) => showPlayerSettingsPanel(context, AudioSyncPanel(controller: controller));

  @override
  State<AudioSyncPanel> createState() => _AudioSyncPanelState();
}

class _AudioSyncPanelState extends State<AudioSyncPanel> {
  bool _applying = false;
  Future<void> _apply(int value) async {
    if (_applying) return;
    setState(() => _applying = true);
    try {
      await widget.controller.setAudioDelay(value);
    } catch (_) {
      if (mounted) showSnackBar('当前播放器未能应用音画校准。', isError: true);
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  @override
  Widget build(BuildContext context) => PanelContainer.list(
    title: '音画同步',
    children: [
      const Text('声音先到就点「推迟」；嘴先动就点「提前」。只对当前视频生效。'),
      const SizedBox(height: 12),
      ValueListenableBuilder<int>(
        valueListenable: widget.controller.audioDelayMs,
        builder: (context, ms, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              ms == 0
                  ? '未偏移 · 0 ms'
                  : '声音${ms > 0 ? '推迟' : '提前'} ${ms.abs()} ms',
            ),
            Wrap(
              spacing: 8,
              children: [
                OutlinedButton(
                  onPressed: _applying || ms <= -2000
                      ? null
                      : () => _apply(ms - 50),
                  child: const Text('提前 50 ms'),
                ),
                OutlinedButton(
                  onPressed: _applying || ms >= 2000
                      ? null
                      : () => _apply(ms + 50),
                  child: const Text('推迟 50 ms'),
                ),
                TextButton(
                  onPressed: _applying || ms == 0 ? null : () => _apply(0),
                  child: const Text('重置'),
                ),
              ],
            ),
          ],
        ),
      ),
      DiagnosticButton(controller: widget.controller),
    ],
  );
}
