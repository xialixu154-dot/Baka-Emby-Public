import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../core/app_logger.dart';
import '../playback/domain/external_subtitle.dart';
import 'emby_request_diagnostics.dart';
import 'redirect_security.dart';
import 'emby_poster_cache.dart';
import 'emby_sdk_contract.dart';

class EmbyError implements Exception {
  const EmbyError(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
}

const downloadRestartRequiredPrefix = '需要确认重新下载：';

const downloadRouteRequiredPrefix = '外部下载线路待确认：';

Uri? pendingDownloadOrigin(String? failure) {
  if (failure == null || !failure.startsWith(downloadRouteRequiredPrefix))
    return null;
  final uri = Uri.tryParse(
    failure.substring(downloadRouteRequiredPrefix.length),
  );
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/'))
    return null;
  return Uri.parse(uri.origin);
}

String nonce() {
  final random = Random.secure();
  return base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
}

class EmbyAccount {
  const EmbyAccount(this.server, this.user, this.name, this.token, this.device);
  final Uri server;
  final String user, name, token, device;
  factory EmbyAccount.fromJson(Map data) => EmbyAccount(
    EmbyClient.parseServer(data['server'] as String),
    data['user'] as String,
    data['name'] as String,
    data['token'] as String,
    data['device'] as String,
  );
  Map<String, String> toJson() => {
    'server': server.toString(),
    'user': user,
    'name': name,
    'token': token,
    'device': device,
  };
}

class EmbyItem {
  EmbyItem(Map data)
    : raw = data,
      id = data['Id'] as String? ?? '',
      title = data['Name'] as String? ?? '未命名',
      folder =
          data['IsFolder'] == true ||
          const {
            'Season',
            'Series',
            'CollectionFolder',
            'BoxSet',
            'Folder',
          }.contains(data['Type']),
      image = (data['ImageTags'] as Map?)?.containsKey('Primary') ?? false;
  final Map raw;
  String? get type => raw['Type'];
  String? get overview {
    final v = raw['Overview'];
    if (v is! String || v.trim().isEmpty) return null;
    final text = v.trim();
    return text.length > 4000 ? text.substring(0, 4000) : text;
  }

  String? get productionYear {
    final n = raw['ProductionYear'];
    final y = n is int
        ? n
        : n is String
        ? int.tryParse(n)
        : null;
    return y != null && y >= 1800 && y <= 2200 ? y.toString() : null;
  }

  int? get season =>
      type == 'Season' ? raw['IndexNumber'] : raw['ParentIndexNumber'];
  int? get episode => type == 'Episode' ? raw['IndexNumber'] : null;
  String get label => episode == null ? title : '第 $episode 集 · $title';
  int get duration => (raw['RunTimeTicks'] as int? ?? 0) ~/ 10000;
  int get position => raw['UserData']?['Played'] == true
      ? 0
      : (raw['UserData']?['PlaybackPositionTicks'] as int? ?? 0) ~/ 10000;
  static int compare(EmbyItem a, EmbyItem b) {
    final order = (a.season ?? 0x7fffffff).compareTo(b.season ?? 0x7fffffff);
    return order != 0
        ? order
        : (a.episode ?? 0x7fffffff).compareTo(b.episode ?? 0x7fffffff);
  }

  final String id, title;
  final bool folder, image;
}

class EmbySource {
  EmbySource(this.raw, this.container, this.session);
  final Map raw;
  final String container;
  final String? session;
  String get id => raw['Id'];
  int get duration => (raw['RunTimeTicks'] as int? ?? 0) ~/ 10000;
  List<Map> tracks(String type) =>
      (raw['MediaStreams'] as List? ?? [])
          .whereType<Map>()
          .where(
            (t) => t['Type'] == type && t['Index'] is int && t['Index'] >= 0,
          )
          .toList()
        ..sort((a, b) => (a['Index'] as int).compareTo(b['Index']));
  List<Map> internal(String type) =>
      tracks(type).where((t) => t['IsExternal'] != true).toList();
  String get specs {
    final v = tracks('Video').firstOrNull ?? {};
    final h = v['Height'] ?? raw['Height'];
    final w = v['Width'] ?? raw['Width'];
    return [
      if (w == 3840 || w == 4096 || h == 2160) '4K' else if (h != null) '${h}p',
      if (w != null && h != null) '$w×$h',
      v['VideoRangeType'] ?? v['VideoRange'],
      v['Codec'],
      container,
    ].whereType<String>().join(' · ');
  }

