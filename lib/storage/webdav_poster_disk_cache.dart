import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Bounded disposable artwork cache. Filenames are hashes of validated public
/// image URLs or source-scoped local sidecar keys, never raw URLs or tokens.
class WebDavPosterDiskCache {
  WebDavPosterDiskCache(
    this.directory, {
    this.byteLimit = 64 * 1024 * 1024,
    this.fileLimit = 512,
  });
  final Directory directory;
  final int byteLimit, fileLimit;
  static const imageLimit = 2 * 1024 * 1024;
  String _file(String url) =>
      '${directory.path}/${sha256.convert(utf8.encode(url))}.poster';
  Future<Uint8List?> read(String url) async {
    try {
      final file = File(_file(url));
      final bytes = await file.length();
      if (bytes <= 0 || bytes > imageLimit) {
        await file.delete();
        return null;
      }
      final data = await file.readAsBytes();
      if (data.length > imageLimit) return null;
      try {
        await file.setLastModified(DateTime.now());
      } catch (_) {}
      return data;
    } catch (_) {
      return null;
    }
  }

  Future<void> remove(String url) async {
    try {
      await File(_file(url)).delete();
    } catch (_) {}
  }

  Future<void> _serial = Future.value();
  Future<void> write(String url, Uint8List data) {
    if (data.isEmpty ||
        data.length > imageLimit ||
        data.length > byteLimit ||
        fileLimit <= 0)
      return Future.value();
    final previous = _serial;
    return _serial = previous.then((_) async {
      try {
        await directory.create(recursive: true);
        final file = File(_file(url));
        final tmp = File(
          '${file.path}.${DateTime.now().microsecondsSinceEpoch}.part',
        );
        try {
          await tmp.writeAsBytes(data, flush: true);
          await tmp.rename(file.path);
        } finally {
          if (await tmp.exists()) await tmp.delete();
        }
        final entries = <(File, FileStat)>[];
        await for (final e in directory.list(followLinks: false)) {
          if (e is File && e.path.endsWith('.poster')) {
            try {
              entries.add((e, await e.stat()));
            } catch (_) {}
          }
        }
        entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
        var count = entries.length;
        var bytes = entries.fold<int>(0, (sum, e) => sum + e.$2.size);
        for (final e in entries) {
          if (count <= fileLimit && bytes <= byteLimit) break;
          try {
            await e.$1.delete();
            count--;
            bytes -= e.$2.size;
          } catch (_) {}
        }
      } catch (_) {}
    });
  }
}
