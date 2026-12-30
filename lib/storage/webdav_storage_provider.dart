import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/core/network_service.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart';
import 'package:http_parser/http_parser.dart';
import 'package:xml/xml_events.dart';

import 'webdav_diagnostics.dart';
import 'webdav_redirect_policy.dart';

class WebDavStorageProvider extends StorageProvider {
  WebDavStorageProvider(StorageConfig config, {Dio? publicAssetClient})
    : _publicAssetClient = publicAssetClient,
      displayName = config.name,
      routeScope = sha256
          .convert(
            utf8.encode(
              config.path + '\n' + config.rootPath + '\n' + config.username,
            ),
          )
          .toString(),
      httpHeaders = config.username.isEmpty && config.password.isEmpty
          ? null
          : {
              'Authorization':
                  'Basic ${base64Encode(utf8.encode('${config.username}:${config.password}'))}',
            } {
    final base = parseServer(config.path);
    // A configured root may already contain URL escapes. Keep those escapes
    // while letting Uri encode spaces, '#' and '?' entered as path characters.
    final path = [base.path, config.rootPath]
        .expand((part) => part.split('/'))
        .where((part) => part.isNotEmpty)
        .join('/');
    rootPath = base
        .replace(userInfo: '', path: path.isEmpty ? '/' : '/$path/')
        .toString();
  }