  String get label => [specs, raw['Name']].whereType<String>().join(' · ');
  String get edition =>
      (raw['Edition'] ??
              raw['EditionName'] ??
              RegExp(
                r'director.?s? cut|extended|theatrical|unrated|final cut|导演剪辑|加长|院线|未删减',
                caseSensitive: false,
              ).firstMatch(label)?.group(0) ??
              '')
          .toString()
          .toLowerCase();
}

// Session-local pagination over the server-authorized top level views.
class _ScopedCatalog {
  _ScopedCatalog(
    this.account,
    this.term,
    this.itemTypes,
    List<EmbyItem> authorized,
  ) : views = authorized
          .map((v) => v.id)
          .where((id) => id.isNotEmpty)
          .toSet()
          .toList();
  final EmbyAccount account;
  final String? term;
  final String itemTypes;
  final List<String> views;
  final seen = <String>{}, viewSeen = <String>{};
  int view = 0, offset = 0, emitted = 0;
  bool busy = false;
  bool matches(EmbyAccount a, String? search, String types, int start) =>
      a.server == account.server &&
      a.user == account.user &&
      a.token == account.token &&
      a.device == account.device &&
      search == term &&
      types == itemTypes &&
      start == emitted;
}

class EmbyClient {
  EmbyClient(this.server, this.device);
  final Uri server;
  final String device;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  static const _timeout = Duration(seconds: 15);
  final _artHttp = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..maxConnectionsPerHost = 4;
  final _posters = EmbyPosterCache<(Uri, String, String, String, String)>();

  void clearPosters() => _posters.clear();

  static Uri parseServer(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty) {
      throw const EmbyError('请输入不带账号、密码和参数的 HTTPS 服务器地址。');
    }
    return uri;
  }

  Uri endpoint(List<String> segments, [Map<String, String>? query]) =>
      server.replace(
        pathSegments: [
          ...server.pathSegments.where((e) => e.isNotEmpty),
          ...segments,
        ],
        queryParameters: query,
      );
  // Emby User Authentication: identify the actual client and the logged-in
  // user in the documented primary Authorization header. The same valid
  // token is carried in its supported Token field and X-Emby-Token; all
  // authentication fields stay on the authorized origin.
  static String _authValue(String value) {
    if (value.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      throw const EmbyError('服务器返回了无效的认证信息，请重新登录。');
    }
    return value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
  }

  Map<String, String> headers([EmbyAccount? account]) {
    final fields = <String>[
      if (account != null) 'UserId="${_authValue(account.user)}"',
      'Client="Baka Emby"',
      'Device="Baka"',
      'DeviceId="${_authValue(account?.device ?? device)}"',
      'Version="0.2.34"',
      if (account != null) 'Token="${_authValue(account.token)}"',
    ];
    return {
      'Authorization': 'Emby ${fields.join(', ')}',
      'Accept': 'application/json',
      if (account != null) 'X-Emby-Token': account.token,
    };
  }

