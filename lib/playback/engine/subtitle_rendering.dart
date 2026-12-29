import 'dart:io';
import 'dart:ui';

import 'package:baka/playback/domain/playback_diagnostics.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/mpv_configuration.dart';

// mediacodec_embed sends frames straight to the Surface without an mpv
// OSD plane. Do not change its decoder or take away its Flutter text path.
bool useNativeSubtitles(String renderer, {required bool android}) =>
    android && renderer != mediacodecEmbedRenderer;

typedef SubtitleFonts = ({String directory, String family});

// media_kit_video sets sub-font-provider=none on Android. Expose only
// selected system fonts to libass, not every file in /system/fonts. mpv
// also loads embedded font attachments for ASS. No storage permission.
Future<SubtitleFonts?> prepareSubtitleFonts(
  Directory session, {
  String systemFonts = '/system/fonts',
}) async {
  const candidates = {
    'NotoSansCJK-Regular.ttc': 'Noto Sans CJK SC',
    'NotoSansCJK-VF.ttf.ttc': 'Noto Sans CJK SC',
    'NotoSansSC-Regular.otf': 'Noto Sans SC',
    'NotoSansSC-Regular.ttf': 'Noto Sans SC',
    'DroidSansFallback.ttf': 'Droid Sans Fallback',
    'Roboto-Regular.ttf': 'Roboto',
  };
  final fonts = await Directory('${session.path}/fonts').create();
  String? family;
  for (final entry in candidates.entries) {
    if (family != null && entry.value != 'Roboto') continue;
    final source = File('$systemFonts/${entry.key}');
    final target = '${fonts.path}/${entry.key}';
    try {
      if (!await source.exists()) continue;
      try {
        await Link(target).create(source.absolute.path);
      } on FileSystemException {
        // Some devices disallow links. Copy only into our private session.
        if (await FileSystemEntity.type(target, followLinks: false) !=
            FileSystemEntityType.notFound) {
          continue;
        }
        await source.copy(target);
      }
      family ??= entry.value;
    } on FileSystemException {
      continue;
    }
  }
  return family == null ? null : (directory: fonts.path, family: family);
}

// libass with the Android font provider disabled can silently render an
// empty frame for an unknown default family. Keep the original system text
// layer for plain cues with a custom family, or when CJK fonts are absent.
// Never infer a text track from an empty sub-text property.
bool needsFlutterText(
  SubtitleCodec codec,
  SubtitleConfig config,
  SubtitleFonts? fonts,
) {
  if (codec.bitmap || codec == SubtitleCodec.unknown) return false;
  if (fonts == null || fonts.family == 'Roboto') return true;
  if (codec == SubtitleCodec.ass || codec == SubtitleCodec.ssa) return false;
  return config.fontFamily.isNotEmpty && config.fontFamily != fonts.family;
}

Map<String, String> nativeSubtitleProperties(
  SubtitleConfig config, {
  required bool visible,
  required SubtitleFonts? fonts,
}) {
  String argb(Color c) => '#${c.toARGB32().toRadixString(16).padLeft(8, '0')}';
  return {
    'sub-ass': 'yes',
    // Preserve authored ASS positions, styles and drawings. mpv applies
    // the plain-text styling below to converted formats such as SubRip.
    'sub-ass-override': 'no',
    'secondary-sub-visibility': 'no',
    'sub-visibility': visible ? 'yes' : 'no',
    if (fonts != null) 'sub-fonts-dir': fonts.directory,
    // This is also the fallback for a missing font requested inside ASS.
    'sub-font': fonts?.family ?? 'sans-serif',
    'sub-font-size': config.fontSize.toString(),
    'sub-pos': config.position.toString(),
    'sub-bold': config.bold ? 'yes' : 'no',
    'sub-color': argb(
      config.fontColor.withValues(alpha: config.fontColor.a * config.opacity),
    ),
    'sub-outline-color': argb(config.borderColor),
    'sub-outline-size': config.borderWidth.toString(),
    'sub-back-color': argb(config.backgroundColor),
    'sub-border-style': config.backgroundColor.a == 0
        ? 'outline-and-shadow'
        : 'background-box',
  };
}
