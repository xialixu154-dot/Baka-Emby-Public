import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Persistent or optionally bounded artwork storage. Filenames are hashes of validated public
/// image URLs or source-scoped local sidecar keys, never raw URLs or tokens.
class WebDavPosterDiskCache {
  WebDavPosterDiskCache(
    this.directory, {
    this.byteLimit = 64 * 1024 * 1024,
    this.fileLimit = 512,
    this.legacyDirectory,
    this.thumbnailEncoder,
  });
  final Directory directory;
  final Directory? legacyDirectory;
  final int? byteLimit, fileLimit;
  final Future<Uint8List> Function(Uint8List)? thumbnailEncoder;
  static const imageLimit = 2 * 1024 * 1024;
  String _file(String url) =>
      '${directory.path}/${sha256.convert(utf8.encode(url))}.poster';
  String _legacyFile(String url) =>
      '${legacyDirectory!.path}/${sha256.convert(utf8.encode(url))}.poster';
  Future<Uint8List?> read(String url) async {
    final current = await _readFile(File(_file(url)));
    if (current != null || legacyDirectory == null) return current;
    final old = await _readFile(File(_legacyFile(url)));
    if (old != null) await write(url, old);
    return old;
  }

  Future<Uint8List?> _readFile(File file) async {
    try {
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
    if (legacyDirectory != null) {
      try {
        await File(_legacyFile(url)).delete();
      } catch (_) {}
    }
  }

  Future<void> _serial = Future.value();

  /// Import existing legacy cache without deleting it or replacing newer art.
  /// The legacy file names are already hashes, and no network is contacted.
  Future<void> migrateLegacy() {
    final legacy = legacyDirectory;
    if (legacy == null || byteLimit != null || fileLimit != null)
      return Future.value();
    return _serial = _serial.then((_) async {
      try {
        if (!await legacy.exists()) return;
        await directory.create(recursive: true);
        await for (final entry in legacy.list(followLinks: false)) {
          if (entry is! File) continue;
          final name = entry.uri.pathSegments.last;
          if (!RegExp(r'^[a-f0-9]{64}\.poster$').hasMatch(name)) continue;
          final target = File('${directory.path}/$name');
          if (await target.exists()) continue;
          final size = await entry.length();
          if (size <= 0 || size > imageLimit) continue;
          final temp = File(
            '${target.path}.${DateTime.now().microsecondsSinceEpoch}.part',
          );
          try {
            final original = await entry.readAsBytes();
            final compressed =
                await thumbnailEncoder?.call(original) ?? original;
            if (compressed.isEmpty || compressed.length > imageLimit) continue;
            await temp.writeAsBytes(compressed, flush: true);
            if (!await target.exists()) await temp.rename(target.path);
          } finally {
            if (await temp.exists()) await temp.delete();
          }
        }
      } catch (_) {
        // Storage pressure must leave the original intact. Lazy reads can retry.
      }
    });
  }

  Future<void> write(String url, Uint8List data) {
    if (data.isEmpty ||
        data.length > imageLimit ||
        (byteLimit != null && data.length > byteLimit!) ||
        (fileLimit != null && fileLimit! <= 0))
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
          final compressed = await thumbnailEncoder?.call(data) ?? data;
          if (compressed.isEmpty || compressed.length > imageLimit) return;
          await tmp.writeAsBytes(compressed, flush: true);
          await tmp.rename(file.path);
        } finally {
          if (await tmp.exists()) await tmp.delete();
        }
        // Durable user artwork is not an LRU cache. Do not walk thousands
        // of files for every successful write and do not evict valid images.
        if (byteLimit == null && fileLimit == null) return;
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
          if ((fileLimit == null || count <= fileLimit!) &&
              (byteLimit == null || bytes <= byteLimit!))
            break;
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