  Future<Map> _json(Uri uri, {EmbyAccount? account, Map? data}) async {
    final watch = Stopwatch()..start();
    final stage = EmbyRequestDiagnostics.stageFor(uri);
    int? status;
    var result = EmbyRequestOutcome.complete;
    EmbyRefusal? refusal;
    try {
      final request = await _http
          .openUrl(data != null ? 'POST' : 'GET', uri)
          .timeout(_timeout);
      request.followRedirects = false;
      headers(account).forEach(request.headers.set);
      if (data != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(data));
      }
      final response = await request.close().timeout(_timeout);
      status = response.statusCode;
      if (response.statusCode == 204 && data != null) {
        await response.drain<void>();
        return {};
      }
      if (response.statusCode != 200) {
        result = EmbyRequestOutcome.httpError;
        if (response.statusCode == 403) {
          refusal = await _refusal(response);
        } else {
          await response.listen(null).cancel();
        }
        throw EmbyError(switch (response.statusCode) {
          401 => '账号密码错误或登录已失效。',
          403 => '服务器未授权此操作。',
          >= 300 && < 400 => '服务器要求跳转，请填写最终的 HTTPS 地址。',
          _ => 'Emby 返回 HTTP ${response.statusCode}。',
        }, statusCode: response.statusCode);
      }
      final content = await _read(response, 8 * 1024 * 1024);
      if (content.isEmpty && data != null) return {};
      final body = jsonDecode(utf8.decode(content));
      if (body is! Map) throw const FormatException();
      return body;
    } on EmbyError {
      rethrow;
    } catch (error) {
      result = switch (error) {
        TimeoutException() => EmbyRequestOutcome.timeout,
        HandshakeException() => EmbyRequestOutcome.tlsError,
        SocketException() => EmbyRequestOutcome.networkError,
        FormatException() => EmbyRequestOutcome.invalidResponse,
        _ => EmbyRequestOutcome.otherError,
      };
      throw const EmbyError('无法连接 Emby，或响应无效。请检查地址、网络和证书。');
    } finally {
      final entry = EmbyRequestDiagnostics.record(
        stage,
        status: status,
        elapsedMs: watch.elapsedMilliseconds,
        outcome: result,
        secure: uri.scheme == 'https',
        refusal: refusal,
      );
      // No URL, body, credentials, device identifiers or exception string.
      if (result == EmbyRequestOutcome.complete) {
        Log.i('Emby', entry);
      } else {
        Log.w('Emby', entry);
      }
    }
  }

  // Inspect a small bounded prefix locally, then discard it. Never log
  // error bodies or arbitrary headers and never retry a forbidden request.
  Future<EmbyRefusal> _refusal(HttpClientResponse response) async {
    final isHtml = response.headers.contentType?.mimeType == 'text/html';
    final bytes = <int>[];
    final iterator = StreamIterator<List<int>>(response);
    final watch = Stopwatch()..start();
    try {
      while (bytes.length < 4096) {
        final left = 2000 - watch.elapsedMilliseconds;
        if (left <= 0) return EmbyRefusal.unreadable;
        if (!await iterator.moveNext().timeout(Duration(milliseconds: left)))
          break;
        bytes.addAll(iterator.current.take(4096 - bytes.length));
      }
      return EmbyRequestDiagnostics.classifyRefusal(
        utf8.decode(bytes, allowMalformed: true),
        html: isHtml,
      );
    } catch (_) {
      return EmbyRefusal.unreadable;
    } finally {
      try {
        await iterator.cancel().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
    }
  }

  Future<List<int>> _read(HttpClientResponse response, int max) async {
    final result = <int>[];
    await for (final bytes in response.timeout(_timeout)) {
      if (result.length + bytes.length > max) throw const FormatException();
      result.addAll(bytes);
    }
    return result;
  }

  Future<EmbyAccount> login(String username, String password) async {
    final result = await _json(
      endpoint(EmbySdkContract.authenticateByName),
      data: {'Username': username, 'Pw': password},
    );
    final user = result['User'];
    final id = user is Map ? user['Id'] : null;
    final token = result['AccessToken'];
    if (id is! String || id.isEmpty || token is! String || token.isEmpty) {
      throw const EmbyError('服务器没有返回有效的登录信息。');
    }
    final userMap = user as Map;
    EmbyRequestDiagnostics.recordPolicy(userMap['Policy']);
    return EmbyAccount(
      server,
      id,
      userMap['Name'] as String? ?? username,
      token,
      device,
    );
  }

  Future<List<EmbyItem>> library(
    EmbyAccount account, {
    String? parent,
    int start = 0,
  }) async {
    if (parent == null) {
      final data = await _json(
        endpoint(
          EmbySdkContract.userViews(account.user),
          EmbySdkContract.viewsQuery,
        ),
        account: account,
      );
      return (data['Items'] as List? ?? const [])
          .whereType<Map>()
          .map(EmbyItem.new)
          .where((item) => item.id.isNotEmpty)
          .toList();
    }
    // Some servers cap the response well below the requested Limit. Assemble
    // one bounded UI page using the actual offsets and explicit server total.
    final result = <EmbyItem>[];
    final seen = <String>{};
    var offset = start;
    while (result.length < 50) {
      final limit = 50 - result.length;
      final data = await _json(
        endpoint(
          ['Users', account.user, 'Items'],
          {
            'ParentId': parent,
            'StartIndex': '$offset',
            'Limit': '$limit',
            'Recursive': 'false',
            'EnableUserData': 'true',
            'Fields': 'ProviderIds',
          },
        ),
        account: account,
      );
      final rows = data['Items'];
      if (rows is! List || rows.length > limit) {
        throw const EmbyError('服务器返回的片库分页无效，请重试。');
      }
      for (final row in rows) {
        if (row is! Map ||
            row['Id'] is! String ||
            (row['Id'] as String).isEmpty ||
            !seen.add(row['Id'] as String)) {
          throw const EmbyError('服务器返回重复或无效的分页，请重试。');
        }
        result.add(EmbyItem(row));
      }
      offset += rows.length;
      if (_pageExhausted(rows.length, limit, offset, data['TotalRecordCount']))
        break;
    }
    return result;
  }

  // A known larger total takes precedence over a short (server-capped) page.
  // An empty page with a larger total is inconsistent, not successful EOF.
  static bool _pageExhausted(
    int count,
    int requested,
    int offset,
    Object? total,
  ) {
    final known = total is int && total >= 0;
    if (count == 0) {
      if (known && offset < total) {
        throw const EmbyError('服务器分页未返回数据，请重试。');
      }
      return true;
    }
    return known ? offset >= total : count < requested;
  }

  // The home and search surfaces browse only views explicitly returned by
  // the server for this logged-in account. No root-wide recursion and no
  // alternate endpoint or identity after a permission refusal.
  _ScopedCatalog? _catalog;
  int _catalogGeneration = 0;

  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async {
    // Limit only to the two documented media types; authorized view scope stays intact.
    if (itemType != null && itemType != 'Movie' && itemType != 'Series') {
      throw const EmbyError('不支持的影片分类。');
    }
    final itemTypes = itemType ?? 'Movie,Series';
    if (account.server != server || account.device != device || start < 0) {
      throw const EmbyError('片库会话与当前服务器不一致，请重新打开片库。');
    }
    late final _ScopedCatalog cursor;
    if (start == 0) {
      final generation = ++_catalogGeneration;
      _catalog = null;
      final views = await library(account);
      cursor = _ScopedCatalog(account, searchTerm, itemTypes, views);
      if (generation != _catalogGeneration) {
        throw const EmbyError('片库已切换。');
      }
      _catalog = cursor;
    } else {
      final existing = _catalog;
      if (existing == null ||
          !existing.matches(account, searchTerm, itemTypes, start)) {
        throw const EmbyError('片库列表已更新，请刷新后继续浏览。');
      }
      cursor = existing;
    }
    if (cursor.busy) throw const EmbyError('片库正在加载，请稍后再试。');
    cursor.busy = true;
    final result = <EmbyItem>[];
    try {
      var requests = 0;
      while (result.length < 50 && cursor.view < cursor.views.length) {
        if (!identical(_catalog, cursor)) throw const EmbyError('片库已切换。');
        if (++requests > 64) {
          throw const EmbyError('片库较大，请按片库分类浏览。');
        }
        final limit = 50 - result.length;
        final folder = cursor.views[cursor.view];
        final data = await _json(
          endpoint(
            ['Users', account.user, 'Items'],
            {
              'ParentId': folder,
              'IncludeItemTypes': cursor.itemTypes,
              'EnableUserData': 'true',
              'Fields': EmbySdkContract.homeCatalogFields,
              'Recursive': 'true',
              if (searchTerm != null)
                'SearchTerm': searchTerm
              else ...{
                'SortBy': 'DateCreated',
                'SortOrder': 'Descending',
              },
              'StartIndex': '${cursor.offset}',
              'Limit': '$limit',
            },
          ),
          account: account,
        );
        final rows = data['Items'];
        if (rows is! List || rows.length > limit) {
          throw const EmbyError('服务器返回的片库分页无效，请刷新片库。');
        }
        var novelInView = 0;
        for (final row in rows.whereType<Map>()) {
          final item = EmbyItem(row);
          if (item.id.isEmpty) continue;
          if (cursor.viewSeen.add(item.id)) novelInView++;
          if (cursor.seen.add(item.id)) result.add(item);
        }
        if (rows.isNotEmpty && novelInView == 0) {
          throw const EmbyError('服务器未返回新的分页结果，请刷新片库。');
        }
        cursor.offset += rows.length;
        final total = data['TotalRecordCount'];
        if (_pageExhausted(rows.length, limit, cursor.offset, total)) {
          cursor.view++;
          cursor.offset = 0;
          cursor.viewSeen.clear();
        }
      }
      if (!identical(_catalog, cursor)) throw const EmbyError('片库已切换。');
      cursor.emitted += result.length;
      return result;
    } catch (_) {
      // In particular a 401/403 ends this browse. Do not query another
      // folder, use another route, reuse partial data, or alter credentials.
      if (identical(_catalog, cursor)) _catalog = null;
      rethrow;
    } finally {
      cursor.busy = false;
    }
  }

  Future<List<int>> poster(EmbyAccount account, EmbyItem item) => _posters.get((
    account.server,
    account.user,
    account.token,
    item.id,
    '${item.raw['ImageTags']?['Primary'] ?? ''}',
  ), () => _fetchPoster(account, item));

  Future<List<int>> _fetchPoster(EmbyAccount account, EmbyItem item) async {
    final request = await _artHttp
        .getUrl(
          endpoint(
            ['Items', item.id, 'Images', 'Primary'],
            {'maxWidth': '300'},
          ),
        )
        .timeout(_timeout);
    request.followRedirects = false;
    headers(account).forEach(request.headers.set);
    final response = await request.close().timeout(_timeout);
    if (response.statusCode != 200 ||
        !(response.headers.contentType?.mimeType.startsWith('image/') ??
            false)) {
      await response.listen(null).cancel();
      return [];
    }
    return _read(response, 2 * 1024 * 1024);
  }

  Future<Uri> direct(EmbyAccount account, EmbyItem item) async =>
      (await directWithSubtitles(account, item)).url;

  Future<({Uri url, List<ExternalSubtitle> subtitles})> directWithSubtitles(
    EmbyAccount account,
    EmbyItem item,
  ) async {
    return directSource(account, item, (await sources(account, item)).first);
  }

  Future<void> report(EmbyAccount account, Map payload, String event) async {
    await _json(
      endpoint(['Sessions', 'Playing', if (event.isNotEmpty) event]),
      account: account,
      data: payload,
    );
  }

  /// Pinned official UserLibraryServiceApi getUsersByUseridItemsById.
  /// Read only the already authorized, explicitly opened item, not a catalog.
  Future<EmbyItem> itemDetails(EmbyAccount account, EmbyItem item) async {
    if (account.server != server || account.device != device || item.id.isEmpty)
      throw const EmbyError('影片会话已切换。');
    final result = await _json(
      endpoint(EmbySdkContract.itemDetails(account.user, item.id)),
      account: account,
    );
    final details = EmbyItem(result);
    if (details.id != item.id ||
        (item.type != null && details.type != item.type))
      throw const EmbyError('影片信息与当前条目不一致。');
    return details;
  }

  Future<List<EmbySource>> sources(EmbyAccount account, EmbyItem item) async {
    final data = await _json(
      endpoint(['Items', item.id, 'PlaybackInfo']),
      account: account,
      data: {
        'UserId': account.user,
        'EnableDirectPlay': true,
        'EnableDirectStream': false,
        'EnableTranscoding': false,
      },
    );
    final result = <EmbySource>[];
    for (final media
        in (data['MediaSources'] as List? ?? const []).whereType<Map>()) {
      final id = media['Id'];
      final container = (media['Container'] as String?)
          ?.split(',')
          .first
          .trim()
          .toLowerCase();
      if (id is String &&
          id.isNotEmpty &&
          media['SupportsDirectPlay'] == true &&
          const {
            'mp4',
            'mkv',
            'webm',
            'm4v',
            'mov',
            'ts',
            'avi',
            'mpeg',
            'mpg',
            'wmv',
            'flv',
          }.contains(container)) {
        result.add(EmbySource(media, container!, data['PlaySessionId']));
      }
    }
    if (result.isEmpty) throw const EmbyError('没有可原画直放的视频，本版未启用转码。');
    return result;
  }

  ({Uri url, List<ExternalSubtitle> subtitles}) directSource(
    EmbyAccount account,
    EmbyItem item,
    EmbySource source,
  ) {
    final media = source.raw;
    final id = source.id;
    final container = source.container;
    final subtitles = <ExternalSubtitle>[];
    final seen = <int>{};
    final streams = media['MediaStreams'];
    if (streams is List) {
      for (final track in streams.whereType<Map>()) {
        final index = track['Index'];
        if (track['Type'] != 'Subtitle' ||
            track['IsExternal'] != true ||
            track['IsTextSubtitleStream'] != true ||
            index is! int ||
            index < 0 ||
            !seen.add(index)) {
          continue;
        }
        final title = [track['DisplayTitle'], track['Title'], track['Language']]
            .whereType<String>()
            .map((v) => v.trim())
            .firstWhere((v) => v.isNotEmpty, orElse: () => '轨道 $index');
        final uri = endpoint([
          'Videos',
          item.id,
          id,
          'Subtitles',
          '$index',
          'Stream.srt',
        ]);
        subtitles.add(
          ExternalSubtitle(
            title,
            () => _readSubtitle(account, uri),
            index: index,
          ),
        );
      }
    }
    return (
      url: endpoint(
        ['Videos', item.id, 'stream.$container'],
        {'Static': 'true', 'MediaSourceId': id},
      ),
      subtitles: List<ExternalSubtitle>.unmodifiable(subtitles),
    );
  }

  // Use Emby's permission-enforcing download endpoint only. Never fall back
  // to the playback URL or forward the token to a redirected origin.
  Future<HttpClientResponse> downloadResponse(
    HttpClient http,
    EmbyAccount a,
    String id, {
    Future<bool> Function(Uri origin)? approveExternalOrigin,
    int resumeAt = 0,
    String? validator,
  }) async {
    if (a.server != server ||
        id.isEmpty ||
        id.contains('/') ||
        id == '..' ||
        id == '.') {
      throw const EmbyError('无效的下载请求');
    }
    final upstream = endpoint(['Items', id, 'Download']);
    var target = upstream;
    var keepCredentials = true;
    final visited = <Uri>{};
    final approved = <String>{};
    for (var hop = 0; hop <= 5; hop++) {
      if (!visited.add(target)) throw const EmbyError('下载线路重定向循环');
      final req = await http
          .getUrl(target)
          .timeout(const Duration(seconds: 20));
      req.followRedirects = false;
      if (keepCredentials) headers(a).forEach(req.headers.set);
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (resumeAt > 0) {
        if (validator == null)
          throw const EmbyError(
            '${downloadRestartRequiredPrefix}缺少文件校验标识，已保留部分文件',
          );
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$resumeAt-');
        if (keepCredentials) req.headers.set('If-Range', validator);
      }
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (const {301, 302, 303, 307, 308}.contains(res.statusCode)) {
        final locations = res.headers[HttpHeaders.locationHeader];
        await res.listen(null).cancel();
        if (hop == 5 ||
            locations == null ||
            locations.length != 1 ||
            locations.single.trim().isEmpty) {
          throw const EmbyError('下载线路重定向无效或次数过多');
        }
        final Uri next;
        try {
          next = target.resolve(locations.single).removeFragment();
        } catch (_) {
          throw const EmbyError('下载线路地址无效');
        }
        final sameOrigin =
            next.host.isNotEmpty &&
            next.scheme == upstream.scheme &&
            next.origin == upstream.origin;
        if (next.userInfo.isNotEmpty ||
            next.host.isEmpty ||
            (target.scheme == 'https' && next.scheme != 'https') ||
            (!sameOrigin && next.scheme != 'https')) {
          throw const EmbyError('已阻止不安全的下载线路');
        }
        if (!sameOrigin) {
          // Accept server-signed CDN URLs, but never send Emby credentials.
          // Do not log or persist the path/query of a signed URL.
          if (externalRedirectContainsToken(next.toString(), a.token)) {
            throw const EmbyError('已阻止包含 Emby 登录信息的外部下载线路');
          }
          final origin = Uri.parse(next.origin);
          if (!approved.contains(origin.origin)) {
            if (!(await approveExternalOrigin?.call(origin) ?? false)) {
              throw EmbyError('${downloadRouteRequiredPrefix}${origin.origin}');
            }
            approved.add(origin.origin);
          }
          keepCredentials = false;
        }
        target = next;
        continue;
      }
      final total = res.contentLength;
      final mime = res.headers.contentType?.mimeType.toLowerCase();
      final encoding = res.headers.value(HttpHeaders.contentEncodingHeader);
      if (resumeAt > 0 &&
          (res.statusCode == 200 ||
              res.statusCode == 416 ||
              res.statusCode == 206)) {
        final range = RegExp(
          r'^bytes (\d+)-(\d+)/(\d+)$',
        ).firstMatch(res.headers.value('content-range') ?? '');
        final from = int.tryParse(range?[1] ?? '');
        final to = int.tryParse(range?[2] ?? '');
        final size = int.tryParse(range?[3] ?? '');
        if (res.statusCode != 206 ||
            from != resumeAt ||
            to == null ||
            size == null ||
            to != size - 1 ||
            total != size - resumeAt ||
            res.headers.value('etag') != validator) {
          await res.listen(null).cancel();
          throw const EmbyError(
            '${downloadRestartRequiredPrefix}服务器不支持安全续传或文件已变化，已保留部分文件',
          );
        }
      }
      if (res.statusCode != (resumeAt > 0 ? 206 : 200) ||
          total <= 0 ||
          const {
            'text/html',
            'application/xhtml+xml',
            'application/json',
            'text/plain',
            'application/xml',
            'text/xml',
          }.contains(mime) ||
          (encoding != null && encoding.toLowerCase() != 'identity')) {
        await res.listen(null).cancel();
        if (res.statusCode == 403) throw const EmbyError('服务器拒绝下载，请检查账号下载权限');
        if (res.statusCode == 401) throw const EmbyError('登录失效或下载线路授权已过期，请重试');
        if (res.statusCode != (resumeAt > 0 ? 206 : 200))
          throw EmbyError('服务器拒绝下载 HTTP ${res.statusCode}');
        throw const EmbyError('无法确认完整视频文件');
      }
      return res;
    }
    throw const EmbyError('下载线路重定向次数过多');
  }

  Future<List<int>> _readSubtitle(EmbyAccount account, Uri uri) async {
    try {
      final request = await _http.getUrl(uri).timeout(_timeout);
      request.followRedirects = false;
      headers(account).forEach(request.headers.set);
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != 200 ||
          const {
            'text/html',
            'application/xhtml+xml',
            'application/json',
          }.contains(response.headers.contentType?.mimeType) ||
          response.contentLength > ExternalSubtitle.maxBytes) {
        await response.listen(null).cancel();
        throw const EmbyError('服务器字幕无法读取，请试另一轨或挂载本地字幕。');
      }
      final data = await _read(
        response,
        ExternalSubtitle.maxBytes,
      ).timeout(_timeout);
      ExternalSubtitle.checkSrt(data);
      return data;
    } on EmbyError {
      rethrow;
    } catch (_) {
      throw const EmbyError('服务器字幕无法读取，请试另一轨或挂载本地字幕。');
    }
  }

  void close() {
    _catalog = null;
    _posters.close();
    _artHttp.close(force: true);
    _http.close(force: true);
  }
}

