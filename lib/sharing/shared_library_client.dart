import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:baka/playback/domain/playback_episode.dart';
import 'package:baka/playback/domain/playback_request.dart';

/// No underlying socket/HTTP exception or pairing credential leaves this API.
enum SharedLibraryFault {
  other,
  authorization,
  identity,
  diskSpace,
  sourceRevision,
  sourceDigest,
  transport,
}

class SharedLibraryException implements Exception {
  const SharedLibraryException(
    this.message, {
    this.fault = SharedLibraryFault.other,
  });
  final String message;
  final SharedLibraryFault fault;
  @override
  String toString() => message;
}

/// Explicit authenticated transfer-only retry response.
class SharedTransferDeferred implements Exception {
  const SharedTransferDeferred(this.playback);
  final bool playback;
  @override
  String toString() => '共享暂缓接收';
}

final _safeToken = RegExp(r'^[A-Za-z0-9_-]{32,128}$');
final _safeId = RegExp(r'^[A-Za-z0-9_-]{16,128}$');
final _certFingerprint = RegExp(r'^[a-f0-9]{64}$');

bool _privateIpv4(String host) {
  final parts = host.split('.');
  if (parts.length != 4 ||
      parts.any((p) => !RegExp(r'^(0|[1-9][0-9]{0,2})$').hasMatch(p))) {
    return false;
  }
  final n = parts.map(int.parse).toList();
  if (n.any((v) => v > 255) || n[3] == 0 || n[3] == 255) return false;
  return n[0] == 10 ||
      n[0] == 172 && n[1] >= 16 && n[1] <= 31 ||
      n[0] == 192 && n[1] == 168 ||
      n[0] == 169 && n[1] == 254;
}

/// Pairing is ephemeral. Do not serialize or log this object after scanning.
class SharedLibraryPairing {
  SharedLibraryPairing._(this.host, this.port, this.fingerprint, this._token);
  factory SharedLibraryPairing.fromJson(
    Map<dynamic, dynamic> json, {
    bool allowLoopbackForTesting = false,
  }) {
    final host = json['host'];
    final port = json['port'];
    final pin = json['fingerprint'];
    final token = json['token'];
    if (json['v'] != 1 ||
        host is! String ||
        !(_privateIpv4(host) ||
            allowLoopbackForTesting && host == '127.0.0.1') ||
        port is! int ||
        port < 1024 ||
        port > 65535 ||
        pin is! String ||
        !_certFingerprint.hasMatch(pin) ||
        token is! String ||
        !_safeToken.hasMatch(token)) {
      throw const SharedLibraryException('配对信息无效，请重新扫码');
    }
    return SharedLibraryPairing._(host, port, pin, token);
  }
  final String host, fingerprint;
  final int port;
  final String _token;
  Uri _uri(List<String> segments) =>
      Uri(scheme: 'https', host: host, port: port, pathSegments: segments);
  @override
  String toString() => 'SharedLibraryPairing(保密)';
}

class SharedLibraryItem {
  const SharedLibraryItem({
    required this.id,
    required this.title,
    required this.episode,
    required this.size,
    required this.filename,
    this.season,
    this.group,
    this.resumeId,
    this.resumeRevision,
    this.resumeGroup,
  });
  factory SharedLibraryItem._fromJson(Map<dynamic, dynamic> row) {
    final id = row['id'];
    final title = row['title'];
    final episode = row['episode'] ?? '';
    final size = row['size'];
    final filename = row['filename'];
    final season = row['season'];
    final group = row['group'];
    final resumeId = row['resumeId'];
    final resumeRevision = row['resumeRevision'];
    final resumeGroup = row['resumeGroup'];
    bool text(Object? s, int max) =>
        s is String &&
        s.length <= max &&
        !s.contains(RegExp(r'[\x00-\x1f\x7f]'));
    if (id is! String ||
        !_safeId.hasMatch(id) ||
        (group != null && (group is! String || !_safeId.hasMatch(group))) ||
        (resumeId == null) != (resumeRevision == null) ||
        (resumeGroup != null &&
            (group == null ||
                resumeId == null ||
                resumeGroup is! String ||
                !_certFingerprint.hasMatch(resumeGroup))) ||
        (resumeId != null &&
            (resumeId is! String || !_certFingerprint.hasMatch(resumeId))) ||
        (resumeRevision != null &&
            (resumeRevision is! String ||
                !_certFingerprint.hasMatch(resumeRevision))) ||
        !text(title, 512) ||
        (title as String).trim().isEmpty ||
        !text(episode, 256) ||
        !text(filename, 256) ||
        (filename as String).contains(RegExp(r'[/\\]')) ||
        filename.trim().isEmpty ||
        filename == '.' ||
        filename == '..' ||
        size is! int ||
        size <= 0 ||
        size > 0x1fffffffffffff ||
        season != null && (season is! int || season < 0 || season > 9999)) {
      throw const SharedLibraryException('共享片库格式无效');
    }
    return SharedLibraryItem(
      id: id,
      title: title,
      episode: episode as String,
      size: size,
      filename: filename,
      season: season as int?,
      group: group as String?,
      resumeId: resumeId as String?,
      resumeRevision: resumeRevision as String?,
      resumeGroup: resumeGroup as String?,
    );
  }
  final String id, title, episode, filename;
  final int size;
  final int? season;
  final String? group, resumeId, resumeRevision, resumeGroup;
}

