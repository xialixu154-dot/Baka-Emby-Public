import 'dart:convert';
import 'dart:io';

/// Copy only the finished cache's explicitly named media files, never fetch URLs.
/// The staged playlist owns its filenames and is isolated from the original.
Future<double> stageLocalHls(
  File input,
  Directory destination,
  void Function() check,
) async {
  final root = await input.parent.resolveSymbolicLinks();
  if (await input.length() > 8 * 1024 * 1024) throw '缓存清单过大';
  final lines = const LineSplitter().convert(await input.readAsString());
  if (lines.isEmpty ||
      lines.first.trim() != '#EXTM3U' ||
      !lines.any((s) => s.trim() == '#EXT-X-ENDLIST')) {
    throw '缓存清单未完整结束';
  }
  final out = <String>['#EXTM3U'];
  final copied = <String, String>{};
  var fragmentedMp4 = false;
  var count = 0;
  var duration = 0.0;
  double? pending;
  Future<String> copyAsset(String raw, String prefix, String ext) async {
    if (!RegExp('^${prefix}_[0-9]+[.][a-zA-Z0-9]{1,7}\$').hasMatch(raw)) {
      throw '缓存引用不是本地分片';
    }
    final key = '$raw:$ext';
    if (copied.containsKey(key)) return copied[key]!;
    final source = File('$root/$raw');
    if (await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await source.resolveSymbolicLinks() != '$root/$raw' ||
        await source.length() <= 0) {
      throw '缓存缺少分片，请重新缓存该集';
    }
    check();
    final name = '${prefix}_${copied.length}.$ext';
    final target = File('${destination.path}/$name');
    await source.copy(target.path);
    if (await target.length() != await source.length()) throw '分片复制不完整';
    copied[key] = name;
    check();
    return name;
  }

  String? uriOf(String s) =>
      RegExp(r'(?:^|,)URI="([^"]+)"(?=,|$)').firstMatch(s)?.group(1);
  for (final raw in lines.skip(1)) {
    check();
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXTINF:')) {
      if (pending != null) throw '缓存片段顺序异常';
      pending = double.tryParse(line.substring(8).split(',').first);
      if (pending == null || !pending.isFinite || pending <= 0)
        throw '缓存片段时长异常';
      out.add('#EXTINF:$pending,');
    } else if (line.startsWith('#EXT-X-MAP:')) {
      final name = uriOf(line.substring(11));
      if (name == null || line.contains('BYTERANGE')) throw '不支持的初始化片段';
      fragmentedMp4 = true;
      out.add('#EXT-X-MAP:URI="${await copyAsset(name, 'map', 'mp4')}"');
    } else if (line.startsWith('#EXT-X-KEY:')) {
      final attributes = line.substring(11);
      if (attributes == 'METHOD=NONE') {
        out.add(line);
      } else {
        final name = uriOf(attributes);
        final method = RegExp(r'(?:^|,)METHOD=AES-128(?:,|$)')
            .hasMatch(attributes);
        final iv = RegExp(r'(?:^|,)IV=(0x[0-9a-fA-F]{32})(?:,|$)')
            .firstMatch(attributes)
            ?.group(1);
        // Only ordinary AES HLS with the key already cached by the player.
        if (!method ||
            name == null ||
            attributes.contains('KEYFORMAT') ||
            (attributes.contains('IV=') && iv == null))
          throw '不支持的加密缓存';
        final local = await copyAsset(name, 'key', 'key');
        if (await File('${destination.path}/$local').length() != 16)
          throw '无效缓存密钥';
        out.add(
          '#EXT-X-KEY:METHOD=AES-128,URI="$local"${iv == null ? '' : ',IV=$iv'}',
        );
      }
    } else if (line == '#EXT-X-ENDLIST' ||
        line == '#EXT-X-DISCONTINUITY' ||
        line == '#EXT-X-INDEPENDENT-SEGMENTS' ||
        RegExp(
          r'^#EXT-X-(?:VERSION|TARGETDURATION|MEDIA-SEQUENCE|DISCONTINUITY-SEQUENCE):[0-9]+$',
        ).hasMatch(line) ||
        line == '#EXT-X-PLAYLIST-TYPE:VOD' ||
        line == '#EXT-X-PLAYLIST-TYPE:EVENT') {
      out.add(line);
    } else if (line.startsWith('#')) {
      if (line.contains('URI=') ||
          line.contains('BYTERANGE') ||
          line.startsWith('#EXT-X-STREAM-INF') ||
          line.startsWith('#EXT-X-GAP')) {
        throw '不支持该缓存清单结构';
      }
      // Ignore unused metadata rather than retaining unexpected references.
    } else {
      if (pending == null) throw '缓存片段缺少时长';
      duration += pending;
      pending = null;
      count++;
      out.add(await copyAsset(line, 'segment', fragmentedMp4 ? 'm4s' : 'ts'));
    }
  }
  if (count == 0 || pending != null || duration <= 0) throw '缓存片段不完整';
  await File('${destination.path}/index.m3u8')
      .writeAsString('${out.join('\n')}\n');
  return duration;
}

List<String> localHlsRemux(String manifest, String output) => [
  '-nostdin',
  '-xerror',
  '-n',
  '-protocol_whitelist',
  'file,crypto',
  '-f',
  'hls',
  '-i',
  manifest,
  '-map',
  '0:v',
  '-map',
  '0:a?',
  '-map',
  '0:s?',
  '-c',
  'copy',
  '-f',
  'matroska',
  output,
];
