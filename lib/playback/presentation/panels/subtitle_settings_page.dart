import 'dart:io';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:media_kit/media_kit.dart';

import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/presentation/controls/diagnostic_button.dart';
import 'package:baka/playback/presentation/panels/settings_panel.dart';
import 'package:baka/utils/format_utils.dart';
import 'package:baka/utils/toast_utils.dart';
import 'package:baka/widgets/common/value_selector.dart';
import 'package:baka/widgets/settings/settings_widgets.dart';

const _palette = <Color>[
  Colors.white,
  Colors.black,
  Color(0xFFFFFF00),
  Color(0xFF00FF00),
  Color(0xFF00FFFF),
  Color(0xFFFF0000),
  Color(0xFFFF69B4),
  Color(0xFFFFA500),
  Color(0xFF8B5CF6),
  Color(0xFF3B82F6),
];

class SubtitleSettingsPage extends StatefulWidget {
  const SubtitleSettingsPage({required this.controller, super.key});

  final PlaybackController controller;

  static Future<void> show(
    BuildContext context,
    PlaybackController controller,
  ) => showPlayerSettingsPanel(
    context,
    SubtitleSettingsPage(controller: controller),
  );

  @override
  State<SubtitleSettingsPage> createState() => _SubtitleSettingsPageState();
}

class _SubtitleSettingsPageState extends State<SubtitleSettingsPage> {
  PlaybackController get controller => widget.controller;
  bool _loadingSubtitle = false;
  bool _cancelled = false;

  Future<void> _attach(Future<void> Function(int) load) async {
    if (_loadingSubtitle) return;
    final generation = controller.mediaGeneration;
    _cancelled = false;
    setState(() => _loadingSubtitle = true);
    try {
      await load(generation);
      if (mounted &&
          generation == controller.mediaGeneration &&
          controller.diagnostics.failed &&
          !_cancelled) {
        showSnackBar(controller.diagnostics.status, isError: true);
      }
    } catch (_) {
      if (mounted && generation == controller.mediaGeneration) {
        showSnackBar('字幕操作未完成，请重试。', isError: true);
      }
    } finally {
      if (mounted) setState(() => _loadingSubtitle = false);
    }
  }

