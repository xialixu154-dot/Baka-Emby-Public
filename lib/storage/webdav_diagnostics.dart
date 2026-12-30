import 'dart:io';

import 'package:dio/dio.dart';

enum WebDavStage { probe, browse, metadata, sidecar }

enum WebDavSidecarFault {
  location,
  limit,
  downgrade,
  originPath,
  policy,
  privateHost,
  dnsSyntheticRange,
  size,
}

enum WebDavPlayerEvent {
  open,
  requestReceived,
  nativeError,
  stall,
  earlyEof,
  retry,
}

enum WebDavNativeFault { network, http, format, decoder, other }

enum WebDavTransportFault {
  dns,
  refused,
  reset,
  unreachable,
  timeout,
  tls,
  invalidRedirect,
  clientFormat,
  clientArgument,
  protocol,
  other,
}

enum WebDavRequestPhase {
  validateTarget,
  resolveLocation,
  connect,
  validateResponse,
  stream,
}

enum WebDavMediaTarget {
  originHttp,
  originHttps,
  redirectSameHttp,
  redirectSameHttps,
  redirectExternalHttps,
  redirectUnknown,
}

enum WebDavOutcome {
  complete,
  denied,
  authentication,
  redirect,
  httpError,
  timeout,
  tlsError,
  networkError,
  invalidResponse,
  cancelled,
  otherError,
}

/// Only bounded status metadata enters the clipboard. Never accept a URL,
/// headers, XML, a username, a password or raw exception text here.
abstract final class WebDavDiagnostics {
  static final _entries = <String>[];
  static List<String> get entries => List.unmodifiable(_entries);
  // Keep media requests separate so a busy library scan cannot hide them.
  static final _mediaEntries = <String>[];
  static List<String> get mediaEntries => List.unmodifiable(_mediaEntries);

  static void recordPlayer({
    required WebDavPlayerEvent event,
    int? status,
    WebDavNativeFault? fault,
  }) {
    if (_mediaEntries.length >= 40) _mediaEntries.removeAt(0);
    _mediaEntries.add(
      '${DateTime.now().toIso8601String()} player ${event.name}'
      '${status == null ? '' : ' HTTP $status'}'
      '${fault == null ? '' : ' ${fault.name}'}',
    );
  }

  static WebDavNativeFault nativeFault(String raw) {
    final value = raw.toLowerCase();
    if (value.contains('timeout') ||
        value.contains('network') ||
        value.contains('connection') ||
        value.contains('socket') ||
        value.contains('超时') ||
        value.contains('连接'))
      return WebDavNativeFault.network;
    if (value.contains('http') ||
        value.contains('403') ||
        value.contains('401'))
      return WebDavNativeFault.http;
    if (value.contains('codec') || value.contains('decod'))
      return WebDavNativeFault.decoder;
    if (value.contains('demux') ||
        value.contains('format') ||
        value.contains('invalid data'))
      return WebDavNativeFault.format;
    return WebDavNativeFault.other;
  }

  static void recordMedia({
    required bool download,
    required bool head,
    required bool ranged,
    required bool secure,
    required int? status,
    required int elapsedMs,
    required WebDavOutcome outcome,
    required int redirects,
    required int bytes,
    WebDavMediaTarget? target,
    WebDavTransportFault? fault,
    int? errno,
    int refreshes = 0,
    bool nativeTransport = false,
    WebDavRequestPhase? phase,
  }) {
    if (_mediaEntries.length >= 40) _mediaEntries.removeAt(0);
    _mediaEntries.add(
      '${DateTime.now().toIso8601String()} ${download ? 'download' : 'playback'} '
      '${head ? 'HEAD' : 'GET'} ${ranged ? 'range' : 'full'} '
      '${secure ? 'HTTPS' : 'HTTP'} ${status == null ? 'NO_RESPONSE' : 'HTTP $status'} '
      '${outcome.name} ${elapsedMs}ms redirects=$redirects bytes=$bytes'
      '${target == null ? '' : ' target=${target.name}'}'
      '${fault == null ? '' : ' fault=${fault.name}'}'
      '${errno == null ? '' : ' errno=$errno'} refreshes=$refreshes'
      '${nativeTransport ? ' transport=native' : ''}'
      '${phase == null ? '' : ' phase=${phase.name}'}',
    );
  }