/// Exact group/season metadata from the authenticated shared catalog. Never
/// infer siblings from a filename, display title, or remembered history.
List<SharedLibraryItem> sharedEpisodeGroup(
  SharedLibraryItem selected,
  Iterable<SharedLibraryItem> catalog,
) {
  final group = selected.group;
  if (group == null) return List.unmodifiable([selected]);
  final entries = <String, SharedLibraryItem>{
    selected.id: selected,
    for (final item in catalog)
      if (item.group == group &&
          item.resumeGroup == selected.resumeGroup &&
          item.id != selected.id)
        item.id: item,
  }.values.toList();
  int? number(SharedLibraryItem item) => int.tryParse(
    RegExp(r'^第\s*(\d+)\s*集$').firstMatch(item.episode)?.group(1) ?? '',
  );
  entries.sort((a, b) {
    final season = (a.season ?? 10000).compareTo(b.season ?? 10000);
    if (season != 0) return season;
    final episode = (number(a) ?? 0x7fffffff).compareTo(
      number(b) ?? 0x7fffffff,
    );
    if (episode != 0) return episode;
    final label = a.episode.compareTo(b.episode);
    return label != 0 ? label : a.id.compareTo(b.id);
  });
  return List.unmodifiable(entries);
}

/// Group provenance only. It never grants access to any file or peer.
String? sharedImportGroupIdentity(
  SharedLibraryClient client,
  SharedLibraryItem item,
) {
  if (item.group == null) return null;
  return sha256
      .convert(
        utf8.encode(
          item.resumeGroup != null
              ? 'shared-group-v2:${item.resumeGroup}'
              : 'shared-group-v1:${client.pairing.fingerprint}:${item.group}',
        ),
      )
      .toString();
}

/// Resume is matched only for an unchanged, authenticated opaque file slot.
/// Legacy peers retain their old session-scoped key. Never match by title,
/// expose source identifiers or grant access on the strength of history.
String sharedHistoryIdentity(
  SharedLibraryClient client,
  SharedLibraryItem item,
) => sha256
    .convert(
      utf8.encode(
        item.resumeId != null && item.resumeRevision != null
            ? 'shared-watch-v2:${item.resumeId}:${item.resumeRevision}:${item.size}'
            : client.pairing.fingerprint + ':' + item.id,
      ),
    )
    .toString();

