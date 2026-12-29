// A bounded, memory-only status report. No raw URI, request body, headers,
// account IDs, usernames, tokens, device IDs or exception text enter this store.
enum EmbyRequestStage { login, libraries, catalog, search, playbackInfo, playbackReport, other }
enum EmbyRequestOutcome { complete, httpError, timeout, tlsError, networkError, invalidResponse, otherError }

enum EmbyRefusal {
  clientRestriction, deviceRestriction, tokenRejected, accountDisabled,
  libraryPermission, networkPolicy, genericForbidden, gatewayHtml, empty, unreadable,
}

abstract final class EmbyRequestDiagnostics {
  // These are clues derived from exact common denial phrases, not a
  // claim about the server policy. Never append the source string.
  static EmbyRefusal classifyRefusal(String body, {bool html = false}) {
    final s = body.toLowerCase().trim();
    if (s.isEmpty) return EmbyRefusal.empty;
    if (RegExp(r'client (?:is )?not (?:allowed|supported|authorized)|unsupported client|client (?:whitelist|allowlist)|客户端(?:不允许|未授权|被限制)').hasMatch(s)) {
      return EmbyRefusal.clientRestriction;
    }
    if (RegExp(r'device (?:is )?not (?:allowed|authorized)|device (?:whitelist|allowlist)|设备(?:未授权|被限制)').hasMatch(s)) {
      return EmbyRefusal.deviceRestriction;
    }
    if (RegExp(r'invalid (?:access )?token|token (?:is )?(?:invalid|expired|revoked)|令牌(?:无效|过期)').hasMatch(s)) {
      return EmbyRefusal.tokenRejected;
    }
    if (RegExp(r'(?:user|account) (?:is )?(?:disabled|suspended|locked)|账号(?:已禁用|被锁定)').hasMatch(s)) {
      return EmbyRefusal.accountDisabled;
    }
    if (RegExp(r'library (?:access )?(?:denied|forbidden)|no permission for (?:the )?(?:library|folder|requested operation)|片库(?:无权限|未授权)').hasMatch(s)) {
      return EmbyRefusal.libraryPermission;
    }
    if (RegExp(r'ip (?:address )?(?:is )?(?:blocked|denied|not allowed)|remote access (?:is )?disabled|地区限制|ip地址被拒绝').hasMatch(s)) {
      return EmbyRefusal.networkPolicy;
    }
    if (html || s.startsWith('<!doctype html') || s.startsWith('<html')) {
      return EmbyRefusal.gatewayHtml;
    }
    return EmbyRefusal.genericForbidden;
  }

  static const _limit = 60;
  static final _entries = <String>[];
  static EmbyRequestStage stageFor(Uri uri) {
    final p = uri.pathSegments;
    if (p.isEmpty) return EmbyRequestStage.other;
    if (p.last == 'AuthenticateByName') return EmbyRequestStage.login;
    if (p.last == 'Views') return EmbyRequestStage.libraries;
    if (p.last == 'PlaybackInfo') return EmbyRequestStage.playbackInfo;
    if (p.contains('Sessions') && p.contains('Playing')) {
      return EmbyRequestStage.playbackReport;
    }
    if (p.last == 'Items') {
      return uri.queryParameters.containsKey('SearchTerm')
          ? EmbyRequestStage.search
          : EmbyRequestStage.catalog;
    }
    return EmbyRequestStage.other;
  }
  static String record(EmbyRequestStage stage, {
    required int? status, required int elapsedMs,
    required EmbyRequestOutcome outcome, required bool secure,
    EmbyRefusal? refusal,
  }) {
    final code = status == null ? 'NO_RESPONSE' : 'HTTP $status';
    final connection = secure ? 'HTTPS' : 'HTTP';
    final entry = '${DateTime.now().toIso8601String()} ${stage.name} $connection $code ${outcome.name} ${elapsedMs}ms${refusal == null ? '' : ' refusal=${refusal.name}'}';
    if (_entries.length >= _limit) _entries.removeAt(0);
    _entries.add(entry);
    return entry;
  }
  // Whitelist policy booleans and counts only. Never copy raw server policy,
  // folder IDs, device IDs or raw error/body text into diagnostics.
  static void recordPolicy(Object? value) {
    final summary = <String>[];
    if (value is Map) {
      for (final key in const [
        'IsDisabled', 'EnableRemoteAccess', 'EnableMediaPlayback',
        'EnableAllFolders', 'EnableAllDevices',
      ]) {
        final field = value[key];
        if (field is bool) summary.add('$key=$field');
      }
      for (final key in const ['EnabledFolders', 'EnabledDevices']) {
        final field = value[key];
        if (field is List) summary.add('${key}Count=${field.length}');
      }
    }
    if (_entries.length >= _limit) _entries.removeAt(0);
    _entries.add('${DateTime.now().toIso8601String()} policy ${summary.isEmpty ? 'notReported' : summary.join(' ')}');
  }

  static List<String> get entries => List.unmodifiable(_entries);
}