  static void record(
    WebDavStage stage, {
    required bool secure,
    required int? status,
    required int elapsedMs,
    required WebDavOutcome outcome,
    int? count,
    WebDavSidecarFault? sidecarFault,
  }) {
    if (_entries.length >= 60) _entries.removeAt(0);
    _entries.add(
      '${DateTime.now().toIso8601String()} ${stage.name} '
      '${secure ? 'HTTPS' : 'HTTP'} ${status == null ? 'NO_RESPONSE' : 'HTTP $status'} '
      '${outcome.name} ${elapsedMs}ms${count == null ? '' : ' count=$count'}'
      '${sidecarFault == null ? '' : ' reason=${sidecarFault.name}'}',
    );
  }

  static void recordIndex(
    String phase,
    String outcome, {
    Object? error,
    int? videos,
  }) {
    if (!const {'restore', 'save', 'retry'}.contains(phase) ||
        !const {'recovered', 'complete', 'empty', 'failed'}.contains(outcome))
      return;
    // Numeric errno/type only, never exception text or a filesystem path.
    final type = error == null
        ? ''
        : error is FileSystemException
        ? ' fileSystem=${error.osError?.errorCode ?? 0}'
        : error is FormatException
        ? ' invalidFormat'
        : error is OutOfMemoryError
        ? ' memory'
        : ' storageError';
    if (_entries.length >= 60) _entries.removeAt(0);
    _entries.add(
      '${DateTime.now().toIso8601String()} index $phase $outcome$type${videos == null ? '' : ' videos=$videos'}',
    );
  }

  static WebDavOutcome classify(Object error) {
    if (error is FormatException) return WebDavOutcome.invalidResponse;
    if (error is HandshakeException || error is TlsException)
      return WebDavOutcome.tlsError;
    if (error is! DioException) return WebDavOutcome.otherError;
    final code = error.response?.statusCode;
    if (code == 401) return WebDavOutcome.authentication;
    if (code == 403) return WebDavOutcome.denied;
    if (code != null && code >= 300 && code < 400)
      return WebDavOutcome.redirect;
    if (code != null && code >= 400) return WebDavOutcome.httpError;
    if (error.error is HandshakeException || error.error is TlsException)
      return WebDavOutcome.tlsError;
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.transformTimeout => WebDavOutcome.timeout,
      DioExceptionType.badCertificate => WebDavOutcome.tlsError,
      DioExceptionType.connectionError => WebDavOutcome.networkError,
      DioExceptionType.cancel => WebDavOutcome.cancelled,
      DioExceptionType.badResponse => WebDavOutcome.httpError,
      DioExceptionType.unknown => WebDavOutcome.otherError,
    };
  }

  static String userMessage(Object error) {
    final status = error is DioException ? error.response?.statusCode : null;
    return switch (classify(error)) {
      WebDavOutcome.authentication => '账号或密码未通过验证（HTTP 401）',
      WebDavOutcome.denied => '服务器拒绝目录访问（HTTP 403）',
      WebDavOutcome.redirect => '服务器需要重定向，请使用服务商提供的最终 WebDAV 地址',
      WebDavOutcome.httpError =>
        '服务器请求失败${status == null ? '' : '（HTTP $status）'}',
      WebDavOutcome.timeout => '连接超时，请检查网络或服务器线路',
      WebDavOutcome.tlsError => 'HTTPS 证书验证失败，请核对服务器证书',
      WebDavOutcome.networkError => '网络连接失败，请检查服务器地址和线路',
      WebDavOutcome.invalidResponse => '服务器未返回有效的 WebDAV 目录，请核对地址和根路径',
      WebDavOutcome.cancelled => '请求已取消',
      _ => '连接失败，请重试或复制诊断',
    };
  }
}