class SharedLibraryClient {
  SharedLibraryClient(this.pairing) {
    // Empty trust store: even a CA-signed certificate cannot bypass this
    // session's explicit DER SHA256 pin. No system proxy or redirects.
    _http = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 12)
      ..badCertificateCallback = (certificate, host, port) =>
          _matchesPin(pairing, certificate, host, port);
  }

  final SharedLibraryPairing pairing;
  late final HttpClient _http;
  final _leases = <SharedLibraryPlayback>{};
  final _items = <String, SharedLibraryItem>{};
  bool _closed = false;
  Future<void>? _closing;

  static bool _matchesPin(
    SharedLibraryPairing pairing,
    X509Certificate certificate,
    String host,
    int port,
  ) {
    final now = DateTime.now();
    return host == pairing.host &&
        port == pairing.port &&
        !now.isBefore(certificate.startValidity) &&
        !now.isAfter(certificate.endValidity) &&
        _equal(sha256.convert(certificate.der).toString(), pairing.fingerprint);
  }

  static bool _equal(String a, String b) {
    if (a.length != b.length) return false;
    var x = 0;
    for (var i = 0; i < a.length; i++) {
      x |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return x == 0;
  }

  Future<HttpClientResponse> _request(
    String method,
    List<String> path, {
    String? range,
    bool verifyChunk = false,
  }) async {
    if (_closed) throw const SharedLibraryException('连接已断开，请重新配对');
    try {
      final request = await _http
          .openUrl(method, pairing._uri(path))
          .timeout(const Duration(seconds: 12));
      request.followRedirects = false;
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ' + pairing._token,
      );
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      if (verifyChunk) request.headers.set('X-Baka-Verify-Sha256', '1');
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      if (_closed) {
        await response.listen(null).cancel();
        throw const SharedLibraryException('连接已断开，请重新配对');
      }
      return response;
    } on SharedLibraryException {
      rethrow;
    } on HandshakeException {
      throw const SharedLibraryException(
        '共享设备证书不匹配，请重新配对',
        fault: SharedLibraryFault.identity,
      );
    } catch (_) {
      throw const SharedLibraryException(
        '共享设备连接中断，请检查直连状态',
        fault: SharedLibraryFault.transport,
      );
    }
  }

  Future<List<SharedLibraryItem>> list() async {
    final response = await _request('GET', const ['v1', 'library']);
    if (response.statusCode != 200 ||
        response.headers
                    .value(HttpHeaders.contentEncodingHeader)
                    ?.toLowerCase() !=
                null &&
            response.headers
                    .value(HttpHeaders.contentEncodingHeader)
                    ?.toLowerCase() !=
                'identity') {
      await response.listen(null).cancel();
      if (response.statusCode == 401 ||
          response.statusCode == 403 ||
          response.statusCode == 410) {
        throw const SharedLibraryException(
          '共享授权已失效，请重新配对',
          fault: SharedLibraryFault.authorization,
        );
      }
      throw const SharedLibraryException('共享设备拒绝读取片库');
    }
    const limit = 4 * 1024 * 1024;
    final bytes = <int>[];
    try {
      if (response.contentLength > limit) {
        await response.listen(null).cancel();
        throw const SharedLibraryException('共享片库过大');
      }
      await for (final chunk in response.timeout(const Duration(seconds: 15))) {
        if (chunk.length > limit - bytes.length) {
          throw const SharedLibraryException('共享片库过大');
        }
        bytes.addAll(chunk);
      }
      final value = jsonDecode(utf8.decode(bytes));
      if (value is! Map ||
          value['version'] != 1 ||
          value['items'] is! List ||
          (value['items'] as List).length > 10000) {
        throw const SharedLibraryException('共享片库格式无效');
      }
      final items = <String, SharedLibraryItem>{};
      final resumeIds = <String>{};
      for (final entry in value['items'] as List) {
        if (entry is! Map) throw const SharedLibraryException('共享片库格式无效');
        final item = SharedLibraryItem._fromJson(entry);
        if (items.containsKey(item.id) ||
            (item.resumeId != null && !resumeIds.add(item.resumeId!))) {
          throw const SharedLibraryException('共享片库存在重复条目');
        }
        items[item.id] = item;
      }
      if (_closed) throw const SharedLibraryException('连接已断开，请重新配对');
      _items
        ..clear()
        ..addAll(items);
      return List.unmodifiable(items.values);
    } on SharedLibraryException {
      rethrow;
    } catch (_) {
      throw const SharedLibraryException('共享片库读取失败，请重试');
    }
  }

  static const verifiedChunkSize = 4 * 1024 * 1024;
  Future<Uint8List> readVerifiedChunk(
    SharedLibraryItem item,
    int offset,
    int length,
  ) async {
    if (_closed ||
        !identical(_items[item.id], item) ||
        offset < 0 ||
        length <= 0 ||
        length > verifiedChunkSize ||
        offset >= item.size ||
        length > item.size - offset)
      throw const SharedLibraryException('传输文件或区间无效');
    final end = offset + length - 1;
    final response = await _request(
      'GET',
      ['v1', 'media', item.id],
      range: 'bytes=$offset-$end',
      verifyChunk: true,
    );
    if (response.statusCode == HttpStatus.serviceUnavailable) {
      final reason = response.headers.value('X-Baka-Transfer-Wait');
      if (reason == 'playback' || reason == 'busy') {
        await response.listen(null).cancel();
        throw SharedTransferDeferred(reason == 'playback');
      }
    }
    final digest = response.headers.value('X-Baka-Sha256');
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (response.statusCode != 206 ||
        response.contentLength != length ||
        response.headers.value(HttpHeaders.contentRangeHeader) !=
            'bytes $offset-$end/${item.size}' ||
        (encoding != null && encoding.toLowerCase() != 'identity') ||
        digest == null ||
        !_certFingerprint.hasMatch(digest)) {
      await response.listen(null).cancel();
      throw const SharedLibraryException('共享文件已变更或对方版本不支持校验传输');
    }
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in response.timeout(const Duration(seconds: 15))) {
        if (bytes.length + chunk.length > length)
          throw const SharedLibraryException('接收文件长度异常');
        bytes.add(chunk);
      }
      final result = bytes.takeBytes();
      if (_closed ||
          result.length != length ||
          !_equal(sha256.convert(result).toString(), digest))
        throw const SharedLibraryException('接收文件校验失败，请重试');
      return result;
    } on SharedLibraryException {
      rethrow;
    } catch (_) {
      throw const SharedLibraryException('接收中断，可稍后继续');
    }
  }

  static const maxDigestRange = 8 * verifiedChunkSize;

  /// A bounded hash of the remote journal-block digests. No media body is
  /// transferred, even for an 80GB interrupted copy.
  Future<String> readPrefixDigest(
    SharedLibraryItem item,
    int offset,
    int length,
  ) async {
    if (_closed ||
        !identical(_items[item.id], item) ||
        item.resumeId == null ||
        offset < 0 ||
        offset % verifiedChunkSize != 0 ||
        length <= 0 ||
        length > maxDigestRange ||
        offset >= item.size ||
        length > item.size - offset ||
        (offset + length != item.size && length % verifiedChunkSize != 0)) {
      throw const SharedLibraryException('续传校验区间无效');
    }
    final end = offset + length - 1;
    final response = await _request(
      'GET',
      ['v1', 'digest', item.id],
      range: 'bytes=$offset-$end',
      verifyChunk: true,
    );
    if (response.statusCode == HttpStatus.serviceUnavailable) {
      final reason = response.headers.value('X-Baka-Transfer-Wait');
      if (reason == 'playback' || reason == 'busy') {
        await response.listen(null).cancel();
        throw SharedTransferDeferred(reason == 'playback');
      }
    }
    final digest = response.headers.value('X-Baka-Digest-Sha256');
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (response.statusCode != 206 ||
        response.contentLength != 0 ||
        response.headers.value(HttpHeaders.contentRangeHeader) !=
            'bytes $offset-$end/${item.size}' ||
        (encoding != null && encoding.toLowerCase() != 'identity') ||
        digest == null ||
        !_certFingerprint.hasMatch(digest)) {
      await response.listen(null).cancel();
      throw const SharedLibraryException(
        '续传校验失败，已保留下载进度',
        fault: SharedLibraryFault.sourceDigest,
      );
    }
    await response.drain<void>().timeout(const Duration(seconds: 15));
    if (_closed) throw const SharedLibraryException('连接已断开，请重新配对');
    return digest;
  }

  Future<SharedLibraryPlayback> open(SharedLibraryItem item) async {
    if (_closed || !identical(_items[item.id], item)) {
      throw const SharedLibraryException('片库已更新，请重新选择影片');
    }
    // Only this authenticated catalog supplies siblings. Each remains a
    // separate, host-validated media entry with its own loopback capability.
    final entries = sharedEpisodeGroup(item, _items.values);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed ||
        entries.any((entry) => !identical(_items[entry.id], entry))) {
      await server.close(force: true);
      throw const SharedLibraryException('片库已更新，请重新选择影片');
    }
    final lease = SharedLibraryPlayback._(this, item, entries, server);
    _leases.add(lease);
    server.listen(
      lease._serve,
      onError: (Object _) {
        unawaited(lease.close());
      },
    );
    return lease;
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _closed = true;
    _http.close(force: true);
    final leases = _leases.toList();
    await Future.wait(leases.map((lease) => lease.close()));
    _items.clear();
  }
}

