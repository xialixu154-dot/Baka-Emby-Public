import 'dart:io';

import 'package:flutter/material.dart';

import 'package:baka/instance.dart';
import 'package:baka/playback/data/playback_settings.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/domain/video_color_profile.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/presentation/panels/settings_panel.dart';
import 'package:baka/playback/presentation/panels/audio_sync_panel.dart';
import 'package:baka/playback/presentation/panels/skip_segments_panel.dart';
import 'package:baka/utils/toast_utils.dart';
import 'package:baka/widgets/common/value_selector.dart';
import 'package:baka/widgets/settings/settings_widgets.dart';

class PlayerSettingsPage extends StatelessWidget {
  const PlayerSettingsPage({required this.controller, super.key});

  final PlaybackController controller;

  static Future<void> show(
    BuildContext context,
    PlaybackController controller,
  ) => showPlayerSettingsPanel(
    context,
    PlayerSettingsPage(controller: controller),
  );

  static final _speedOptions = {
    for (final speed in PlaybackSettingsService.playerSpeedOptions)
      speed: '${speed}x',
  };
  static final _enhancementOptions = {
    for (final mode in VideoEnhancementMode.values) mode: mode.label,
  };

  static Future<void> showSpeed(
    BuildContext context,
    PlaybackController controller,
  ) => showPlayerSettingsPanel(
    context,
    ValueSelector<PlaybackCoreState, double>(
      valueListenable: controller.core,
      select: (state) => state.playbackRate,
      builder: (context, rate) => PanelContainer.list(
        title: '播放倍速',
        children: [
          const PanelSectionTitle('倍速'),
          PanelSettingsGroup.options(
            context,
            options: _speedOptions,
            selected: rate,
            subtitle: (speed) => speed == 1 ? '正常速度' : null,
            onSelected: (speed) {
              controller.setRate(speed);
              controller.setControlsVisible(true);
            },
          ),
        ],
      ),
    ),
  );

  static Future<void> showVideo(
    BuildContext context,
    PlaybackController controller, {
    bool enhancementOnly = false,
  }) => showPlayerSettingsPanel(
    context,
    ValueListenableBuilder<PlaybackPreferences>(
      valueListenable: controller.preferences,
      builder: (context, preferences, _) => PanelContainer.list(
        title: enhancementOnly ? 'Anime4K 增强' : '画面',
        children: [
          if (!enhancementOnly) ...[
            PanelNavigationTile(
              title: '音画同步',
              value: '声音提前、推迟或重置',
              onTap: () => AudioSyncPanel.show(context, controller),
            ),
            if (Platform.isAndroid) ...[
              const PanelSectionTitle('片源与色彩'),
              _SourceColorControls(controller: controller),
            ],
            const PanelSectionTitle('画面比例'),
            PanelSettingsGroup.options(
              context,
              options: videoFitOptions,
              selected: preferences.videoFit,
              onSelected: (fit) => controller.updatePreferences(
                controller.preferences.value.copyWith(videoFit: fit),
                persist: false,
              ),
            ),
          ],
          if (enhancementOnly || Platform.isWindows) ...[
            if (!enhancementOnly) ...[
              SizedBox(height: isCompactPlayerPanel(context) ? 12 : 24),
              const PanelSectionTitle('Anime4K 增强'),
            ],
            PanelSettingsGroup.options(
              context,
              options: _enhancementOptions,
              selected: preferences.videoEnhancementMode,
              subtitle: (mode) => switch (mode) {
                VideoEnhancementMode.off => '关闭视频增强',
                VideoEnhancementMode.low => '轻度锐化，画面更通透，性能开销小',
                VideoEnhancementMode.medium => '线条更锐利，画面更干净，效果明显',
                VideoEnhancementMode.high => '大幅提升清晰度，改善显著',
                VideoEnhancementMode.ultra => '负载高，线条与细节还原最佳',
              },
              onSelected: (mode) => changeEnhancement(controller, mode),
            ),
          ],
        ],
      ),
    ),
  );