/// Only the negotiated video can be requested. Tokens are never handed to the player.
class EmbyStream {
  EmbyStream._(this._server, this._http, this.url);
  final HttpServer _server;
  final HttpClient _http;
  final Uri url;
  static Future<EmbyStream> open(
    Uri upstream,
    Map<String, String> headers,
    void Function(int) failure, {
    Future<bool> Function(Uri origin)? approveExternalOrigin,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    final path = '/${nonce()}/${upstream.pathSegments.last}';
    final decisions = <String, Future<bool>>{};

    Future<HttpClientResponse?> follow(String method, String? range) async {
      var target = upstream;
      var keepCredentials = true;
      final visited = <Uri>{};
      for (var hop = 0; hop <= 5; hop++) {
        if (!visited.add(target)) {
          failure(310);
          return null;
        }
        final request = await client.openUrl(method, target);
        request.followRedirects = false;
        if (keepCredentials) headers.forEach(request.headers.set);
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
        final response = await request.close().timeout(
          const Duration(seconds: 20),
        );
        if (!const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
          return response;
        }
        final locations = response.headers[HttpHeaders.locationHeader];
        await response.listen(null).cancel();
        if (hop == 5 || locations == null || locations.length != 1) {
          failure(310);
          return null;
        }
        final location = locations.single;
        final next = target.resolve(location).removeFragment();
        final sameOrigin =
            next.host.isNotEmpty &&
            next.scheme == upstream.scheme &&
            next.origin == upstream.origin;
        if (next.userInfo.isNotEmpty ||
            next.host.isEmpty ||
            (target.scheme == 'https' && next.scheme != 'https') ||
            (!sameOrigin && next.scheme != 'https')) {
          failure(311);
          return null;
        }
        if (!sameOrigin) {
          // URL-signed CDN links are allowed; the Emby session token is not.
          final token = headers.entries
              .where((e) => e.key.toLowerCase() == 'x-emby-token')
              .firstOrNull
              ?.value;
          if (token != null &&
              token.isNotEmpty &&
              externalRedirectContainsToken(next.toString(), token)) {
            failure(311);
            return null;
          }
          final origin = next.origin;
          final approved = await decisions.putIfAbsent(
            origin,
            () async =>
                await approveExternalOrigin?.call(Uri.parse(origin)) ?? false,
          );
          if (!approved) {
            failure(312);
            return null;
          }
          keepCredentials = false;
        }
        target = next;
      }
      return null;
    }

    server.listen((local) async {
      final output = local.response;
      try {
        if (local.uri.path != path ||
            !const {'GET', 'HEAD'}.contains(local.method)) {
          output.statusCode = 404;
          return;
        }
        final response = await follow(
          local.method,
          local.headers.value(HttpHeaders.rangeHeader),
        );
        if (response == null) {
          output.statusCode = 502;
          return;
        }
        if (!const {200, 206, 416}.contains(response.statusCode)) {
          failure(response.statusCode);
          output.statusCode = 502;
          await response.listen(null).cancel();
          return;
        }
        output.statusCode = response.statusCode;
        for (final name in [
          HttpHeaders.contentTypeHeader,
          HttpHeaders.contentLengthHeader,
          HttpHeaders.contentRangeHeader,
          HttpHeaders.acceptRangesHeader,
        ]) {
          if (response.headers[name] case final values?) {
            output.headers.set(name, values);
          }
        }
        if (local.method == 'GET') await output.addStream(response);
      } catch (_) {
        failure(0);
        try {
          output.statusCode = 502;
        } catch (_) {}
      } finally {
        try {
          await output.close();
        } catch (_) {}
      }
    });
    return EmbyStream._(
      server,
      client,
      Uri(scheme: 'http', host: '127.0.0.1', port: server.port, path: path),
    );
  }

  Future<void> close() async {
    _http.close(force: true);
    await _server.close(force: true);
  }
}