class _ByteRange {
  const _ByteRange(this.start, this.end);
  final int start, end;
  int get length => end - start + 1;

  static _ByteRange? parse(String header, int size) {
    final match = RegExp(
      r'^bytes=(\d*)-(\d*)$',
      caseSensitive: false,
    ).firstMatch(header);
    if (match == null || match[1]!.isEmpty && match[2]!.isEmpty) return null;
    final start = int.tryParse(match[1]!);
    final end = int.tryParse(match[2]!);
    if (match[1]!.isEmpty) {
      if (end == null || end <= 0) return null;
      return _ByteRange(max(0, size - end), size - 1);
    }
    if (start == null ||
        start < 0 ||
        start >= size ||
        match[2]!.isNotEmpty && (end == null || end < start))
      return null;
    return _ByteRange(start, min(size - 1, end ?? size - 1));
  }
}

/// A short-lived local streaming capability. The remote token and address
/// never enter mpv, a PlaybackRequest, or a media URL. Closing revokes the
/// loopback capability, and closes active serving connections immediately.
class SharedLibraryPlayback {
  SharedLibraryPlayback._(this._client, this.item, this._entries, this._server)
    : _port = _server.port {
    final random = Random.secure();
    for (final entry in _entries) {
      String path;
      do {
        final secret = base64UrlEncode(
          List.generate(32, (_) => random.nextInt(256)),
        ).replaceAll('=', '');
        path = '/$secret/media';
      } while (_routes.containsKey(path));
      _routes[path] = entry;
      _urls[entry.id] = 'http://127.0.0.1:$_port$path';
    }
  }
  final SharedLibraryClient _client;
  final SharedLibraryItem item;
  final List<SharedLibraryItem> _entries;
  final HttpServer _server;
  final int _port;
  final _routes = <String, SharedLibraryItem>{};
  final _urls = <String, String>{};
  final _active = <HttpClientRequest>{};
  bool _closed = false;
  Future<void>? _closing;