  static Future<void> changeEnhancement(
    PlaybackController controller, [
    VideoEnhancementMode? mode,
  ]) async {
    try {
      if (mode != null) {
        await controller.setVideoEnhancementMode(mode);
        showSnackBar('视频增强：${mode.label}');
      } else {
        final enabled = await controller.toggleVideoEnhancement();
        showSnackBar(
          enabled ? '视频增强：${controller.enhancement.value.label}' : '视频增强已关闭',
        );
      }
    } catch (error) {
      showSnackBar('视频增强切换失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final gap = SizedBox(height: isCompactPlayerPanel(context) ? 12 : 24);
    final update = controller.updatePreferences;
    Widget toggle(
      String title,
      bool value,
      PlaybackPreferences Function(bool) change, {
      String? subtitle,
    }) => PanelSwitchTile(
      title: title,
      subtitle: subtitle,
      value: value,
      onChanged: (enabled) => update(change(enabled)),
    );

    return ValueListenableBuilder<PlaybackPreferences>(
      valueListenable: controller.preferences,
      builder: (context, p, _) => PanelContainer.list(
        title: '播放器设置',
        children: [
          const PanelSectionTitle('播放'),
          PanelSettingsGroup(
            separated: true,
            children: [
              PanelNavigationTile(
                title: '音画同步',
                onTap: () => AudioSyncPanel.show(context, controller),
              ),
              toggle(
                '记住播放位置',
                p.rememberLastPosition,
                (v) => p.copyWith(rememberLastPosition: v),
              ),
              toggle(
                '切到后台时暂停播放',
                p.pauseInBackground,
                (v) => p.copyWith(pauseInBackground: v),
              ),
              toggle(
                '自动全屏',
                p.autoFullscreen,
                (v) => p.copyWith(autoFullscreen: v),
              ),
              toggle(
                '显示系统时间',
                p.showSystemTime,
                (v) => p.copyWith(showSystemTime: v),
              ),
              toggle(
                '显示下一集按钮',
                p.showNextEpisodeButton,
                (v) => p.copyWith(showNextEpisodeButton: v),
              ),
              if (Instances.isDesktopPlatform && !Instances.isTV)
                toggle(
                  '滚轮调节音量',
                  p.wheelVolume,
                  (v) => p.copyWith(wheelVolume: v),
                  subtitle: '在画面上滚动滚轮增减音量',
                ),
            ],
          ),
          gap,
          const PanelSectionTitle('片头片尾'),
          PanelSettingsGroup(
            separated: true,
            children: [
              PanelSwitchTile(
                title: '自动跳过',
                value: p.enableSkipOpEd,
                onChanged: controller.skips.setAuto,
              ),
              PanelNavigationTile(
                title: '校正区间',
                onTap: () => SkipSegmentsPanel.show(context, controller),
              ),
            ],
          ),
          gap,
          const PanelSectionTitle('手势'),
          PanelSettingsGroup(
            separated: true,
            children: [
              SettingsSliderTile(
                title: '长按倍速',
                value: p.longPressSpeed,
                formatLabel: (v) => '${v}x',
                min: 1.5,
                max: 5,
                divisions: 7,
                onChanged: (v) => update(p.copyWith(longPressSpeed: v)),
              ),
              toggle(
                '双击',
                p.enableDoubleTap,
                (v) => p.copyWith(enableDoubleTap: v),
              ),
              if (p.enableDoubleTap) ...[
                PanelSelectTile(
                  title: '双击动作',
                  value: p.doubleTapAction,
                  options: PlaybackSettingsService.doubleTapActionLabels,
                  onChanged: (v) => update(p.copyWith(doubleTapAction: v)),
                ),
                SettingsSliderTile(
                  title: '快进时长',
                  value: p.doubleTapSeekDuration.toDouble(),
                  formatLabel: (v) => '${v.round()}秒',
                  min: 5,
                  max: 60,
                  divisions: 11,
                  onChanged: (v) =>
                      update(p.copyWith(doubleTapSeekDuration: v.round())),
                ),
              ],
            ],
          ),
          gap,
          const PanelSectionTitle('解码'),
          PanelSettingsGroup(
            separated: true,
            children: [
              if (controller.supportsHlsAdFiltering)
                toggle(
                  'HLS 视频去广告',
                  p.filterHlsAds,
                  (v) => p.copyWith(filterHlsAds: v),
                ),
              if (Platform.isAndroid)
                _SourceColorControls(controller: controller)
              else
                PanelSelectTile<String>(
                  title: '硬件解码',
                  value: p.hwdecMode,
                  options: PlaybackSettingsService.hwdecModeLabelsForPlatform,
                  onChanged: (v) => update(p.copyWith(hwdecMode: v)),
                ),
              if (Platform.isAndroid)
                PanelNavigationTile(
                  title: '重建画面',
                  value: '黑屏或外接显示异常时恢复',
                  onTap: () async {
                    try {
                      await controller.refreshVideoSurface();
                    } catch (_) {
                      showSnackBar('重建画面失败');
                    }
                  },
                ),
              PanelSelectTile(
                title: '视频渲染器',
                value: p.videoRenderer,
                options: PlaybackSettingsService.videoRendererLabelsForPlatform,
                onChanged: (v) => update(p.copyWith(videoRenderer: v)),
              ),
            ],
          ),
          gap,
          PanelResetButton(
            onPressed: () async {
              await controller.resetPreferences();
              showSnackBar('已恢复默认设置');
            },
          ),
        ],
      ),
    );
  }
}

/// Keep both controls in the existing playback overlay. The user can compare
/// output during playback; decoder choice and renderer choice aren't coupled.
class _SourceColorControls extends StatelessWidget {
  const _SourceColorControls({required this.controller});
  final PlaybackController controller;

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<PlaybackColorStatus>(
        valueListenable: controller.colorStatus,
        builder: (context, status, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              dense: true,
              title: Text(describeVideoColor(status.signal)),
              subtitle: Text(
                [
                  status.compatibleOutput ? '兼容 SDR（请求）' : '原色自动输出',
                  '实际渲染: ' + (status.renderer ?? '尚未报告'),
                  '实际解码: ' +
                      (status.decoder == 'no'
                          ? '软件解码'
                          : status.decoder ?? '尚未报告'),
                  if (status.compatibleOutput)
                    '目标色域: ' +
                        (status.targetPrimaries ?? '未报告') +
                        ' / ' +
                        (status.targetTransfer ?? '未报告'),
                  if (status.issue != null) status.issue!,
                  if (controller.directWebDav) controller.directPlaybackSummary,
                ].join(' · '),
              ),
            ),
            PanelSettingsGroup.options<ColorPlaybackMode>(
              context,
              options: {
                for (final mode in ColorPlaybackMode.values) mode: mode.label,
              },
              selected: status.mode,
              subtitle: (mode) => switch (mode) {
                ColorPlaybackMode.automatic => '根据实际解码信息判断',
                ColorPlaybackMode.original => '保留正常 SDR/HDR 输出',
                ColorPlaybackMode.compatible => 'GPU-next 色调映射，遇到发绿可试用',
              },
              onSelected: (mode) async {
                try {
                  await controller.setSourceColorMode(mode);
                } catch (_) {
                  showSnackBar('色彩设置切换失败，请重试');
                }
              },
            ),
            PanelSelectTile<String>(
              title: '当前片源解码',
              value: status.requestedDecoder,
              options: PlaybackSettingsService.hwdecModeLabelsForPlatform,
              onChanged: (value) async {
                try {
                  await controller.setSourceDecodeMode(value);
                } catch (_) {
                  showSnackBar('解码切换失败，请重试');
                }
              },
            ),
          ],
        ),
      );
}
