import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/storage/webdav_catalog.dart';

/// Index storage is independent of Hive's append log. Recover previous
/// unencrypted Hive 2 string frames read-only, and write alternating compact
/// snapshots. Never truncate, compact, or delete the old Hive file.
class WebDavCatalogStore {
  WebDavCatalogStore(this.documents, this.scope, {Directory? legacyDirectory})
    : legacy = legacyDirectory ?? documents {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(scope)) {
      throw const FormatException('Invalid catalog scope');
    }
  }
  final Directory documents, legacy;
  final String scope;
  // Allow large libraries with long filenames and metadata to grow beyond
  // the previous 128 MiB ceiling. Keep save and restore bounded identically.
  static const _maxBytes = 256 * 1024 * 1024;
  int? _active;
  int _generation = 0;
  int _largestKnownCount = 0;
  final _unreadableSlots = <int>{};
  String get sessionKey => '${documents.absolute.path}/$scope';
  Directory get _dir => Directory('${documents.path}/baka_webdav_catalog_v3');
  File _slot(int n) => File('${_dir.path}/$scope.$n.json.gz');
  File get _online => File('${_dir.path}/$scope.online');

  /// Failure is explicit, and never converted into an empty library.
  Future<CatalogLoadResult> load(String root) async {
    // Modification times can tie (filesystem timestamp granularity) or
    // move backwards. New snapshots carry their order in the same atomic
    // gzip payload; no sidecar can disagree after a crash.
    _active = null;
    _generation = 0;
    _largestKnownCount = 0;
    _unreadableSlots.clear();
    final slots = <(int, DateTime, int?, int?)>[];
    for (var i = 0; i < 2; i++) {
      final f = _slot(i);
      if (await f.exists()) {
        final header = await _readHeader(f);
        if (header.$1 != null && header.$1! > _generation) {
          _generation = header.$1!;
        }
        slots.add((i, await f.lastModified(), header.$1, header.$2));
      }
    }
    slots.sort((a, b) {
      if (a.$3 != null && b.$3 != null) return b.$3!.compareTo(a.$3!);
      final timestamp = b.$2.compareTo(a.$2);
      if (timestamp != 0) return timestamp;
      return (b.$3 ?? -1).compareTo(a.$3 ?? -1);
    });
    // Catalog scanning is append-only. A newer but shorter intact snapshot
    // cannot safely supersede a larger snapshot of the same source. Counted
    // snapshots avoid decoding the older slot in the ordinary case.
    WebDavCatalog? candidate;
    int? candidateSlot;
    for (final slot in slots) {
      if (candidate != null &&
          slot.$4 != null &&
          slot.$4! <= candidate.fileCount)
        continue;
      try {
        final data = await _inflate(_slot(slot.$1));
        final catalog = await WebDavCatalog.restoreJson(root, data);
        if (slot.$4 != null && catalog.fileCount != slot.$4) {
          throw const FormatException('Catalog video count changed on restore');
        }
        if (candidate == null || catalog.fileCount > candidate.fileCount) {
          candidate = catalog;
          candidateSlot = slot.$1;
        }
      } catch (_) {
        // Preserve an unreadable slot before ever replacing it.
        _unreadableSlots.add(slot.$1);
      }
    }
    // Previous failed-recovery attempts deliberately retained unreadable
    // snapshots. If one is now readable and contains more authorized media,
    // recover it without deleting the archived original.
    try {
      if (await _dir.exists()) {
        final archived = <(File, DateTime)>[];
        await for (final entry in _dir.list(followLinks: false)) {
          if (entry is! File ||
              !RegExp(
                '^${scope}\\.[01]\\.json\\.gz\\.unreadable\\.[0-9]+\$',
              ).hasMatch(entry.uri.pathSegments.last))
            continue;
          archived.add((entry, await entry.lastModified()));
        }
        archived.sort((a, b) => b.$2.compareTo(a.$2));
        for (final archive in archived.take(4)) {
          try {
            final header = await _readHeader(archive.$1);
            if (candidate != null &&
                header.$2 != null &&
                header.$2! <= candidate.fileCount)
              continue;
            final catalog = await WebDavCatalog.restoreJson(
              root,
              await _inflate(archive.$1),
            );
            if (header.$2 != null && catalog.fileCount != header.$2) continue;
            if (candidate == null || catalog.fileCount > candidate.fileCount) {
              candidate = catalog;
              candidateSlot = null;
              if (header.$1 != null && header.$1! > _generation)
                _generation = header.$1!;
            }
          } catch (_) {
            // Archives are never modified here.
          }
        }
      }
    } catch (_) {
      // An optional archive listing must not hide a valid active slot.
    }
    if (candidate != null) {
      _active = candidateSlot;
      _largestKnownCount = candidate.fileCount;
      final recovered =
          candidateSlot == null ||
          (slots.isNotEmpty && candidateSlot != slots.first.$1);
      return CatalogLoadResult(candidate, await online(), recovered);
    }
    bool damaged = slots.isNotEmpty;
    bool sawLegacyKey = false;
    for (final suffix in ['.hive', '.hivec']) {
      final f = File('${legacy.path}/webdav_catalog_v2$suffix');
      if (!await f.exists()) continue;
      try {
        final search = await _findFrames(f, scope);
        damaged = damaged || search.damaged;
        sawLegacyKey = sawLegacyKey || search.frames.isNotEmpty;
        for (final frame in search.frames.reversed) {
          final value = await _readFrame(f, frame, scope);
          if (value == null) continue;
          if (value.deleted) break;
          try {
            var catalog = await WebDavCatalog.restoreJson(root, value.text!);
            // Previous versions never intentionally shrank visited items on
            // a normal scan. A recent empty/short snapshot after a failed
            // restore must not erase an older intact, much larger index.
            final largest = search.largest;
            if (largest != null &&
                largest < frame &&
                search.largestSize > value.bytes * 1.4) {
              final prior = await _readFrame(f, largest, scope);
              if (prior?.text != null && prior?.deleted == false) {
                try {
                  final older = await WebDavCatalog.restoreJson(
                    root,
                    prior!.text!,
                  );
                  if (older.fileCount > catalog.fileCount) catalog = older;
                } catch (_) {}
              }
            }
            _largestKnownCount = catalog.fileCount;
            return CatalogLoadResult(catalog, await online(), true);
          } catch (_) {
            damaged = true;
          }
        }
      } catch (_) {
        damaged = true;
      }
    }
    if (damaged || sawLegacyKey) throw const CatalogRecoveryException();
    return CatalogLoadResult(WebDavCatalog(root), await online(), false);
  }

  Future<bool> online() async {
    try {
      if (await _online.exists())
        return (await _online.readAsString()) != 'false';
      final file = File('${legacy.path}/webdav_catalog_v2.hive');
      if (await file.exists()) {
        final key = 'online:$scope';
        final frames = await _findFrames(file, key);
        for (final n in frames.frames.reversed) {
          final v = await _readFrame(file, n, key);
          if (v == null || v.deleted) continue;
          if (v.text == 'false') return false;
          if (v.text == 'true') return true;
        }
      }
    } catch (_) {}
    return true;
  }

  Future<void> setOnline(bool enabled) async {
    await _dir.create(recursive: true);
    await _online.writeAsString(enabled ? 'true' : 'false', flush: true);
  }

  Future<void> preserveFailedSnapshots() async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    for (var i = 0; i < 2; i++) {
      final slot = _slot(i);
      if (await slot.exists())
        await slot.rename('${slot.path}.unreadable.$stamp');
    }
    _active = null;
    _generation = 0;
    _largestKnownCount = 0;
    _unreadableSlots.clear();
  }

  Future<int> save(WebDavCatalog catalog) async {
    // Do not replace either known-good slot until a new file has been
    // fully written and flushed. No append-log growth and no Hive writes.
    // Even a newly constructed writer must not overwrite a prior catalog.
    if (_generation == 0 &&
        _active == null &&
        (await _slot(0).exists() || await _slot(1).exists())) {
      await load(catalog.root);
    }
    final count = catalog.fileCount;
    if (count < _largestKnownCount) {
      throw const CatalogRecoveryException();
    }
    final data = await catalog.encodeJson();
    final generation = _generation + 1;
    // encodeJson produces an object. Insert the storage-only field before
    // version without decoding/re-encoding the entire media index.
    if (!data.startsWith('{')) {
      throw const FormatException('Invalid index snapshot');
    }
    // The catalog schema remains version 2: older releases ignore this
    // extra key and can still read the compressed snapshot. Stream the
    // prefix instead of allocating another copy of a large index.
    await _dir.create(recursive: true);
    final next = _active == 0 ? 1 : 0;
    final target = _slot(next);
    final temp = File('${target.path}.tmp');
    final sink = temp.openWrite();
    try {
      var uncompressedBytes = 0;
      final encoded = utf8.encoder
          .bind(_snapshotChunks(data, generation, count))
          .map((chunk) {
            uncompressedBytes += chunk.length;
            // Never announce a successful checkpoint that the reader rejects.
            if (uncompressedBytes > _maxBytes) {
              throw const FormatException('Index exceeds limit');
            }
            return chunk;
          });
      await sink.addStream(gzip.encoder.bind(encoded));
      await sink.flush();
      await sink.close();
      if (_unreadableSlots.contains(next) && await target.exists()) {
        final stamp = DateTime.now().microsecondsSinceEpoch;
        await target.copy('${target.path}.unreadable.$stamp');
      }
      await temp.rename(target.path);
      _unreadableSlots.remove(next);
      _active = next;
      _generation = generation;
      _largestKnownCount = count;
      return count;
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  static Stream<String> _snapshotChunks(
    String text,
    int generation,
    int count,
  ) async* {
    yield '{"_storageGeneration":$generation,"_storageVideoCount":$count,';
    const n = 64 * 1024;
    for (var offset = 1; offset < text.length;) {
      var end = (offset + n).clamp(0, text.length);
      // Keep a UTF-16 surrogate pair together across chunk boundaries.
      if (end < text.length &&
          end > offset &&
          text.codeUnitAt(end - 1) >= 0xd800 &&
          text.codeUnitAt(end - 1) <= 0xdbff)
        end--;
      yield text.substring(offset, end);
      offset = end;
    }
  }

  // Read only the short ASCII prefix. Full gzip integrity and catalog
  // validation still happen in load; a damaged header just falls back to
  // the legacy timestamp ordering and then the other slot.
  static Future<(int?, int?)> _readHeader(File file) async {
    try {
      const limit = 128;
      final prefix = <int>[];
      await for (final chunk in gzip.decoder.bind(file.openRead())) {
        prefix.addAll(chunk.take(limit - prefix.length));
        if (prefix.length >= limit) break;
      }
      final match = RegExp(
        r'^\{"_storageGeneration":([1-9][0-9]{0,15}),(?:"_storageVideoCount":([0-9]{1,10}),)?',
      ).firstMatch(String.fromCharCodes(prefix));
      return (
        int.tryParse(match?.group(1) ?? ''),
        int.tryParse(match?.group(2) ?? ''),
      );
    } catch (_) {
      return (null, null);
    }
  }

  static Future<String> _inflate(File file) async {
    var total = 0;
    final bytes = gzip.decoder.bind(file.openRead()).map((chunk) {
      total += chunk.length;
      if (total > _maxBytes) throw const FormatException('Index exceeds limit');
      return chunk;
    });
    return utf8.decoder.bind(bytes).join();
  }

  /// Hive 2 native VM frames: u32 length, UTF-8 string key (type 1,
  /// u8 key length), string value (type 4/u32 length), CRC32. We inspect
  /// only the selected account's key and verify the entire candidate CRC.
  /// A huge previous append log is never loaded into RAM.
  static Future<_FrameSearch> _findFrames(File file, String key) async {
    final raf = await file.open();
    final length = await raf.length();
    final matches = <int>[];
    int? largest;
    var largestSize = 0;
    bool damaged = false;
    final bytes = utf8.encode(key);
    try {
      var pos = 0;
      while (pos + 6 <= length) {
        await raf.setPosition(pos);
        final header = await raf.read(6);
        if (header.length < 6) {
          damaged = true;
          break;
        }
        final size = _u32(header);
        if (size < 8 || pos + size > length) {
          damaged = true;
          break;
        }
        if (header[4] == 1 &&
            header[5] == bytes.length &&
            size >= 6 + bytes.length + 4) {
          final actual = await raf.read(bytes.length);
          if (_same(actual, bytes)) {
            _append(matches, pos);
            if (size > largestSize) {
              largestSize = size;
              largest = pos;
            }
          }
        }
        pos += size;
      }
      if (pos != length) damaged = true;
      // A corrupt middle frame may hide later valid ones. Scan forward from
      // the damaged boundary, with overlap, for this exact key only.
      if (damaged && pos + 6 < length) {
        final needle = [1, bytes.length, ...bytes];
        final chunkSize = 1024 * 1024;
        var cursor = pos;
        var carry = <int>[];
        while (cursor < length) {
          await raf.setPosition(cursor);
          final chunk = await raf.read(chunkSize);
          if (chunk.isEmpty) break;
          final buffer = Uint8List.fromList([...carry, ...chunk]);
          final base = cursor - carry.length;
          for (var i = 0; i + needle.length <= buffer.length; i++) {
            if (buffer[i] != 1 || buffer[i + 1] != bytes.length) continue;
            var equal = true;
            for (var j = 2; j < needle.length; j++) {
              if (buffer[i + j] != needle[j]) {
                equal = false;
                break;
              }
            }
            final candidate = base + i - 4;
            if (equal && candidate >= 0) _append(matches, candidate);
          }
          final keep = needle.length - 1;
          carry = buffer.sublist(
            buffer.length > keep ? buffer.length - keep : 0,
          );
          cursor += chunk.length;
        }
      }
      matches.sort();
      return _FrameSearch(matches, damaged, largest, largestSize);
    } finally {
      await raf.close();
    }
  }

  static void _append(List<int> rows, int position) {
    if (rows.contains(position)) return;
    rows.add(position);
    if (rows.length > 24) rows.removeAt(0);
  }

  static int _u32(List<int> b, [int start = 0]) =>
      b[start] |
      (b[start + 1] << 8) |
      (b[start + 2] << 16) |
      (b[start + 3] << 24);
  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static final _crcTable = List<int>.generate(256, (value) {
    var c = value;
    for (var i = 0; i < 8; i++)
      c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1;
    return c;
  });

  static Future<_LegacyValue?> _readFrame(
    File file,
    int offset,
    String key,
  ) async {
    final raf = await file.open();
    try {
      final keyBytes = utf8.encode(key);
      await raf.setPosition(offset);
      final head = await raf.read(6 + keyBytes.length);
      if (head.length != 6 + keyBytes.length ||
          head[4] != 1 ||
          head[5] != keyBytes.length ||
          !_same(head.sublist(6), keyBytes))
        return null;
      final size = _u32(head);
      if (size < head.length + 4 ||
          size > _maxBytes + 1024 ||
          offset + size > await raf.length())
        return null;
      final deleted = size == head.length + 4;
      var valueLength = 0, valueOffset = 0;
      if (!deleted) {
        final typeAndLen = await raf.read(5);
        if (typeAndLen.length != 5 || typeAndLen[0] != 4) return null;
        valueLength = _u32(typeAndLen, 1);
        if (valueLength > _maxBytes ||
            head.length + 5 + valueLength + 4 != size)
          return null;
        valueOffset = offset + head.length + 5;
      }
      await raf.setPosition(offset + size - 4);
      final expected = _u32(await raf.read(4));
      var crc = 0xffffffff;
      await for (final chunk in file.openRead(offset, offset + size - 4)) {
        for (final b in chunk) crc = _crcTable[(crc ^ b) & 0xff] ^ (crc >> 8);
      }
      if ((crc ^ 0xffffffff) != expected) return null;
      if (deleted) return const _LegacyValue(null, true, 0);
      await raf.setPosition(valueOffset);
      final value = await raf.read(valueLength);
      if (value.length != valueLength) return null;
      final text = utf8.decode(value);
      return _LegacyValue(text, false, valueLength);
    } catch (_) {
      return null;
    } finally {
      await raf.close();
    }
  }
}

class CatalogLoadResult {
  const CatalogLoadResult(this.catalog, this.online, this.migrated);
  final WebDavCatalog catalog;
  final bool online, migrated;
}

class CatalogRecoveryException implements Exception {
  const CatalogRecoveryException();
}

class _FrameSearch {
  const _FrameSearch(this.frames, this.damaged, this.largest, this.largestSize);
  final List<int> frames;
  final bool damaged;
  final int? largest;
  final int largestSize;
}

class _LegacyValue {
  const _LegacyValue(this.text, this.deleted, this.bytes);
  final String? text;
  final bool deleted;
  final int bytes;
}