  // Preserve the original entry's stream URL for existing callers.
  String get url => _urls[item.id]!;

  String _episodeLabel(SharedLibraryItem entry) => entry.episode.isEmpty
      ? (_entries.length > 1 ? entry.filename : entry.title)
      : entry.episode;
  bool get _multiSeason =>
      _entries.map((entry) => entry.season).toSet().length > 1;
  String _seasonLabel(SharedLibraryItem entry) => entry.season == null
      ? '季数未知'
      : entry.season == 0
      ? '特别篇'
      : '季 ${entry.season}';
  String _pickerLabel(SharedLibraryItem entry) => _multiSeason
      ? '${_seasonLabel(entry)} · ${_episodeLabel(entry)}'
      : _episodeLabel(entry);
  String _historyLabel(SharedLibraryItem entry) =>
      entry.season != null || _multiSeason
      ? '${_seasonLabel(entry)} · ${_episodeLabel(entry)}'
      : entry.episode;

  late final PlaybackRequest request = PlaybackRequest(
    source: '_shared',
    episodeIndex: _entries.indexOf(item),
    lineIndex: 1,
    episodes: List.unmodifiable([
      for (final entry in _entries)
        PlaybackEpisode(
          title: _pickerLabel(entry),
          lines: List.unmodifiable([_urls[entry.id]!]),
        ),
    ]),
    metadata: {
      'title': item.title,
      'episodeTitle': item.episode,
      'sourceDisplayName': '离线共享',
      // Hashed session/item identities only. Never let a switched episode
      // overwrite another entry's watch history or picture preferences.
      'sharedIdentity': sharedHistoryIdentity(_client, item),
      'sharedEpisodeHistory': List.unmodifiable([
        for (final entry in _entries)
          Map<String, String>.unmodifiable({
            'identity': sharedHistoryIdentity(_client, entry),
            'title': entry.title,
            'episode': _historyLabel(entry),
          }),
      ]),
      'episodeSeries':
          _entries.length > 1 ||
          item.season != null ||
          (item.group != null &&
              RegExp(r'^第\s*\d+\s*集$').hasMatch(item.episode)),
      if (_multiSeason)
        // -2 is an explicit "unknown season" bucket, never season one.
        'episodeSeasons': List.unmodifiable(
          _entries.map((e) => e.season ?? -2),
        ),
      'id': 0,
    },
  );