  static Uri parseServer(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const FormatException('请输入有效的 HTTP 或 HTTPS 地址，用户名密码请单独填写');
    }
    return uri;
  }

  static bool _sameOrigin(Uri first, Uri second) =>
      first.scheme == second.scheme &&
      first.host == second.host &&
      first.port == second.port &&
      second.userInfo.isEmpty &&
      !second.hasFragment;

  static bool _safePath(Uri uri) => !uri.pathSegments.any(
    (segment) =>
        segment == '.' ||
        segment == '..' ||
        segment.contains('/') ||
        segment.contains('\\'),
  );

  static const _ns = 'DAV:';
  static final _success = RegExp(r'^HTTP/\S+ 2\d\d\b');
  static const _properties =
      '<propfind xmlns="DAV:"><prop><displayname/>'
      '<getcontentlength/><getlastmodified/><resourcetype/></prop></propfind>';

  @override
  final String displayName;
  @override
  late final String rootPath;
  @override
  final Map<String, String>? httpHeaders;
  final String routeScope;
  CancelToken? _request;
  final _metadataRequests = <CancelToken>{};
  bool _disposed = false;

  late final _dio = NetworkService.createStrictDio(
    BaseOptions(
      headers: httpHeaders,
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 30),
      validateStatus: (status) => status == 207,
      receiveDataWhenStatusError: false,
      followRedirects: false,
    ),
  );

  Future<void> testConnection() async {
    await _readDirectory(rootPath, depth: '0');
  }

  @override
  Future<StorageDirectory> listDirectory(String path) =>
      _readDirectory(path, depth: '1');

  /// A background metadata listing must never cancel the foreground scan.
  Future<StorageDirectory> listMetadataDirectory(String path) =>
      _readDirectory(path, depth: '1', independent: true);

  Future<StorageDirectory> _readDirectory(
    String path, {
    required String depth,
    bool independent = false,
  }) async {
    if (_disposed) throw StateError('WebDAV provider disposed');
    final uri = Uri.parse(path);
    final root = Uri.parse(rootPath);
    if (!_sameOrigin(root, uri) ||
        !_safePath(uri) ||
        !(uri.path == root.path || uri.path.startsWith(root.path))) {
      throw const FormatException('目录不在授权的 WebDAV 根目录内');
    }
    final directory = uri.path.endsWith('/')
        ? uri
        : uri.replace(path: '${uri.path}/');
    final request = CancelToken();
    if (independent) {
      _metadataRequests.add(request);
    } else {
      _request?.cancel();
      _request = request;
    }
    final started = Stopwatch()..start();
    final stage = independent
        ? WebDavStage.metadata
        : depth == '0'
        ? WebDavStage.probe
        : WebDavStage.browse;
    int? responseStatus;
    try {
      final response = await _dio.requestUri<ResponseBody>(
        directory,
        cancelToken: request,
        data: _properties,
        options: Options(
          method: 'PROPFIND',
          headers: {'Depth': depth},
          contentType: 'application/xml; charset=utf-8',
          responseType: ResponseType.stream,
        ),
      );
      responseStatus = response.statusCode;
      final items = <StorageItem>[];
      final sidecars = <StorageItem>[];
      var hasOtherFiles = false;
      var foundDirectory = false;
      var foundDirectChild = false;
      var selfReportedFailure = false;
      await _readResponses(response.data!.stream, (fields) {
        final reference = fields['href'];
        if (reference == null || reference.isEmpty) return;
        final Uri href;
        try {
          href = directory.resolve(reference);
        } on FormatException {
          return;
        }
        if (!_sameOrigin(directory, href) || !_safePath(href)) return;
        final self =
            href.path == directory.path || '${href.path}/' == directory.path;
        if (!self && !href.path.startsWith(directory.path)) return;
        final status = fields['status'];
        if (status != null && !_success.hasMatch(status)) {
          if (self) {
            selfReportedFailure = true;
            throw const FormatException('目录自身返回非成功状态');
          }
          return;
        }
        final isDirectory = fields['resourcetype'] == 'collection';
        if (self) {
          foundDirectory = isDirectory;
          return;
        }
        final remaining =
            href.pathSegments.where((part) => part.isNotEmpty).length -
            directory.pathSegments.where((part) => part.isNotEmpty).length;
        if (remaining != 1) return;
        if (fields['resourcetype'] != null) foundDirectChild = true;

        final label = fields['displayname'];
        final size = fields['getcontentlength'];
        final modified = fields['getlastmodified'];
        final filename = href.pathSegments.lastWhere((part) => part.isNotEmpty);
        final name = label == null || label.isEmpty ? filename : label;
        if (name.startsWith('.')) return;
        final isSidecar =
            !isDirectory && StorageItem.isArtworkOrMetadata(filename);
        if (!isDirectory &&
            !isSidecar &&
            !StorageItem.isVideoName(filename) &&
            (name == filename || !StorageItem.isVideoName(name))) {
          hasOtherFiles = true;
          return;
        }
        DateTime? lastModified;
        if (modified != null && modified.isNotEmpty) {
          try {
            lastModified = parseHttpDate(modified);
          } on FormatException {
            lastModified = DateTime.tryParse(modified);
          }
        }
        // Keep the escaped href and the configured origin for listing and playback.
        (isSidecar ? sidecars : items).add(
          StorageItem(
            name: name,
            path: directory
                .replace(
                  path: href.path,
                  query: href.hasQuery ? href.query : null,
                )
                .toString(),
            isDirectory: isDirectory,
            size: size == null ? null : int.tryParse(size),
            modified: lastModified,
          ),
        );
      });
      // Some cloud DAV gateways omit the self response on Depth:1.
      // Metadata-only listing can accept successful direct children of the
      // requested authorized directory; probes/normal scans stay strict.
      if (!foundDirectory &&
          (!independent || !foundDirectChild || selfReportedFailure)) {
        throw const FormatException('服务器未返回请求的目录');
      }
      WebDavDiagnostics.record(
        stage,
        secure: directory.scheme == 'https',
        status: responseStatus,
        elapsedMs: started.elapsedMilliseconds,
        outcome: WebDavOutcome.complete,
        count: items.length,
      );
      return StorageDirectory(
        items,
        hasOtherFiles: hasOtherFiles || sidecars.isNotEmpty,
        sidecars: sidecars,
      );
    } catch (error) {
      WebDavDiagnostics.record(
        stage,
        secure: directory.scheme == 'https',
        status: error is DioException
            ? error.response?.statusCode ?? responseStatus
            : responseStatus,
        elapsedMs: started.elapsedMilliseconds,
        outcome: WebDavDiagnostics.classify(error),
      );
      rethrow;
    } finally {
      if (_request == request) _request = null;
      _metadataRequests.remove(request);
    }
  }

  static Future<void> _readResponses(
    Stream<List<int>> body,
    void Function(Map<String, String>) onResponse,
  ) async {
    final batches = utf8.decoder
        .bind(body)
        .toXmlEvents(
          validateNesting: true,
          validateDocument: true,
          withParent: true,
        )
        .normalizeEvents();
    const children = {
      '/': {'multistatus'},
      'multistatus': {'response'},
      'response': {'href', 'status', 'propstat'},
      'propstat': {'prop', 'status'},
      'prop': {
        'displayname',
        'getcontentlength',
        'getlastmodified',
        'resourcetype',
      },
      'resourcetype': {'collection'},
    };
    final path = <String>[];
    final response = <String, String>{};
    final group = <String, String>{};
    final text = StringBuffer();
    var textDepth = 0;
    await for (final batch in batches) {
      for (final event in batch) {
        if (event is XmlStartElementEvent) {
          final name = event.localName;
          final parent = path.lastOrNull ?? '/';
          // An unknown parent or namespace excludes its subtree.
          final tag =
              children[parent]?.contains(name) == true &&
                  event.namespaceUri == _ns
              ? name
              : '';
          path.add(tag);
          if (tag == 'resourcetype') {
            group[tag] = '';
          } else if (tag == 'collection') {
            group['resourcetype'] = tag;
          } else if (tag == 'href' ||
              tag == 'status' ||
              (parent == 'prop' && tag.isNotEmpty)) {
            textDepth = path.length;
          }
          if (!event.isSelfClosing) continue;
        } else if (event is! XmlEndElementEvent) {
          if (textDepth != 0) {
            if (event is XmlTextEvent) text.write(event.value);
            if (event is XmlCDATAEvent) text.write(event.value);
          }
          continue;
        }
        final tag = path.removeLast();
        if (textDepth == path.length + 1) {
          final target = path.last == 'response' ? response : group;
          target[tag] = text.toString().trim();
          text.clear();
          textDepth = 0;
        } else if (tag == 'propstat') {
          // A propstat's status can follow its properties.
          final status = group.remove('status');
          if (status == null || _success.hasMatch(status)) {
            response.addAll(group);
          }
          group.clear();
        } else if (tag == 'response') {
          onResponse(response);
          response.clear();
        }
      }
    }
  }

  bool isAuthorizedMediaPath(String path) {
    final uri = Uri.tryParse(path);
    final root = Uri.parse(rootPath);
    return uri != null &&
        _sameOrigin(root, uri) &&
        _safePath(uri) &&
        uri.path.startsWith(root.path) &&
        uri.pathSegments.isNotEmpty &&
        StorageItem.isVideoName(uri.pathSegments.last);
  }

  // Read only listed artwork or NFO files, never forward credentials to another origin.
  late final _assetDio = NetworkService.createStrictDio(
    BaseOptions(
      headers: httpHeaders,
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 20),
      followRedirects: false,
      validateStatus: (status) =>
          status == 200 || const [301, 302, 303, 307, 308].contains(status),
      receiveDataWhenStatusError: false,
    ),
  );

  // A server may place its NFO/artwork on HTTPS object storage. Never send
  // the original WebDAV authorization, cookies or other private headers there.
  static bool publicSidecarRedirect(Uri target, Map<String, String>? auth) =>
      WebDavRedirectPolicy.allowsExternal(target, auth);

  static bool _globallyRoutable(InternetAddress address) {
    final b = address.rawAddress;
    if (address.isLoopback || address.isLinkLocal || address.isMulticast)
      return false;
    if (address.type == InternetAddressType.IPv4) {
      return b[0] != 0 &&
          b[0] != 10 &&
          b[0] != 127 &&
          !(b[0] == 100 && b[1] >= 64 && b[1] <= 127) &&
          !(b[0] == 169 && b[1] == 254) &&
          !(b[0] == 172 && b[1] >= 16 && b[1] <= 31) &&
          !(b[0] == 192 && b[1] == 168) &&
          !(b[0] == 198 && (b[1] == 18 || b[1] == 19)) &&
          b[0] < 224;
    }
    // Global unicast IPv6; excludes local/link-local and mapped v4.
    return b.length == 16 && (b[0] & 0xe0) == 0x20;
  }

  /// Classify blocked addresses without ever emitting IPs, names or allowing
  /// reserved addresses through the redirect guard. The benchmark range is
  /// also used by some VPN synthetic DNS implementations.
  static WebDavSidecarFault? sidecarAddressFault(
    List<InternetAddress> addresses,
  ) {
    if (addresses.isEmpty) return WebDavSidecarFault.privateHost;
    final blocked = addresses.where((v) => !_globallyRoutable(v)).toList();
    if (blocked.isEmpty) return null;
    if (blocked.every(
      (v) =>
          v.type == InternetAddressType.IPv4 &&
          v.rawAddress[0] == 198 &&
          (v.rawAddress[1] == 18 || v.rawAddress[1] == 19),
    )) {
      return WebDavSidecarFault.dnsSyntheticRange;
    }
    return WebDavSidecarFault.privateHost;
  }

  final Dio? _publicAssetClient;
  late final _publicAssetDio =
      _publicAssetClient ??
      NetworkService.createStrictDio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
          followRedirects: false,
          validateStatus: (status) =>
              status == 200 || const [301, 302, 303, 307, 308].contains(status),
          receiveDataWhenStatusError: false,
        ),
      );

  Future<Uint8List> readSidecar(
    String path, {
    int maxBytes = 3 * 1024 * 1024,
  }) async {
    final uri = Uri.parse(path);
    final root = Uri.parse(rootPath);
    if (!_sameOrigin(root, uri) ||
        !_safePath(uri) ||
        !uri.path.startsWith(root.path) ||
        uri.pathSegments.isEmpty ||
        !StorageItem.isArtworkOrMetadata(uri.pathSegments.last)) {
      throw const FormatException('元数据文件不在授权目录内');
    }
    final cancel = CancelToken();
    final result = BytesBuilder(copy: false);
    final started = Stopwatch()..start();
    int? status;
    WebDavSidecarFault? fault;
    try {
      var target = uri;
      var external = false;
      late Response<ResponseBody> response;
      for (var hop = 0; ; hop++) {
        response = await (external ? _publicAssetDio : _assetDio)
            .getUri<ResponseBody>(
              target,
              cancelToken: cancel,
              options: Options(responseType: ResponseType.stream),
            );
        status = response.statusCode;
        if (status == 200) break;
        final location = response.headers.value('location');
        fault = WebDavSidecarFault.location;
        final next = location == null ? null : target.resolve(location);
        fault = null;
        final sub = response.data?.stream.listen((_) {});
        await sub?.cancel();
        if (hop >= 2 ||
            next == null ||
            (target.scheme == 'https' && next.scheme != 'https')) {
          fault = hop >= 2
              ? WebDavSidecarFault.limit
              : next == null
              ? WebDavSidecarFault.location
              : WebDavSidecarFault.downgrade;
          throw const FormatException('sidecarRedirectRejected');
        }
        final sameOrigin = _sameOrigin(root, next);
        // The origin path is enforced for credential-bearing files. External
        // object storage keys may contain encoded slash or Unicode; keep
        // them opaque and rely on the separate HTTPS/host/secret policy.
        if (sameOrigin && !_safePath(next)) {
          fault = WebDavSidecarFault.originPath;
          throw const FormatException('sidecarRedirectRejected');
        }
        final inside =
            sameOrigin &&
            next.path.startsWith(root.path) &&
            next.pathSegments.isNotEmpty &&
            StorageItem.isArtworkOrMetadata(next.pathSegments.last);
        // Same-origin redirects outside the explicitly allowed directory are
        // never accepted. Once redirected externally, never restore auth.
        if (!inside) {
          final same = _sameOrigin(root, next);
          // WebDAV gateways such as AList use a signed /d/ download endpoint
          // outside /dav/. Only follow that narrow signed route without auth.
          final signedGateway =
              same &&
              next.path.startsWith('/d/') &&
              (next.queryParameters['sign']?.isNotEmpty == true ||
                  next.queryParameters['signature']?.isNotEmpty == true);
          if (!signedGateway &&
              (same || !publicSidecarRedirect(next, httpHeaders))) {
            fault = same
                ? WebDavSidecarFault.originPath
                : WebDavSidecarFault.policy;
            throw const FormatException('sidecarRedirectRejected');
          }
          if (!signedGateway && _publicAssetClient == null) {
            final addresses = await InternetAddress.lookup(
              next.host,
            ).timeout(const Duration(seconds: 4));
            fault = sidecarAddressFault(addresses);
            if (fault != null) {
              throw const FormatException('sidecarRedirectPrivateHost');
            }
          }
          external = true;
        }
        target = next;
      }
      final size = int.tryParse(response.headers.value('content-length') ?? '');
      if (size != null && size > maxBytes) {
        fault = WebDavSidecarFault.size;
        throw const FormatException('元数据文件过大');
      }
      await for (final bytes in response.data!.stream) {
        if (result.length + bytes.length > maxBytes) {
          fault = WebDavSidecarFault.size;
          throw const FormatException('元数据文件过大');
        }
        result.add(bytes);
      }
      final bytes = result.takeBytes();
      WebDavDiagnostics.record(
        WebDavStage.sidecar,
        secure: uri.scheme == 'https',
        status: status,
        elapsedMs: started.elapsedMilliseconds,
        outcome: WebDavOutcome.complete,
      );
      return bytes;
    } catch (error) {
      WebDavDiagnostics.record(
        WebDavStage.sidecar,
        secure: uri.scheme == 'https',
        status: error is DioException
            ? error.response?.statusCode ?? status
            : status,
        elapsedMs: started.elapsedMilliseconds,
        outcome: WebDavDiagnostics.classify(error),
        sidecarFault: fault,
      );
      rethrow;
    } finally {
      cancel.cancel();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _request?.cancel();
    for (final request in _metadataRequests) {
      request.cancel();
    }
    _metadataRequests.clear();
    _dio.close(force: true);
    _assetDio.close(force: true);
    _publicAssetDio.close(force: true);
  }
}
