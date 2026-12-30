import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../shared_media/shared_media_server.dart' as media;
import 'offline_pairing_roles.dart';

const _requestLimit = 4096;
const _protocol = 'baka-local-pair-v2';
const _path = '/v2/pair';
final _tokenPattern = RegExp(r'^[A-Za-z0-9_-]{43}$');
final _pinPattern = RegExp(r'^[a-f0-9]{64}$');
String _secret() {
  final random = Random.secure();
  return base64Url
      .encode(List<int>.generate(32, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

bool _constantEqual(String a, String b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return difference == 0;
}

bool _addressAllowed(String host, bool allowLoopback) {
  final addr = InternetAddress.tryParse(host);
  return addr != null &&
      addr.address == host &&
      media.isSharedMediaPrivateAddress(
        addr,
        allowLoopbackForTesting: allowLoopback,
      );
}

class OfflinePairingException implements Exception {
  const OfflinePairingException();
  @override
  String toString() => '离线配对暂时不可用，请重试';
}

/// Versioned, short-lived *control only* invitation. A legacy media QR must
/// never be interpreted as a v2 invitation. Do not store or print the token.
class OfflineControlInvite {
  const OfflineControlInvite._(
    this.host,
    this.port,
    this.fingerprint,
    this._token,
  );
  final String host, fingerprint, _token;
  final int port;

  factory OfflineControlInvite.parse(
    Map<dynamic, dynamic> json, {
    bool allowLoopbackForTesting = false,
  }) {
    final host = json['host'], port = json['port'];
    final pin = json['fingerprint'], token = json['token'];
    if (json['v'] != 2 ||
        json['kind'] != _protocol ||
        host is! String ||
        !_addressAllowed(host, allowLoopbackForTesting) ||
        port is! int ||
        port < 1024 ||
        port > 65535 ||
        pin is! String ||
        !_pinPattern.hasMatch(pin) ||
        token is! String ||
        !_tokenPattern.hasMatch(token)) {
      throw const OfflinePairingException();
    }
    return OfflineControlInvite._(host, port, pin, token);
  }

  Map<String, Object?> toJson() => {
    'v': 2,
    'kind': _protocol,
    'host': host,
    'port': port,
    'fingerprint': fingerprint,
    'token': _token,
  };
  @override
  String toString() => 'OfflineControlInvite(保密)';
}

media.SharedMediaPairing _mediaDescriptor(
  Object? raw,
  String expectedAddress,
  bool allowLoopback,
) {
  if (raw is! Map ||
      raw['v'] != 1 ||
      raw['host'] != expectedAddress ||
      !_addressAllowed(expectedAddress, allowLoopback) ||
      raw['port'] is! int ||
      (raw['port'] as int) < 1024 ||
      raw['fingerprint'] is! String ||
      raw['token'] is! String) {
    throw const OfflinePairingException();
  }
  try {
    return media.SharedMediaPairing(
      host: expectedAddress,
      port: raw['port'] as int,
      fingerprint: raw['fingerprint'] as String,
      token: raw['token'] as String,
      allowLoopbackForTesting: allowLoopback,
    );
  } catch (_) {
    throw const OfflinePairingException();
  }
}

Future<Map<String, dynamic>> _boundedJson(Stream<List<int>> stream) async {
  final bytes = <int>[];
  await for (final chunk in stream.timeout(const Duration(seconds: 4))) {
    if (bytes.length + chunk.length > _requestLimit) {
      throw const OfflinePairingException();
    }
    bytes.addAll(chunk);
  }
  final value = jsonDecode(utf8.decode(bytes));
  if (value is! Map<String, dynamic>) throw const OfflinePairingException();
  return value;
}

/// QR-display side (Wi-Fi Direct group owner) has a single control listener,
/// independent from the media direction. No file list or path is served here.
/// Only the caller may start media after both have confirmed complementary
/// roles. Only the actually observed peer IP is accepted as a remote provider.
class OfflinePairingControlServer {
  OfflinePairingControlServer._(
    this._server,
    this.invite,
    this._allowLoopback,
    this.roles,
    this.confirmationCode,
    this._isCurrent,
  );
  final HttpServer _server;
  final OfflineControlInvite invite;
  final bool _allowLoopback;
  final bool Function()? _isCurrent;
  final OfflineRoleSession roles;
  final String confirmationCode;
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  String? _peerNonce, _peerIp;
  media.SharedMediaPairing? _localMedia, _remoteMedia;
  Timer? _expiry;
  bool _closed = false;
  int _active = 0;
  bool get paired => !_closed && _peerNonce != null;
  media.SharedMediaPairing? get remoteMedia =>
      !_closed && roles.canReceive ? _remoteMedia : null;

  static Future<OfflinePairingControlServer> start({
    required InternetAddress groupOwnerAddress,
    required media.SharedMediaTlsIdentity identity,
    bool allowLoopbackForTesting = false,
    bool Function()? isCurrent,
    Duration validFor = const Duration(minutes: 3),
  }) async {
    if (!media.isSharedMediaPrivateAddress(
      groupOwnerAddress,
      allowLoopbackForTesting: allowLoopbackForTesting,
    )) {
      identity.discard();
      throw const OfflinePairingException();
    }
    final clock = Stopwatch()..start();
    final context = identity.consume();
    final server = await media.bindSharedMediaWithRetry(
      () => HttpServer.bindSecure(groupOwnerAddress, 0, context, shared: false),
      isCurrent: isCurrent,
    );
    try {
      if (isCurrent?.call() == false) throw const OfflinePairingException();
      server.autoCompress = false;
      server.idleTimeout = const Duration(seconds: 8);
      final code = Random.secure().nextInt(1000000).toString().padLeft(6, '0');
      final result = OfflinePairingControlServer._(
        server,
        OfflineControlInvite.parse({
          'v': 2,
          'kind': _protocol,
          'host': groupOwnerAddress.address,
          'port': server.port,
          'fingerprint': identity.fingerprint,
          'token': _secret(),
        }, allowLoopbackForTesting: allowLoopbackForTesting),
        allowLoopbackForTesting,
        OfflineRoleSession(elapsed: () => clock.elapsed, validFor: validFor),
        code,
        isCurrent,
      );
      result._expiry = Timer(validFor, () {
        if (result.roles.phase == OfflineRolePhase.expired) {
          unawaited(result.stop());
        }
      });
      server.listen((request) {
        unawaited(result._handle(request));
      }, onError: (Object _, StackTrace __) {});
      return result;
    } catch (_) {
      await server.close(force: true);
      throw const OfflinePairingException();
    }
  }

  bool get _live =>
      !_closed &&
      _isCurrent?.call() != false &&
      roles.phase != OfflineRolePhase.cancelled &&
      roles.phase != OfflineRolePhase.expired;
  void _notify() {
    if (!_closed) _changes.add(null);
  }

  bool chooseLocal(OfflineMediaRole role) {
    if (!_live || !paired) return false;
    final ok = roles.chooseLocal(role);
    if (ok) _notify();
    return ok;
  }

  bool confirmLocal(int revision) {
    if (!_live || !paired) return false;
    final ok = roles.confirmLocal(expectedRevision: revision);
    if (ok) _notify();
    return ok;
  }

  bool publishLocalMedia(media.SharedMediaPairing pairing) {
    if (!_live || !roles.canProvide || pairing.host != invite.host)
      return false;
    return _setMedia(local: true, descriptor: pairing.toJson());
  }

  bool _setMedia({required bool local, required Object? descriptor}) {
    final expected = local ? invite.host : _peerIp;
    if (expected == null) return false;
    try {
      final validated = _mediaDescriptor(descriptor, expected, _allowLoopback);
      final previous = local ? _localMedia : _remoteMedia;
      if (previous != null) {
        return _constantEqual(
          jsonEncode(previous.toJson()),
          jsonEncode(validated.toJson()),
        );
      }
      if (local) {
        _localMedia = validated;
      } else {
        _remoteMedia = validated;
      }
      _notify();
      return true;
    } catch (_) {
      return false;
    }
  }

  Map<String, Object?> _state() => {
    ...roles.status(),
    'code': confirmationCode,
    // The provider's transport credentials are revealed only when both have
    // chosen complementary roles and confirmed the same revision.
    if (roles.canProvide && _localMedia != null) 'media': _localMedia!.toJson(),
  };

  Future<void> _reply(
    HttpResponse res,
    int status, [
    Map<String, Object?>? value,
  ]) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    res.write(jsonEncode(value ?? {'ok': false}));
    await res.close();
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    if (_active >= 4) {
      try {
        await _reply(res, 429);
      } catch (_) {}
      return;
    }
    _active++;
    try {
      if (!_live) {
        await _reply(res, 410);
        return;
      }
      final peer = req.connectionInfo?.remoteAddress.address;
      if (peer == null ||
          !_addressAllowed(peer, _allowLoopback) ||
          req.method != 'POST' ||
          req.uri.path != _path ||
          req.uri.hasQuery ||
          !_constantEqual(
            req.headers.value(HttpHeaders.authorizationHeader) ?? '',
            'Bearer ${invite._token}',
          ) ||
          req.contentLength > _requestLimit) {
        await _reply(res, 403);
        return;
      }
      final body = await _boundedJson(req);
      // Body reading yielded; re-check the lifetime/connection before an action.
      if (!_live) {
        await _reply(res, 410);
        return;
      }
      final nonce = body['nonce'];
      if (nonce is! String || !_tokenPattern.hasMatch(nonce)) {
        await _reply(res, 400);
        return;
      }
      final op = body['op'];
      if (_peerNonce == null) {
        if (op != 'join') {
          await _reply(res, 403);
          return;
        }
        _peerNonce = nonce;
        _peerIp = peer;
        _notify();
      } else if (!_constantEqual(nonce, _peerNonce!) || peer != _peerIp) {
        await _reply(res, 403);
        return;
      }
      final rev = body['revision'];
      bool ok;
      switch (op) {
        case 'join':
        case 'status':
          ok = true;
          break;
        case 'choose':
          final selected = OfflineMediaRole.values
              .where((r) => r.name == body['role'])
              .firstOrNull;
          ok =
              rev is int &&
              selected != null &&
              roles.chooseRemote(selected, expectedRevision: rev);
          if (ok) _notify();
          break;
        case 'confirm':
          ok = rev is int && roles.confirmRemote(expectedRevision: rev);
          if (ok) _notify();
          break;
        case 'media':
          ok =
              roles.canReceive &&
              rev == roles.revision &&
              _setMedia(local: false, descriptor: body['media']);
          break;
        case 'cancel':
          roles.cancel();
          _localMedia = null;
          _remoteMedia = null;
          _notify();
          await _reply(res, 200, {'state': 'cancelled'});
          unawaited(stop());
          return;
        default:
          await _reply(res, 400);
          return;
      }
      await _reply(res, ok ? 200 : 409, {
        ..._state(),
        if (op == 'media') 'mediaAccepted': ok,
      });
    } catch (_) {
      try {
        await _reply(res, 400);
      } catch (_) {}
    } finally {
      _active--;
    }
  }

  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    roles.cancel();
    _expiry?.cancel();
    _localMedia = null;
    _remoteMedia = null;
    _peerNonce = null;
    _peerIp = null;
    await _server.close(force: true);
    _changes.add(null);
    await _changes.close();
  }
}

/// Scanning side uses an empty trust store and the exact scanned DER pin,
/// does not use proxies, redirects, or network discovery outside Wi-Fi Direct.
class OfflinePairingControlClient {
  OfflinePairingControlClient(
    this.invite, {
    bool allowLoopbackForTesting = false,
  }) : _allowLoopback = allowLoopbackForTesting {
    _http = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 5)
      ..badCertificateCallback = (certificate, host, port) {
        final now = DateTime.now();
        return host == invite.host &&
            port == invite.port &&
            !now.isBefore(certificate.startValidity) &&
            !now.isAfter(certificate.endValidity) &&
            _constantEqual(
              sha256.convert(certificate.der).toString(),
              invite.fingerprint,
            );
      };
  }
  final OfflineControlInvite invite;
  final bool _allowLoopback;
  final _nonce = _secret();
  late final HttpClient _http;
  bool _closed = false, _busy = false;
  OfflineMediaRole? _selected;
  int? _confirmedRevision;
  Map<String, dynamic>? _lastStatus;
  bool _agreed(Map<String, dynamic>? response, OfflineMediaRole role) =>
      response != null &&
      _selected == role &&
      _confirmedRevision != null &&
      response['revision'] == _confirmedRevision &&
      response['state'] == 'ready' &&
      response['remote'] == role.name &&
      response['local'] != role.name &&
      response['localConfirmed'] == true &&
      response['remoteConfirmed'] == true;
  bool get canProvide =>
      !_closed && _agreed(_lastStatus, OfflineMediaRole.provide);
  bool get canReceive =>
      !_closed && _agreed(_lastStatus, OfflineMediaRole.receive);

  Future<Map<String, dynamic>> call(
    String op, {
    int? revision,
    OfflineMediaRole? role,
    media.SharedMediaPairing? descriptor,
  }) async {
    if (_closed ||
        _busy ||
        (op == 'confirm' &&
            (_selected == null || revision != _lastStatus?['revision'])) ||
        (op == 'media' &&
            (!canProvide ||
                descriptor == null ||
                revision != _confirmedRevision))) {
      throw const OfflinePairingException();
    }
    _busy = true;
    try {
      final req = await _http
          .postUrl(
            Uri(
              scheme: 'https',
              host: invite.host,
              port: invite.port,
              path: _path,
            ),
          )
          .timeout(const Duration(seconds: 5));
      req.followRedirects = false;
      req.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${invite._token}',
      );
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({
          'nonce': _nonce,
          'op': op,
          if (revision != null) 'revision': revision,
          if (role != null) 'role': role.name,
          if (descriptor != null) 'media': descriptor.toJson(),
        }),
      );
      final res = await req.close().timeout(const Duration(seconds: 6));
      if (res.statusCode != 200 && res.statusCode != 409) {
        await res.drain<void>().timeout(const Duration(seconds: 3));
        throw const OfflinePairingException();
      }
      final status = await _boundedJson(res);
      if (_closed) throw const OfflinePairingException();
      if (_confirmedRevision != status['revision'] ||
          status['remoteConfirmed'] != true) {
        _confirmedRevision = null;
      }
      if (res.statusCode == 200 &&
          op == 'choose' &&
          role != null &&
          status['remote'] == role.name) {
        if (_selected != role) _confirmedRevision = null;
        _selected = role;
      }
      if (res.statusCode == 200 &&
          op == 'confirm' &&
          _selected != null &&
          status['remote'] == _selected!.name &&
          revision != null &&
          status['revision'] == revision &&
          status['remoteConfirmed'] == true) {
        _confirmedRevision = revision;
      }
      _lastStatus = Map.unmodifiable(status);
      return status;
    } catch (_) {
      _confirmedRevision = null;
      _lastStatus = null;
      throw const OfflinePairingException();
    } finally {
      _busy = false;
    }
  }

  media.SharedMediaPairing? receivedMedia(Map<String, dynamic> response) {
    if (!canReceive ||
        !_agreed(response, OfflineMediaRole.receive) ||
        response['local'] != OfflineMediaRole.provide.name ||
        response['media'] == null)
      return null;
    return _mediaDescriptor(response['media'], invite.host, _allowLoopback);
  }

  void close() {
    _closed = true;
    _confirmedRevision = null;
    _lastStatus = null;
    _http.close(force: true);
  }
}