  Future<void> _finish(
    HttpResponse response,
    int status, {
    int? rangeSize,
  }) async {
    response.statusCode = status;
    if (rangeSize != null)
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */' + rangeSize.toString(),
      );
    response.contentLength = 0;
    await response.close();
  }

  Future<void> _serve(HttpRequest request) async {
    final downstream = request.response;
    HttpClientResponse? upstream;
    var headersSent = false;
    try {
      final item = _routes[request.uri.path];
      if (_closed ||
          _client._closed ||
          request.uri.hasQuery ||
          request.uri.hasFragment ||
          item == null ||
          !identical(_client._items[item.id], item)) {
        await _finish(downstream, 404);
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        await _finish(downstream, 405);
        return;
      }
      final headers = request.headers[HttpHeaders.rangeHeader];
      final range = headers == null || headers.length != 1
          ? null
          : _ByteRange.parse(headers.single, item.size);
      if (headers != null && range == null) {
        await _finish(downstream, 416, rangeSize: item.size);
        return;
      }
      if (_mediaClients.length >= 6) {
        await _finish(downstream, 503);
        return;
      }
      // Each loopback request owns its upstream client, so closing this
      // lease aborts its media sockets without closing the pairing/list.
      final client =
          HttpClient(context: SecurityContext(withTrustedRoots: false))
            ..findProxy = ((_) => 'DIRECT')
            ..autoUncompress = false
            ..connectionTimeout = const Duration(seconds: 12)
            ..badCertificateCallback = (cert, host, port) =>
                SharedLibraryClient._matchesPin(
                  _client.pairing,
                  cert,
                  host,
                  port,
                );
      _mediaClients.add(client);
      try {
        final remote = await client
            .openUrl(
              request.method,
              _client.pairing._uri(['v1', 'media', item.id]),
            )
            .timeout(const Duration(seconds: 12));
        if (_closed) {
          remote.abort();
          return;
        }
        remote.followRedirects = false;
        remote.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ' + _client.pairing._token,
        );
        remote.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (range != null)
          remote.headers.set(
            HttpHeaders.rangeHeader,
            'bytes=' + range.start.toString() + '-' + range.end.toString(),
          );
        _active.add(remote);
        try {
          upstream = await remote.close().timeout(const Duration(seconds: 15));
        } finally {
          _active.remove(remote);
        }
        final remoteResponse = upstream;
        if (_closed) {
          await remoteResponse.listen(null).cancel();
          return;
        }
        if (const {
          401,
          403,
          404,
          410,
          416,
        }.contains(remoteResponse.statusCode)) {
          await remoteResponse.listen(null).cancel();
          await _finish(
            downstream,
            remoteResponse.statusCode,
            rangeSize: remoteResponse.statusCode == 416 ? item.size : null,
          );
          return;
        }
        final length = range?.length ?? item.size;
        final expectedRange = range == null
            ? null
            : 'bytes ' +
                  range.start.toString() +
                  '-' +
                  range.end.toString() +
                  '/' +
                  item.size.toString();
        final encoding = remoteResponse.headers.value(
          HttpHeaders.contentEncodingHeader,
        );
        if (remoteResponse.statusCode != (range == null ? 200 : 206) ||
            remoteResponse.contentLength != length ||
            remoteResponse.headers.value(HttpHeaders.contentRangeHeader) !=
                expectedRange ||
            (encoding != null && encoding.toLowerCase() != 'identity')) {
          await remoteResponse.listen(null).cancel();
          await _finish(downstream, 502);
          return;
        }
        final mime = remoteResponse.headers.contentType?.mimeType;
        downstream.statusCode = remoteResponse.statusCode;
        downstream.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        downstream.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        downstream.headers.set(
          HttpHeaders.contentTypeHeader,
          mime != null &&
                  (mime.startsWith('video/') || mime.startsWith('audio/'))
              ? mime
              : 'application/octet-stream',
        );
        if (expectedRange != null) {
          downstream.headers.set(HttpHeaders.contentRangeHeader, expectedRange);
        }
        downstream.contentLength = length;
        headersSent = true;
        if (request.method == 'HEAD') {
          await remoteResponse.listen(null).cancel();
          await downstream.close();
          return;
        }

        // Stream directly; pause the socket on backpressure, no file copy.
        final counted = remoteResponse.timeout(const Duration(seconds: 30));
        var transferred = 0;
        final stream = counted.map((chunk) {
          transferred += chunk.length;
          if (transferred > length || _closed)
            throw const SharedLibraryException('共享传输中断');
          return chunk;
        });
        // HttpResponse.addStream takes responsibility for backpressure.
        await downstream.addStream(stream);
        if (transferred != length)
          throw const SharedLibraryException('共享传输不完整');
        await downstream.close();
      } finally {
        _mediaClients.remove(client);
        client.close(force: true);
      }
    } catch (_) {
      try {
        if (!headersSent)
          await _finish(downstream, 502);
        else
          await downstream.close();
      } catch (_) {
        /* player disconnected */
      }
    }
  }

  final _mediaClients = <HttpClient>{};
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _closed = true;
    _client._leases.remove(this);
    for (final request in _active.toList()) {
      request.abort();
    }
    for (final client in _mediaClients.toList()) {
      client.close(force: true);
    }
    await _server.close(force: true);
  }
}
