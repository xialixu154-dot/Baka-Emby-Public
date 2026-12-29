import 'dart:io';

import 'package:baka/playback/domain/playback_diagnostics.dart';

// A failed sub-add can emit file, stream AND cplayer errors, even while
// paused. Only consume errors for the numeric files generated in our own
// session directory. All other errors still reach normal video handling.
bool isSessionSubtitleError(String error, Directory? directory) {
  if (directory == null) return false;
  final folder = directory.absolute;
  final name = RegExp(r'^\d+\.(srt|vtt|ass|ssa)$');
  final local = "Cannot open file '${folder.path}${Platform.pathSeparator}";
  if (error.startsWith(local)) {
    final end = error.indexOf("': ", local.length);
    return end >= 0 && name.hasMatch(error.substring(local.length, end));
  }
  for (final message in ['Can not open external file ', 'Failed to open ']) {
    final prefix = '$message${folder.uri}';
    if (error.startsWith(prefix) && error.endsWith('.')) {
      return name.hasMatch(error.substring(prefix.length, error.length - 1));
    }
  }
  return false;
}

typedef ReadProperty = Future<String> Function(String key);

typedef SubtitleSelection = ({int id, String file, SubtitleCodec codec});

// sid alone can be "auto", or still refer to the previous track. Resolve the
// actual selected subtitle and its external file in the same track-list row.
Future<SubtitleSelection?> selectedSubtitle(ReadProperty read) async {
  final sid = await read('sid');
  if (sid == 'no') return null;
  final primary = int.tryParse(sid);
  final count = int.tryParse(await read('track-list/count')) ?? 0;
  for (var i = 0; i < count; i++) {
    final row = 'track-list/$i';
    if (await read('$row/type') != 'sub' ||
        await read('$row/selected') != 'yes') {
      continue;
    }
    final id = int.tryParse(await read('$row/id'));
    if (id == null || id < 0) return null;
    // A secondary subtitle can have selected=yes too.
    if (primary != null && id != primary) continue;
    final file = await read('$row/external-filename');
    final codec = SubtitleCodec.parse(await read('$row/codec'));
    if (await read('sid') != sid || await read('$row/selected') != 'yes') {
      return null;
    }
    return (id: id, file: file, codec: codec);
  }
  return null;
}

bool sameSubtitleFile(String nativePath, String uri) {
  if (nativePath == uri) return true;
  if (nativePath.isEmpty || uri.isEmpty) return false;
  try {
    String path(String value) => value.startsWith('file:')
        ? File.fromUri(Uri.parse(value)).absolute.path
        : value;
    return path(nativePath) == path(uri);
  } catch (_) {
    return false;
  }
}

Future<SubtitleSelection> verifySubtitle(
  ReadProperty read, {
  int? expectedId,
  String? fileUri,
}) async {
  if (expectedId == null && fileUri == null) throw const FormatException();
  for (var i = 0; i < 6; i++) {
    if (i > 0) await Future<void>.delayed(const Duration(milliseconds: 40));
    final actual = await selectedSubtitle(read);
    if (actual != null &&
        (expectedId == null || actual.id == expectedId) &&
        (fileUri == null
            ? actual.file.isEmpty
            : sameSubtitleFile(actual.file, fileUri))) {
      return actual;
    }
  }
  throw const FormatException();
}

// Read only on copy. The text itself, native file name, VO options and other
// arbitrary property strings must never be interpolated into diagnostics.
Future<String> subtitleSnapshot(ReadProperty read) async {
  final selected = await selectedSubtitle(read);
  final vo = switch (await read('current-vo')) {
    'gpu' => 'gpu',
    'gpu-next' => 'gpu-next',
    'mediacodec_embed' => 'mediacodec_embed',
    'libmpv' => 'libmpv',
    'null' => '无画面输出',
    _ => '未核实',
  };
  final visible = switch (await read('sub-visibility')) {
    'yes' => '开',
    'no' => '关',
    _ => '未核实',
  };
  final cue = selected == null || selected.codec.bitmap
      ? null
      : (await read('sub-text')).trim().isNotEmpty;
  return [
    '复制时 mpv 输出 $vo',
    '原生字幕 $visible',
    if (selected != null)
      '主轨 #${selected.id} ${selected.codec.label}'
    else
      '主轨未确认',
    if (cue != null) '当前文字数据 ${cue ? "有" : "空"}（不代表画面出字）',
  ].join(' · ');
}
