import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:baka/services/download/download_bandwidth_governor.dart';
import 'package:path/path.dart' as paths;

/// Only private IPv4 group-owner addresses can host a shared download session.
/// Loopback is opt-in for isolated regression tests; never bind a wildcard.
bool isSharedMediaPrivateAddress(
  InternetAddress address, {
  bool allowLoopbackForTesting = false,
}) {
  if (address.type != InternetAddressType.IPv4) return false;
  final b = address.rawAddress;
  if (b.length != 4 || b[3] == 255) return false;
  if (allowLoopbackForTesting && b[0] == 127 && b[3] != 0) return true;
  return (b[0] == 10 ||
          b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
          b[0] == 192 && b[1] == 168) &&
      b[3] != 0;
}

String _opaque(int count) {
  final random = Random.secure();
  return base64Url
      .encode(List<int>.generate(count, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

/// Public session information. The TLS key is never serialized here.
class SharedMediaPairing {
  SharedMediaPairing({
    required this.host,
    required this.port,
    required this.fingerprint,
    required this.token,
    bool allowLoopbackForTesting = false,
  }) {
    final address = InternetAddress.tryParse(host);
    if (address == null ||
        address.address != host ||
        !isSharedMediaPrivateAddress(
          address,
          allowLoopbackForTesting: allowLoopbackForTesting,
        ) ||
        port < 1 ||
        port > 65535 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint) ||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) {
      throw const FormatException('无效共享连接');
    }
    final raw = base64Url.decode(base64Url.normalize(token));
    if (raw.length != 32 ||
        base64Url.encode(raw).replaceAll('=', '') != token) {
      throw const FormatException('无效共享连接');
    }
  }
  final String host;
  final int port;
  final String fingerprint;
  final String token;

  Map<String, dynamic> toJson() => {
    'v': 1,
    'host': host,
    'port': port,
    'fingerprint': fingerprint,
    'token': token,
  };
  String toShareString() => jsonEncode(toJson());
}

enum SharedIdentityBackend { androidNative, localDart }

/// Ephemeral, one-use EC or RSA TLS identity.
/// Only the certificate DER fingerprint can be sent to the peer.
class SharedMediaTlsIdentity {
  SharedMediaTlsIdentity({
    required List<int> certificateDer,
    required List<int> privateKeyPkcs8,
    this.backend = SharedIdentityBackend.androidNative,
  }) : _certificateDer = Uint8List.fromList(certificateDer),
       _privateKeyPkcs8 = Uint8List.fromList(privateKeyPkcs8) {
    if (_certificateDer.isEmpty ||
        _certificateDer.length > 32768 ||
        _privateKeyPkcs8.isEmpty ||
        _privateKeyPkcs8.length > 32768) {
      throw const FormatException('无法创建加密身份');
    }
  }
  final SharedIdentityBackend backend;
  final Uint8List _certificateDer;
  final Uint8List _privateKeyPkcs8;
  bool _used = false;
  SecurityContext? _prepared;

  String get fingerprint => sha256.convert(_certificateDer).toString();

  static List<int> _pem(String label, Uint8List bytes) {
    final encoded = base64Encode(bytes);
    final lines = <String>[];
    for (var offset = 0; offset < encoded.length; offset += 64) {
      lines.add(encoded.substring(offset, min(offset + 64, encoded.length)));
    }
    return utf8.encode(
      '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n',
    );
  }

  void discard() {
    _used = true;
    _prepared = null;
    _privateKeyPkcs8.fillRange(0, _privateKeyPkcs8.length, 0);
  }

  /// Load and validate the bytes with Dart's TLS implementation before
  /// attempting to bind. The context stays one-use and is never persisted.
  void prepare() {
    if (_used) throw StateError('加密身份已使用');
    if (_prepared != null) return;
    final context = SecurityContext(withTrustedRoots: false)
      ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_2;
    List<int>? secretPem;
    try {
      context.useCertificateChainBytes(_pem('CERTIFICATE', _certificateDer));
      secretPem = _pem('PRIVATE KEY', _privateKeyPkcs8);
      context.usePrivateKeyBytes(secretPem);
      _prepared = context;
    } catch (_) {
      _used = true;
      rethrow;
    } finally {
      _privateKeyPkcs8.fillRange(0, _privateKeyPkcs8.length, 0);
      if (secretPem != null) secretPem.fillRange(0, secretPem.length, 0);
    }
  }

  SecurityContext consume() {
    prepare();
    _used = true;
    final context = _prepared!;
    _prepared = null;
    return context;
  }
}

/// Startup diagnostics are fixed strings; no server address, file path,
/// private key or platform exception text is included.
enum SharedMediaStartStage {
  address,
  storage,
  noFiles,
  identity,
  bind,
  cancelled,
}

/// Allowlisted native or Dart classification; never include exception messages.
enum SharedIdentityFault {
  notAttempted,
  platformUnavailable,
  platformFailure,
  platformTimeout,
  localCrypto,
  keyGeneration,
  keyEncoding,
  signature,
  certificateParse,
  certificateVerify,
  invalidPayload,
  tlsContext,
}

class SharedMediaStartException implements Exception {
  const SharedMediaStartException(this.stage);
  final SharedMediaStartStage stage;

  String get message => switch (stage) {
    SharedMediaStartStage.address => '直连地址尚不可用，请停止共享后重新连接',
    SharedMediaStartStage.storage => '无法验证本机下载目录，请检查已下载影片',
    SharedMediaStartStage.noFiles => '没有通过完整性检查的原片，请确认本机缓存中有已完成的影片',
    SharedMediaStartStage.identity => '无法建立本机加密身份，请重试',
    SharedMediaStartStage.bind => '无法开启直连加密服务，请停止共享后重新连接',
    SharedMediaStartStage.cancelled => '共享连接已取消',
  };
  @override
  String toString() => message;
}

class SharedMediaIdentityException extends SharedMediaStartException {
  const SharedMediaIdentityException(this.primary, this.fallback)
    : super(SharedMediaStartStage.identity);
  final SharedIdentityFault primary;
  final SharedIdentityFault fallback;
}

/// Group formation can be reported before the kernel has installed its local
/// address. Retry only EADDRNOTAVAIL, using the same pinned address and TLS
/// context. Never fall back to wildcard, loopback, LAN or plaintext.
Future<T> bindSharedMediaWithRetry<T>(
  Future<T> Function() bind, {
  bool Function()? isCurrent,
  Future<void> Function(Duration)? delay,
}) async {
  const waits = [
    Duration(milliseconds: 200),
    Duration(milliseconds: 500),
    Duration(seconds: 1),
  ];
  for (var attempt = 0; ; attempt++) {
    if (isCurrent?.call() == false) {
      throw const SharedMediaStartException(SharedMediaStartStage.cancelled);
    }
    try {
      return await bind();
    } on SocketException catch (error) {
      final code = error.osError?.errorCode;
      final notReady = code == 99 || code == 49 || code == 10049;
      if (!notReady || attempt >= waits.length) {
        throw SharedMediaStartException(
          notReady ? SharedMediaStartStage.address : SharedMediaStartStage.bind,
        );
      }
      await (delay ?? Future<void>.delayed)(waits[attempt]);
    } on SharedMediaStartException {
      rethrow;
    } catch (_) {
      throw const SharedMediaStartException(SharedMediaStartStage.bind);
    }
  }
}

/// The caller enumerates existing completed download tasks. It cannot
/// accidentally expose an arbitrary path: the server additionally checks
/// canonical path, media extension, completed length and live authorization.
class SharedLibraryItem {
  const SharedLibraryItem({
    required this.filePath,
    required this.title,
    required this.filename,
    this.episode,
    this.season,
    this.expectedSize,
    this.groupKey,
    required this.isStillAuthorized,
  });
  final String filePath, title, filename;
  final String? episode;
  // Host-private grouping key, never transmitted. A session-random alias is emitted.
  final String? groupKey;
  final int? season, expectedSize;
  final bool Function() isStillAuthorized;
}

/// Any externally sourced metadata is bounded and never allowed to expose a
/// source URL, credentials, filesystem location or control characters.
String sharedMediaLabel(
  String value, {
  String fallback = '影片',
  int limit = 200,
}) {
  var text = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
  if (text.isEmpty ||
      RegExp(
        r'https?://|file://|emby://|[\\/]|(?:token|password|passwd|api[_-]?key|authorization)\s*[:=]|[?&][A-Za-z0-9_]+=',
        caseSensitive: false,
      ).hasMatch(text))
    return fallback;
  if (text.runes.length > limit) {
    text = String.fromCharCodes(text.runes.take(limit));
  }
  return text;
}

const _extensions = {
  '.mp4',
  '.mkv',
  '.mov',
  '.webm',
  '.avi',
  '.ts',
  '.m2ts',
  '.flv',
  '.mpeg',
  '.mpg',
  '.m4v',
  '.wmv',
  '.3gp',
  '.ogv',
  '.vob',
};

bool _isMediaName(String path) {
  final name = paths.basename(path).toLowerCase();
  return !RegExp(
        r'(?:^|[._-])(?:part|partial|tmp|temp|crdownload)(?:[._-]|$)',
      ).hasMatch(name) &&
      _extensions.contains(paths.extension(name));
}

class _Entry {
  const _Entry(
    this.id,
    this.item,
    this.path,
    this.size,
    this.modified, {
    this.group,
    this.resumeId,
    this.resumeRevision,
    this.resumeGroup,
  });
  final String? group, resumeId, resumeRevision, resumeGroup;
  final String id;
  final SharedLibraryItem item;
  final String path;
  final int size;
  final DateTime modified;
  Map<String, dynamic> metadata() => {
    'id': id,
    if (group != null) 'group': group,
    if (group != null && resumeGroup != null) 'resumeGroup': resumeGroup,
    if (resumeId != null && resumeRevision != null) ...{
      'resumeId': resumeId,
      'resumeRevision': resumeRevision,
    },
    'title': sharedMediaLabel(item.title),
    'episode': item.episode == null
        ? null
        : sharedMediaLabel(item.episode!, fallback: '分集', limit: 100),
    if (item.season != null && item.season! >= 0 && item.season! <= 999)
      'season': item.season,
    'size': size,
    'filename': sharedMediaLabel(
      item.filename,
      fallback: 'video${paths.extension(path)}',
      limit: 150,
    ),
  };
}

/// Dedicated local TLS server for app-owned downloaded files. There are no
/// writes, redirects, external lookups, upstream credentials or URL queries.
class SharedMediaServer {
  SharedMediaServer._(
    this._server,
    this._root,
    this._lexicalRoot,
    this._entries,
    this._pairing,
    this._bandwidth,
  );
  final HttpServer _server;
  final String _root, _lexicalRoot;
  final Map<String, _Entry> _entries;
  final SharedMediaPairing _pairing;
  final DownloadBandwidthGovernor _bandwidth;
  bool _closed = false;
  int _activeRequests = 0;
  Future<void>? _stopping;
  final _opened = <RandomAccessFile>{};
  final _requests = <Future<void>>{};
  static const maxItems = 10000;
  static const maxConcurrentRequests = 8;
  static const streamChunkSize = 128 * 1024;
  static const verifiedChunkSize = 4 * 1024 * 1024;
  static const maxDigestRange = 8 * verifiedChunkSize;

  bool get running => !_closed;
  SharedMediaPairing get pairing {
    if (_closed) throw StateError('共享已停止');
    return _pairing;
  }

  int get itemCount => _entries.length;

  static Future<SharedMediaServer> start({
    required InternetAddress host,
    int port = 0,
    required SharedMediaTlsIdentity identity,
    required Directory root,
    required Iterable<SharedLibraryItem> candidates,
    bool allowLoopbackForTesting = false,
    DownloadBandwidthGovernor? bandwidth,
    bool Function()? isCurrent,
    List<int>? resumeKey,
  }) async {
    if (!isSharedMediaPrivateAddress(
          host,
          allowLoopbackForTesting: allowLoopbackForTesting,
        ) ||
        port < 0 ||
        port > 65535)
      throw const SharedMediaStartException(SharedMediaStartStage.address);
    late final String canonicalRoot;
    final normalizedRoot = paths.normalize(root.absolute.path);
    try {
      canonicalRoot = paths.normalize(await root.resolveSymbolicLinks());
    } catch (_) {
      throw const SharedMediaStartException(SharedMediaStartStage.storage);
    }
    // Android's /data/user/0 may be a trusted system alias for /data/data.
    // Reject a root that itself is a symlink, but tolerate ancestor aliases
    // by mapping app-owned descendant paths into the canonical root.
    try {
      if (await FileSystemEntity.type(normalizedRoot, followLinks: false) !=
              FileSystemEntityType.directory ||
          await FileSystemEntity.type(canonicalRoot, followLinks: false) !=
              FileSystemEntityType.directory) {
        throw const SharedMediaStartException(SharedMediaStartStage.storage);
      }
    } catch (_) {
      throw const SharedMediaStartException(SharedMediaStartStage.storage);
    }
    final resumeHmac = resumeKey == null || resumeKey.length != 32
        ? null
        : Hmac(sha256, List<int>.of(resumeKey));
    String? opaqueResume(List<Object> fields) =>
        resumeHmac?.convert(utf8.encode(jsonEncode(fields))).toString();
    final entries = <String, _Entry>{};
    final groups = <String, String>{};
    final groupIds = <String>{};
    final seen = <String>{};
    for (final item in candidates) {
      if (entries.length >= maxItems) break;
      try {
        final path = await _checkedFile(canonicalRoot, normalizedRoot, item);
        if (path == null || !seen.add(path.$1)) continue;
        var id = _opaque(16);
        while (entries.containsKey(id)) {
          id = _opaque(16);
        }
        final key = item.groupKey;
        final group = key == null || key.isEmpty
            ? null
            : groups.putIfAbsent(key, () {
                var opaque = _opaque(16);
                while (!groupIds.add(opaque)) opaque = _opaque(16);
                return opaque;
              });
        entries[id] = _Entry(
          id,
          item,
          path.$1,
          path.$2.size,
          path.$2.modified,
          group: group,
          resumeGroup: key == null || key.isEmpty
              ? null
              : opaqueResume(['group-v1', key]),
          // Path identifies the app-owned slot, revision identifies the
          // representation. Neither raw path, mtime nor key leaves the host.
          resumeId: opaqueResume(['slot-v1', path.$1]),
          resumeRevision: opaqueResume([
            'revision-v1',
            path.$1,
            path.$2.size,
            path.$2.modified.microsecondsSinceEpoch,
          ]),
        );
      } catch (_) {
        // Invalid/stale records never become remotely visible.
      }
    }
    if (entries.isEmpty) {
      throw const SharedMediaStartException(SharedMediaStartStage.noFiles);
    }
    final fingerprint = identity.fingerprint;
    late final SecurityContext context;
    try {
      context = identity.consume();
    } catch (_) {
      throw const SharedMediaStartException(SharedMediaStartStage.identity);
    }
    final server = await bindSharedMediaWithRetry(
      () => HttpServer.bindSecure(host, port, context, shared: false),
      isCurrent: isCurrent,
    );
    try {
      if (isCurrent?.call() == false) {
        throw const SharedMediaStartException(SharedMediaStartStage.cancelled);
      }
      server.autoCompress = false;
      server.idleTimeout = const Duration(seconds: 20);
      final session = SharedMediaServer._(
        server,
        canonicalRoot,
        normalizedRoot,
        entries,
        SharedMediaPairing(
          host: host.address,
          port: server.port,
          fingerprint: fingerprint,
          token: _opaque(32),
          allowLoopbackForTesting: allowLoopbackForTesting,
        ),
        bandwidth ?? DownloadBandwidthGovernor.instance,
      );
      server.listen(session._accept, onError: (Object _, StackTrace __) {});
      return session;
    } catch (error) {
      await server.close(force: true);
      if (error is SharedMediaStartException) rethrow;
      throw const SharedMediaStartException(SharedMediaStartStage.bind);
    }
  }

  /// Symlinks in any component, parent escapes and partial files are refused.
  /// The directory is app-owned private storage; no filesystem path is accepted
  /// from a peer. Dart lacks O_NOFOLLOW; recheck after opening the descriptor.
  static Future<(String, FileStat)?> _checkedFile(
    String root,
    String lexicalRoot,
    SharedLibraryItem item,
  ) async {
    if (!item.isStillAuthorized() || !paths.isAbsolute(item.filePath))
      return null;
    final supplied = paths.normalize(item.filePath);
    if (supplied != item.filePath || !_isMediaName(supplied)) return null;
    final relative = paths.isWithin(lexicalRoot, supplied)
        ? paths.relative(supplied, from: lexicalRoot)
        : paths.isWithin(root, supplied)
        ? paths.relative(supplied, from: root)
        : null;
    if (relative == null) return null;
    final path = paths.normalize(paths.join(root, relative));
    if (!paths.isWithin(root, path)) return null;
    var current = root;
    final parts = paths.split(relative);
    for (var i = 0; i < parts.length; i++) {
      final part = parts[i];
      if (part == '.' || part == '..' || part.isEmpty) return null;
      current = paths.join(current, part);
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type !=
          (i == parts.length - 1
              ? FileSystemEntityType.file
              : FileSystemEntityType.directory))
        return null;
    }
    final file = File(path);
    if (paths.normalize(await file.resolveSymbolicLinks()) != path) return null;
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size <= 0 ||
        (item.expectedSize != null &&
            item.expectedSize! > 0 &&
            item.expectedSize != stat.size))
      return null;
    if (!item.isStillAuthorized()) return null;
    return (path, stat);
  }

  Future<bool> _available(_Entry entry) async {
    if (_closed) return false;
    try {
      final checked = await _checkedFile(_root, _lexicalRoot, entry.item);
      return !_closed &&
          checked != null &&
          checked.$1 == entry.path &&
          checked.$2.size == entry.size &&
          checked.$2.modified == entry.modified;
    } catch (_) {
      return false;
    }
  }

  static bool _equalToken(String supplied, String expected) {
    // Compare the fixed expected length even for malformed input.
    int differs = supplied.length ^ expected.length;
    for (var i = 0; i < expected.length; i++) {
      differs |=
          expected.codeUnitAt(i) ^
          (i < supplied.length ? supplied.codeUnitAt(i) : 0);
    }
    return differs == 0;
  }

  bool _authenticated(HttpRequest request) {
    if (_closed) return false;
    final headers = request.headers[HttpHeaders.authorizationHeader];
    return headers != null &&
        headers.length == 1 &&
        _equalToken(headers.single, 'Bearer ${_pairing.token}');
  }

  void _accept(HttpRequest request) {
    final task = _handle(request);
    _requests.add(task);
    unawaited(task.whenComplete(() => _requests.remove(task)));
  }

  Future<void> _empty(HttpResponse response, int status) async {
    response.statusCode = status;
    response.contentLength = 0;
    await response.close();
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    var counted = false;
    try {
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.headers.set('X-Content-Type-Options', 'nosniff');
      if (!_authenticated(request)) {
        response.persistentConnection = false;
        response.headers.set(HttpHeaders.wwwAuthenticateHeader, 'Bearer');
        await _empty(response, HttpStatus.unauthorized);
        return;
      }
      if (_activeRequests >= maxConcurrentRequests) {
        response.persistentConnection = false;
        if (request.headers['X-Baka-Verify-Sha256']?.singleOrNull == '1') {
          response.headers.set('X-Baka-Transfer-Wait', 'busy');
          response.headers.set('Retry-After', '1');
        }
        await _empty(response, HttpStatus.serviceUnavailable);
        return;
      }
      _activeRequests++;
      counted = true;
      if (request.contentLength > 0 ||
          request.headers[HttpHeaders.transferEncodingHeader] != null) {
        response.persistentConnection = false;
        await _empty(response, HttpStatus.badRequest);
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
        await _empty(response, HttpStatus.methodNotAllowed);
        return;
      }
      // Only exact canonical paths, no query, fragment, escapes or path
      // traversal. The map is the only route from opaque ID to local path.
      final raw = request.uri.toString();
      if (raw == '/v1/library') {
        if (request.method != 'GET') {
          response.headers.set(HttpHeaders.allowHeader, 'GET');
          await _empty(response, HttpStatus.methodNotAllowed);
          return;
        }
        final items = <Map<String, dynamic>>[];
        for (final entry in _entries.values) {
          if (_closed) return;
          if (await _available(entry)) items.add(entry.metadata());
        }
        if (_closed) return;
        final bytes = utf8.encode(jsonEncode({'version': 1, 'items': items}));
        response.headers.contentType = ContentType.json;
        response.contentLength = bytes.length;
        response.add(bytes);
        await response.close();
        return;
      }
      final route = RegExp(
        r'^/v1/(media|digest)/([A-Za-z0-9_-]{22})$',
      ).firstMatch(raw);
      final entry = route == null ? null : _entries[route.group(2)!];
      if (entry == null || !await _available(entry)) {
        await _empty(response, HttpStatus.notFound);
        return;
      }
      if (route!.group(1) == 'digest') {
        await _serveDigest(request, entry);
      } else {
        await _serveMedia(request, entry);
      }
    } catch (_) {
      // Never leak request URLs, token, filenames, OS paths or TLS details.
      // If part of a payload was sent, disconnect rather than returning data
      // from a mismatched representation or a stack trace.
      try {
        response.persistentConnection = false;
        await response.close();
      } catch (_) {}
    } finally {
      if (counted) _activeRequests--;
    }
  }

  static String _mime(String path) =>
      switch (paths.extension(path).toLowerCase()) {
        '.mp4' || '.m4v' => 'video/mp4',
        '.mov' => 'video/quicktime',
        '.mkv' => 'video/x-matroska',
        '.webm' => 'video/webm',
        '.ts' || '.m2ts' => 'video/mp2t',
        '.avi' => 'video/x-msvideo',
        '.mpeg' || '.mpg' => 'video/mpeg',
        '.ogv' => 'video/ogg',
        '.3gp' => 'video/3gpp',
        _ => 'application/octet-stream',
      };

  Future<void> _serveMedia(HttpRequest request, _Entry entry) async {
    final response = request.response;
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentTypeHeader, _mime(entry.path));
    final head = request.method == 'HEAD';
    final limits = head ? null : request.headers[HttpHeaders.rangeHeader];
    final range = limits == null ? null : _parseRange(limits, entry.size);
    if (limits != null && range == null) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${entry.size}',
      );
      await _empty(response, HttpStatus.requestedRangeNotSatisfiable);
      return;
    }
    final first = range?.$1 ?? 0, last = range?.$2 ?? entry.size - 1;
    final verify = request.headers['X-Baka-Verify-Sha256'];
    if (verify != null &&
        (verify.length != 1 ||
            verify.single != '1' ||
            head ||
            range == null ||
            last - first + 1 > verifiedChunkSize)) {
      await _empty(response, HttpStatus.badRequest);
      return;
    }
    // Optional transfer only: wait out host playback. Normal Range is unchanged.
    if (verify != null &&
        (_bandwidth.policy.hold || _bandwidth.policy.bytesPerSecond != null)) {
      response.headers.set('X-Baka-Transfer-Wait', 'playback');
      response.headers.set('Retry-After', '1');
      await _empty(response, HttpStatus.serviceUnavailable);
      return;
    }
    if (head) {
      response.statusCode = HttpStatus.ok;
      response.contentLength = entry.size;
      await response.close();
      return;
    }

    final reader = await File(entry.path).open(mode: FileMode.read);
    _opened.add(reader);
    try {
      // Open a single descriptor, validate again, then seek/read bounded
      // chunks. Never use File.readAsBytes nor allocate the whole video.
      if (!await _available(entry) || await reader.length() != entry.size) {
        await _empty(response, HttpStatus.notFound);
        return;
      }
      if (_closed) return;
      await reader.setPosition(first);
      if (verify != null) {
        final length = last - first + 1;
        final bytes = Uint8List(length);
        var offset = 0;
        while (offset < length && !_closed && entry.item.isStillAuthorized()) {
          final count = await reader.readInto(bytes, offset, length);
          if (count <= 0) break;
          offset += count;
        }
        if (offset != length ||
            _closed ||
            !await _available(entry) ||
            await reader.length() != entry.size) {
          await _empty(response, HttpStatus.notFound);
          return;
        }
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $first-$last/${entry.size}',
        );
        response.headers.set('X-Baka-Sha256', sha256.convert(bytes).toString());
        response.contentLength = length;
        response.add(bytes);
        await response.close();
        return;
      }
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $first-$last/${entry.size}',
        );
      } else {
        response.statusCode = HttpStatus.ok;
      }
      response.contentLength = last - first + 1;
      response.bufferOutput = false;
      var remaining = last - first + 1;
      // A new seek abandons the previous GET. A loop of add/flush calls can
      // keep reading to EOF after Dart silently closes a disconnected sink,
      // exhausting authenticated request slots. One backpressured stream
      // shares cancellation with the socket, so the descriptor is released.
      Stream<List<int>> chunks() async* {
        while (remaining > 0 && !_closed && entry.item.isStillAuthorized()) {
          final bytes = await reader.read(min(remaining, streamChunkSize));
          if (_closed || !entry.item.isStillAuthorized() || bytes.isEmpty) {
            break;
          }
          remaining -= bytes.length;
          yield bytes;
        }
      }

      await response.addStream(chunks());
      if (remaining != 0) {
        response.persistentConnection = false;
      }
      await response.close();
    } finally {
      _opened.remove(reader);
      try {
        await reader.close();
      } catch (_) {}
    }
  }

  /// Proof of the existing prefix, not video data. Hash each normal journal
  /// block, then hash their concatenated binary digests. Auth, canonical file
  /// ownership, revision and host playback priority are checked every batch.
  Future<void> _serveDigest(HttpRequest request, _Entry entry) async {
    final response = request.response;
    final limits = request.headers[HttpHeaders.rangeHeader];
    final range = limits == null ? null : _parseRange(limits, entry.size);
    final verify = request.headers['X-Baka-Verify-Sha256'];
    if (entry.resumeId == null ||
        request.method != 'GET' ||
        range == null ||
        verify == null ||
        verify.length != 1 ||
        verify.single != '1' ||
        range.$1 % verifiedChunkSize != 0 ||
        (range.$2 + 1 != entry.size &&
            (range.$2 + 1) % verifiedChunkSize != 0) ||
        range.$2 - range.$1 + 1 > maxDigestRange) {
      await _empty(response, HttpStatus.badRequest);
      return;
    }
    final first = range.$1, last = range.$2;
    bool playbackActive() =>
        _bandwidth.policy.hold || _bandwidth.policy.bytesPerSecond != null;
    Future<void> defer() async {
      response.headers.set('X-Baka-Transfer-Wait', 'playback');
      response.headers.set('Retry-After', '1');
      await _empty(response, HttpStatus.serviceUnavailable);
    }

    if (playbackActive()) {
      await defer();
      return;
    }
    final reader = await File(entry.path).open(mode: FileMode.read);
    _opened.add(reader);
    try {
      if (!await _available(entry) || await reader.length() != entry.size) {
        await _empty(response, HttpStatus.notFound);
        return;
      }
      await reader.setPosition(first);
      final digests = BytesBuilder(copy: false);
      var remaining = last - first + 1;
      while (remaining > 0) {
        if (_closed || !entry.item.isStillAuthorized()) {
          await _empty(response, HttpStatus.notFound);
          return;
        }
        if (playbackActive()) {
          await defer();
          return;
        }
        final expected = min(remaining, verifiedChunkSize);
        final data = await reader.read(expected);
        if (data.length != expected) {
          await _empty(response, HttpStatus.notFound);
          return;
        }
        digests.add(sha256.convert(data).bytes);
        remaining -= expected;
      }
      if (!await _available(entry) || await reader.length() != entry.size) {
        await _empty(response, HttpStatus.notFound);
        return;
      }
      if (playbackActive()) {
        await defer();
        return;
      }
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $first-$last/${entry.size}',
      );
      response.headers.set(
        'X-Baka-Digest-Sha256',
        sha256.convert(digests.takeBytes()).toString(),
      );
      await _empty(response, HttpStatus.partialContent);
    } finally {
      _opened.remove(reader);
      try {
        await reader.close();
      } catch (_) {}
    }
  }

  static (int, int)? _parseRange(List<String> header, int size) {
    if (header.length != 1 || header.single.length > 100 || size <= 0)
      return null;
    final match = RegExp(
      r'^bytes=(\d*)-(\d*)$',
    ).firstMatch(header.single.trim());
    if (match == null) return null;
    final a = match.group(1)!, b = match.group(2)!;
    if (a.isEmpty && b.isEmpty) return null;
    if (a.isEmpty) {
      final suffix = int.tryParse(b);
      if (suffix == null || suffix <= 0) return null;
      return (max(0, size - suffix), size - 1);
    }
    final first = int.tryParse(a);
    if (first == null || first < 0 || first >= size) return null;
    final last = b.isEmpty ? size - 1 : int.tryParse(b);
    if (last == null || last < first) return null;
    return (first, min(last, size - 1));
  }

  /// Revocation is immediate: mark closed before interrupting all sockets and
  /// descriptors. A new session always creates a new token, IDs and TLS key.
  Future<void> stop() {
    _closed = true;
    return _stopping ??= _stop();
  }

  Future<void> _stop() async {
    await _server.close(force: true);
    final readers = _opened.toList();
    for (final reader in readers) {
      try {
        await reader.close();
      } catch (_) {}
    }
    _opened.clear();
    if (_requests.isNotEmpty) {
      try {
        await Future.wait(
          _requests.toList(),
        ).timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    _entries.clear();
  }
}
