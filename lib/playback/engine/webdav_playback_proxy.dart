import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:baka/storage/webdav_diagnostics.dart';
import 'package:baka/storage/webdav_redirect_policy.dart';

enum RangeSupport { unknown, partial, ignored, rejected }

/// One ephemeral, unguessable local endpoint for a direct WebDAV file.
/// Remote Authorization never reaches FFmpeg or a redirect to another origin.
/// The response is streamed with backpressure; no whole-video buffering.
class WebDavPlaybackProxy {
  WebDavPlaybackProxy._(
    this.source,
    Map<String, String> headers,
    this._clientFactory,
    this._fallbackClientFactory,
    this._server,
    this._download,
  ) : _headers = Map.unmodifiable(headers),
      _token = List.generate(
        24,
        (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();

  static Future<WebDavPlaybackProxy> start(
    Uri source, {
    Map<String, String>? headers,
    required http.Client Function() clientFactory,
    bool download = false,
    http.Client? Function(Uri)? fallbackClientFactory,
  }) async {
    if (!source.hasAuthority ||
        (source.scheme != 'https' && source.scheme != 'http') ||
        source.userInfo.isNotEmpty ||
        source.hasFragment) {
      throw ArgumentError('Invalid WebDAV media endpoint');
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = WebDavPlaybackProxy._(
      source,
      headers ?? const {},
      clientFactory,
      fallbackClientFactory,
      server,
      download,
    );
    server.listen(proxy._serve);
    return proxy;
  }

  final Uri source;
  final Map<String, String> _headers;
  final http.Client Function() _clientFactory;
  final http.Client? Function(Uri)? _fallbackClientFactory;
  bool _preferNative = false;
  final HttpServer _server;
  final bool _download;
  final String _token;
  final _clients = <http.Client>{};
  bool _closed = false;
  RangeSupport rangeSupport = RangeSupport.unknown;
  int? upstreamStatus;
  bool lastNetworkError = false;
  bool redirectRefused = false;
  bool invalidMediaResponse = false;
  bool _refreshUsed = false;
  WebDavTransportFault? lastTransportFault;

  static WebDavTransportFault classifyTransport(Object error) {
    if (error is TimeoutException) return WebDavTransportFault.timeout;
    if (error is HandshakeException || error is TlsException)
      return WebDavTransportFault.tls;
    if (error is FormatException) return WebDavTransportFault.clientFormat;
    if (error is ArgumentError) {
      final message = error.message;
      if (message is String &&
          message.toLowerCase().contains("socket is closed")) {
        return WebDavTransportFault.reset;
      }
      return WebDavTransportFault.clientArgument;
    }
    // Package:http IOClient's wrapped socket exceptions implement SocketException.
    // Classify the raw text locally; never retain it in state or diagnostics.
    final code = error is SocketException ? error.osError?.errorCode : null;
    final message = error is SocketException
        ? error.message.toLowerCase()
        : error is http.ClientException
        ? error.message.toLowerCase()
        : error is HttpException
        ? error.message.toLowerCase()
        : '';
    if (message.contains('failed host lookup') ||
        message.contains('name or service not known') ||
        message.contains('no address associated') ||
        message.contains('temporary failure in name resolution') ||
        code == -2 ||
        code == -3 ||
        code == 11001)
      return WebDavTransportFault.dns;
    if (code == 111 ||
        code == 61 ||
        code == 10061 ||
        message.contains('connection refused'))
      return WebDavTransportFault.refused;
    if (code == 104 ||
        code == 54 ||
        code == 10054 ||
        message.contains('connection reset') ||
        message.contains('connection closed') ||
        message.contains('broken pipe'))
      return WebDavTransportFault.reset;
    if (code == 101 ||
        code == 113 ||
        code == 10051 ||
        code == 10065 ||
        message.contains('network is unreachable') ||
        message.contains('no route to host'))
      return WebDavTransportFault.unreachable;
    if (code == 110 ||
        code == 60 ||
        code == 10060 ||
        message.contains('timed out') ||
        message.contains('timeout'))
      return WebDavTransportFault.timeout;
    if (message.contains('certificate') ||
        message.contains('handshake') ||
        message.contains('tls') ||
        message.contains('ssl'))
      return WebDavTransportFault.tls;
    if (error is HttpException ||
        error is http.ClientException && error is! SocketException)
      return WebDavTransportFault.protocol;
    return WebDavTransportFault.other;
  }

  static WebDavOutcome _transportOutcome(WebDavTransportFault fault) =>
      switch (fault) {
        WebDavTransportFault.tls => WebDavOutcome.tlsError,
        WebDavTransportFault.timeout => WebDavOutcome.timeout,
        WebDavTransportFault.invalidRedirect ||
        WebDavTransportFault.clientFormat ||
        WebDavTransportFault.clientArgument => WebDavOutcome.invalidResponse,
        _ => WebDavOutcome.networkError,
      };

  WebDavMediaTarget _targetKind(Uri target, bool redirected) {
    if (!redirected)
      return source.scheme == 'https'
          ? WebDavMediaTarget.originHttps
          : WebDavMediaTarget.originHttp;
    if (_sameOrigin(target))
      return target.scheme == 'https'
          ? WebDavMediaTarget.redirectSameHttps
          : WebDavMediaTarget.redirectSameHttp;
    return target.scheme == 'https'
        ? WebDavMediaTarget.redirectExternalHttps
        : WebDavMediaTarget.redirectUnknown;
  }

  String get url =>
      'http://127.0.0.1:' + _server.port.toString() + '/$_token/media';
  bool get retryable {
    final status = upstreamStatus;
    return !invalidMediaResponse &&
        lastTransportFault != WebDavTransportFault.tls &&
        (lastNetworkError ||
            status == 408 ||
            (status != null && status >= 500 && status <= 599));
  }

  bool _sameOrigin(Uri target) =>
      target.scheme == source.scheme &&
      target.host == source.host &&
      target.port == source.port &&
      target.userInfo.isEmpty &&
      !target.hasFragment;

  // A legitimate storage backend can redirect to a signed CDN URL. Follow
  // only a public-looking HTTPS endpoint with no user-info and no credential
  // copied from our original header. Never forward the header on this hop
  // (including a redirect back to the original origin).
  bool _externalAllowed(Uri target) =>
      WebDavRedirectPolicy.allowsExternal(target, _headers);

  static bool _validPartial(String? range, Map<String, String> headers) {
    final result = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$')
        .firstMatch(headers['content-range'] ?? '');
    if (result == null) return false;
    final start = int.tryParse(result[1]!);
    final end = int.tryParse(result[2]!);
    final total = int.tryParse(result[3]!);
    if (start == null ||
        end == null ||
        end < start ||
        (total != null && end >= total))
      return false;
    final expected = range == null
        ? null
        : RegExp(r'^bytes=(\d+)-').firstMatch(range)?.group(1);
    if (expected != null && int.tryParse(expected) != start) return false;
    if (range != null) {
      final bounded = RegExp(r'^bytes=\d+-(\d+)$').firstMatch(range);
      final suffix = RegExp(r'^bytes=-(\d+)$').firstMatch(range);
      if (bounded != null && end > int.parse(bounded[1]!)) return false;
      if (suffix != null && end - start + 1 > int.parse(suffix[1]!))
        return false;
    }
    final length = int.tryParse(headers['content-length'] ?? '');
    return length == null || length == end - start + 1;
  }

  static const _forwardResponse = {
    'accept-ranges',
    'content-type',
    'content-length',
    'content-range',
    'etag',
    'last-modified',
  };

  Future<void> _serve(HttpRequest incoming) async {
    final out = incoming.response;
    if (_closed ||
        incoming.uri.path != '/$_token/media' ||
        incoming.uri.hasQuery) {
      out.statusCode = HttpStatus.notFound;
      await out.close();
      return;
    }
    if (incoming.method != 'GET' && incoming.method != 'HEAD') {
      out.statusCode = HttpStatus.methodNotAllowed;
      await out.close();
      return;
    }
    final range = incoming.headers.value(HttpHeaders.rangeHeader);
    // libavformat sends a single range. Don't become a general-purpose range
    // proxy or produce a fake partial response for malformed requests.
    if (range != null && !RegExp(r'^bytes=(?:\d+-\d*|-\d+)$').hasMatch(range)) {
      out.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await out.close();
      return;
    }
    if (!_download)
      WebDavDiagnostics.recordPlayer(event: WebDavPlayerEvent.requestReceived);
    final started = Stopwatch()..start();
    var hops = 0;
    var bytes = 0;
    int? responseStatus;
    var outcome = WebDavOutcome.otherError;
    var targetKind = _targetKind(source, false);
    WebDavTransportFault? fault;
    int? errno;
    var refreshes = 0;
    var nativeTransport = false;
    var phase = WebDavRequestPhase.validateTarget;
    void classify(Object error) {
      fault =
          (phase == WebDavRequestPhase.validateTarget ||
                  phase == WebDavRequestPhase.resolveLocation) &&
              (error is FormatException || error is ArgumentError)
          ? WebDavTransportFault.invalidRedirect
          : classifyTransport(error);
      errno = error is SocketException ? error.osError?.errorCode : null;
      lastTransportFault = fault;
      upstreamStatus = responseStatus;
      outcome = _transportOutcome(fault!);
      invalidMediaResponse = outcome == WebDavOutcome.invalidResponse;
      lastNetworkError =
          outcome == WebDavOutcome.networkError ||
          outcome == WebDavOutcome.timeout;
    }

    void record() => WebDavDiagnostics.recordMedia(
      download: _download,
      head: incoming.method == 'HEAD',
      ranged: range != null,
      secure: source.scheme == 'https',
      status: responseStatus,
      elapsedMs: started.elapsedMilliseconds,
      outcome: outcome,
      redirects: hops,
      bytes: bytes,
      target: targetKind,
      fault: fault,
      errno: errno,
      refreshes: refreshes,
      nativeTransport: nativeTransport,
      phase: phase,
    );
    http.Client? client;
    void releaseClient() {
      final current = client;
      client = null;
      if (current != null) {
        _clients.remove(current);
        current.close();
      }
    }

    var responseStarted = false;
    Object? upstreamStreamError;
    try {
      Uri target = source;
      var leftOrigin = false;
      http.StreamedResponse? upstream;
      for (var redirects = 0; redirects <= 3; redirects++) {
        if (_closed) {
          outcome = WebDavOutcome.cancelled;
          await out.close();
          return;
        }
        // Each redirect hop owns its own HTTP client/connection. Canceling
        // a 302 response must not poison the next hop or another movie.
        releaseClient();
        phase = WebDavRequestPhase.validateTarget;
        nativeTransport = false;
        targetKind = _targetKind(target, redirects > 0);
        final same = _sameOrigin(target);
        if ((!same && !_externalAllowed(target)) ||
            (leftOrigin && target.scheme != 'https')) {
          redirectRefused = true;
          outcome = WebDavOutcome.redirect;
          upstreamStatus = 403;
          lastNetworkError = false;
          out.statusCode = HttpStatus.forbidden;
          await out.close();
          return;
        }
        if (!same) leftOrigin = true;
        final request = http.Request(incoming.method, target)
          ..followRedirects = false;
        // Never forward incoming arbitrary headers. Only app-authorized
        // headers sent to the original origin and Range-related headers.
        if (!leftOrigin)
          for (final entry in _headers.entries) {
            final name = entry.key.toLowerCase();
            if (name == 'host' ||
                name == 'range' ||
                name == 'content-length' ||
                name == 'accept-encoding' ||
                name == 'connection' ||
                name == 'proxy-authorization')
              continue;
            request.headers[entry.key] = entry.value;
          }
        request.headers['Accept-Encoding'] = 'identity';
        if (range != null) request.headers['Range'] = range;
        final ifRange = incoming.headers.value('if-range');
        if (!leftOrigin && ifRange != null)
          request.headers['If-Range'] = ifRange;
        final hopStarted = Stopwatch()..start();
        try {
          phase = WebDavRequestPhase.connect;
          // Only an already-authorised external HTTPS target may use the
          // alternative transport. The factory preserves network privacy and
          // system proxy policy, and returns null if unavailable.
          if (_preferNative && !_download && !same && leftOrigin) {
            client = _fallbackClientFactory?.call(target);
            nativeTransport = client != null;
          }
          client ??= _clientFactory();
          _clients.add(client!);
          upstream = await client!
              .send(request)
              .timeout(const Duration(seconds: 25));
        } catch (error) {
          classify(error);
          // IOClient can throw format/argument exceptions during a valid
          // HTTPS hop (e.g. a response parser or socket implementation).
          // Refresh the signed location once and use the independently
          // implemented, certificate-verifying transport, never bypassing
          // refusal, TLS failure, or forwarding original credentials.
          final compatibility =
              !_download &&
              !same &&
              !nativeTransport &&
              !_preferNative &&
              _fallbackClientFactory != null &&
              (fault == WebDavTransportFault.clientFormat ||
                  fault == WebDavTransportFault.clientArgument);
          // If the authorised origin just sent a redirect, and connecting to
          // its target fails immediately, refresh once through the origin
          // with a new client. Never reuse a signed URL, override TLS, change
          // the user's network policy, or retry authorization failures.
          // Download uses its existing range-safe retry policy.
          if (!_closed &&
              !_download &&
              !_refreshUsed &&
              redirects > 0 &&
              hopStarted.elapsed < const Duration(seconds: 5) &&
              (compatibility ||
                  const {
                    WebDavTransportFault.reset,
                    WebDavTransportFault.refused,
                    WebDavTransportFault.dns,
                    WebDavTransportFault.unreachable,
                    WebDavTransportFault.protocol,
                    WebDavTransportFault.other,
                  }.contains(fault))) {
            if (compatibility) _preferNative = true;
            _refreshUsed = true;
            refreshes++;
            record();
            await Future<void>.delayed(const Duration(milliseconds: 300));
            target = source;
            leftOrigin = false;
            redirects = -1;
            fault = null;
            errno = null;
            responseStatus = null;
            continue;
          }
          rethrow;
        }
        phase = WebDavRequestPhase.validateResponse;
        responseStatus = upstream.statusCode;
        if (!const {301, 302, 303, 307, 308}.contains(upstream.statusCode)) {
          break;
        }
        hops++;
        final location = upstream.headers['location'];
        // The 302 response body is irrelevant. Its cancellation may itself
        // throw when the gateway closes that connection early; still follow
        // the already-returned Location using a fresh, isolated client.
        try {
          await upstream.stream.listen((_) {}).cancel();
        } catch (_) {
          // The redirect client is always closed before the next hop.
        }
        if (location == null || redirects == 3) {
          upstreamStatus = 502;
          outcome = WebDavOutcome.redirect;
          invalidMediaResponse = true;
          lastNetworkError = false;
          out.statusCode = HttpStatus.badGateway;
          await out.close();
          return;
        }
        phase = WebDavRequestPhase.resolveLocation;
        final next = target.resolve(location.trim());
        if (target.scheme == 'https' && next.scheme != 'https') {
          redirectRefused = true;
          outcome = WebDavOutcome.redirect;
          upstreamStatus = 403;
          lastNetworkError = false;
          out.statusCode = HttpStatus.forbidden;
          await out.close();
          return;
        }
        target = next;
        upstream = null;
      }
      if (upstream == null) throw StateError('Media response unavailable');
      upstreamStatus = upstream.statusCode;
      fault = null;
      errno = null;
      lastTransportFault = null;
      lastNetworkError = false;
      redirectRefused = false;
      invalidMediaResponse = false;
      outcome = upstream.statusCode == 401
          ? WebDavOutcome.authentication
          : upstream.statusCode == 403
          ? WebDavOutcome.denied
          : upstream.statusCode >= 400
          ? WebDavOutcome.httpError
          : WebDavOutcome.complete;
      phase = WebDavRequestPhase.validateResponse;
      // A WebDAV/XML or login HTML document is not video data.
      final type = upstream.headers['content-type']
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      if (upstream.statusCode < 400 &&
          (!const {200, 206}.contains(upstream.statusCode) ||
              const {
                'text/html',
                'application/json',
                'application/xml',
                'text/xml',
              }.contains(type))) {
        invalidMediaResponse = true;
        outcome = WebDavOutcome.invalidResponse;
        upstreamStatus = 502;
        out.statusCode = HttpStatus.badGateway;
        await upstream.stream.listen((_) {}).cancel();
        await out.close();
        return;
      }
      if (upstream.statusCode == 206 &&
          !_validPartial(range, upstream.headers)) {
        invalidMediaResponse = true;
        outcome = WebDavOutcome.invalidResponse;
        upstreamStatus = 502;
        out.statusCode = HttpStatus.badGateway;
        await upstream.stream.listen((_) {}).cancel();
        await out.close();
        return;
      }
      if (range != null) {
        if (upstream.statusCode == 206 &&
            upstream.headers.containsKey('content-range')) {
          rangeSupport = RangeSupport.partial;
        } else if (upstream.statusCode == 200) {
          rangeSupport = RangeSupport.ignored;
        } else if (upstream.statusCode == 416) {
          rangeSupport = RangeSupport.rejected;
        }
      }
      final encoding = upstream.headers['content-encoding'];
      if (encoding != null && encoding.toLowerCase() != 'identity') {
        invalidMediaResponse = true;
        outcome = WebDavOutcome.invalidResponse;
        out.statusCode = HttpStatus.badGateway;
        upstreamStatus = 502;
        await upstream.stream.listen((_) {}).cancel();
        await out.close();
        return;
      }
      out.statusCode = upstream.statusCode;
      for (final name in _forwardResponse) {
        final value = upstream.headers[name];
        if (value != null) out.headers.set(name, value);
      }
      // Never expose error bodies (which may include server URLs or tokens).
      if (incoming.method == 'HEAD') {
        await upstream.stream.listen((_) {}).cancel();
      } else if (upstream.statusCode >= 400) {
        out.headers.removeAll(HttpHeaders.contentLengthHeader);
        out.contentLength = 0;
        await upstream.stream.listen((_) {}).cancel();
      } else {
        phase = WebDavRequestPhase.stream;
        responseStarted = true;
        await out.addStream(
          upstream.stream
              .timeout(const Duration(seconds: 35))
              .handleError((Object error, StackTrace stack) {
                upstreamStreamError = error;
                // dart:io can absorb a source stream error while closing
                // the response. Record it at the source, not only in catch.
                if (!_closed) {
                  classify(error);
                }
                Error.throwWithStackTrace(error, stack);
              })
              .map((chunk) {
                bytes += chunk.length;
                return chunk;
              }),
        );
      }
      await out.close();
    } catch (error) {
      // Don't emit raw network errors or URLs. Keep the status separate for
      // bounded recovery instead of claiming success on partial streams.
      // Seeking or closing MPV cancels its loopback response. Only an
      // upstream send/stream failure is a network failure; a downstream
      // write/close failure must not trigger a player rebuild.
      if (_closed || (responseStarted && upstreamStreamError == null)) {
        outcome = WebDavOutcome.cancelled;
      } else {
        classify(upstreamStreamError ?? error);
        if (!responseStarted) {
          try {
            out.headers.removeAll(HttpHeaders.contentLengthHeader);
            out.statusCode = HttpStatus.badGateway;
          } catch (_) {}
        }
      }
      try {
        await out.close();
      } catch (_) {}
    } finally {
      record();
      releaseClient();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final client in _clients.toList()) {
      client.close();
    }
    _clients.clear();
    await _server.close(force: true);
  }
}