  Future<void> _pickLocal() => _attach((generation) async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.any,
        allowMultiple: false,
        withReadStream: true,
        withData: false,
      );
      _cancelled = result == null;
      if (result == null ||
          !mounted ||
          generation != controller.mediaGeneration) {
        return;
      }
      final file = result.files.single;
      final input =
          file.readStream ??
          (file.path == null ? null : File(file.path!).openRead());
      if (input == null) throw const FormatException();
      await controller.mountLocalSubtitle(
        file.name,
        file.size,
        input,
        generation,
      );
    } catch (_) {
      controller.pickerFailed(generation);
    }
  });

  static String _label(SubtitleTrack track) {
    if (track.id == 'no') return '关闭';
    if (track.id == 'auto') return '自动';
    final name = [?track.title, ?track.language].join(' · ');
    return name.isEmpty ? '轨道 ${track.id}' : name;
  }

  @override
  Widget build(BuildContext context) {
    final gap = SizedBox(height: isCompactPlayerPanel(context) ? 12 : 24);
    return ValueSelector<PlaybackPreferences, SubtitleConfig>(
      valueListenable: controller.preferences,
      select: (p) => p.subtitleConfig,
      builder: (context, c) {
        final update = controller.updateSubtitleConfig;

        return PanelContainer.list(
          title: '字幕设置',
          children: [
            ValueSelector<PlaybackPreferences, bool>(
              valueListenable: controller.preferences,
              select: (p) => p.showSubtitle,
              builder: (context, visible) => PanelSwitchTile(
                title: '显示字幕',
                value: visible,
                onChanged: controller.setSubtitleVisible,
              ),
            ),
            ListenableBuilder(
              listenable: controller.diagnostics,
              builder: (context, _) => Text(controller.diagnostics.status),
            ),
            DiagnosticButton(controller: controller),
            gap,
            const PanelSectionTitle('视频字幕轨道'),
            ValueListenableBuilder(
              valueListenable: controller.videoOutput,
              builder: (context, video, _) {
                if (video == null) return const Text('视频打开后可选择轨道。');
                final player = video.player;
                return StreamBuilder(
                  key: ObjectKey(video),
                  stream: player.stream.tracks,
                  initialData: player.state.tracks,
                  builder: (context, tracks) => ListenableBuilder(
                    listenable: controller.diagnostics,
                    builder: (context, _) {
                      final options = <SubtitleTrack, String>{};
                      for (final track in tracks.requireData.subtitle) {
                        if (int.tryParse(track.id) == null) continue;
                        final mounted = controller.mountedSource(track);
                        options[track] = mounted == null
                            ? _label(track)
                            : '${mounted.source.label} · 轨道 ${track.id}';
                      }
                      if (options.isEmpty) return const Text('可从下方添加外挂字幕。');
                      return PanelSettingsGroup.options(
                        context,
                        options: options,
                        selected:
                            options.keys
                                .where(
                                  (t) =>
                                      t.id ==
                                      controller.diagnostics.sid?.toString(),
                                )
                                .firstOrNull ??
                            SubtitleTrack.no(),
                        onSelected: (track) => _attach(
                          (generation) =>
                              controller.selectSubtitle(track, generation),
                        ),
                      );
                    },
                  ),
                );
              },
            ),
            if (controller.externalSubtitles.isNotEmpty) ...[
              gap,
              const PanelSectionTitle('Emby 外挂字幕'),
              PanelSettingsGroup(
                separated: true,
                children: [
                  for (final track in controller.externalSubtitles)
                    PanelNavigationTile(
                      title: track.label,
                      onTap: _loadingSubtitle
                          ? null
                          : () => _attach(
                              (generation) => controller.mountServerSubtitle(
                                track,
                                generation,
                              ),
                            ),
                    ),
                ],
              ),
            ],
            gap,
            const PanelSectionTitle('手机外挂字幕'),
            ValueListenableBuilder(
              valueListenable: controller.videoOutput,
              builder: (context, video, _) => PanelNavigationTile(
                title: _loadingSubtitle ? '正在加载字幕…' : '挂载本地字幕',
                value: 'SRT / ASS / SSA / VTT',
                onTap: video == null || _loadingSubtitle ? null : _pickLocal,
              ),
            ),
            gap,
            const PanelSectionTitle('字幕外观'),
            PanelSettingsGroup(
              separated: true,
              children: [
                PanelSelectTile(
                  title: '字体',
                  value: c.fontFamily,
                  options: subtitleFonts,
                  onChanged: (v) => update(c.copyWith(fontFamily: v)),
                ),
                SettingsSliderTile(
                  title: '字体大小',
                  value: c.fontSize,
                  formatLabel: (v) => '${v.round()}',
                  min: 12,
                  max: 60,
                  divisions: 24,
                  onChanged: (v) => update(c.copyWith(fontSize: v)),
                ),
                SettingsSliderTile(
                  title: '字幕位置',
                  value: c.position,
                  formatLabel: (v) => '${v.round()}%',
                  max: 100,
                  divisions: 20,
                  onChanged: (v) => update(c.copyWith(position: v)),
                ),
                SettingsSliderTile(
                  title: '透明度',
                  value: c.opacity,
                  formatLabel: formatPercent,
                  min: .1,
                  divisions: 9,
                  onChanged: (v) => update(c.copyWith(opacity: v)),
                ),
                SettingsSliderTile(
                  title: '描边宽度',
                  value: c.borderWidth,
                  formatLabel: (v) => v.toStringAsFixed(1),
                  max: 6,
                  divisions: 12,
                  onChanged: (v) => update(c.copyWith(borderWidth: v)),
                ),
                PanelSwitchTile(
                  title: '粗体',
                  value: c.bold,
                  onChanged: (v) => update(c.copyWith(bold: v)),
                ),
                _ColorRow(
                  title: '字体颜色',
                  value: c.fontColor,
                  onChanged: (v) => update(c.copyWith(fontColor: v)),
                ),
                _ColorRow(
                  title: '描边颜色',
                  value: c.borderColor,
                  onChanged: (v) => update(c.copyWith(borderColor: v)),
                ),
                _ColorRow(
                  title: '背景颜色',
                  value: c.backgroundColor,
                  transparent: true,
                  onChanged: (v) => update(c.copyWith(backgroundColor: v)),
                ),
              ],
            ),
            gap,
            PanelResetButton(
              onPressed: () {
                update(defaultSubtitleConfig);
                showSnackBar('已恢复默认字幕设置');
              },
            ),
          ],
        );
      },
    );
  }
}

class _ColorRow extends StatelessWidget {
  const _ColorRow({
    required this.title,
    required this.value,
    required this.onChanged,
    this.transparent = false,
  });

  final String title;
  final Color value;
  final ValueChanged<Color> onChanged;
  final bool transparent;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.w500,
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final color in [
                if (transparent) Colors.transparent,
                ..._palette,
              ])
                GestureDetector(
                  onTap: () => onChanged(color),
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: color == value ? primary : Colors.white30,
                        width: color == value ? 3 : 1,
                      ),
                    ),
                    child: color == Colors.transparent
                        ? const Icon(
                            Icons.block_rounded,
                            size: 16,
                            color: Colors.white54,
                          )
                        : null,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
