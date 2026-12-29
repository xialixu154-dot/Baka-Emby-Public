import 'dart:convert';
import 'dart:io';
import 'package:baka/emby/emby_client.dart';

void check(bool pass, String message) {
  if (!pass) throw StateError(message);
}

Future<void> main(List<String> args) async {
  const token = 'fixture-session-token-0123456789';
  final context = SecurityContext()
    ..useCertificateChain(args[0])
    ..usePrivateKey(args[1]);
  final trust = SecurityContext(withTrustedRoots: true)
    ..setTrustedCertificates(args[0]);
  final cdn = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    context,
  );
  final emby = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final relay = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    context,
  );
  relay.listen((request) async {
    check(
      request.headers.value('X-Emby-Token') == null &&
          request.headers.value('X-Emby-Authorization') == null,
      'relay authentication isolation',
    );
    request.response.statusCode = 307;
    request.response.headers.set(
      'Location',
      request.uri.path == '/down.mp4'
          ? 'http://127.0.0.1:${emby.port}/direct.mp4'
          : 'https://127.0.0.1:${cdn.port}/real.mp4?sig=cdn-signed-url',
    );
    await request.response.close();
  });
  var cdnHits = 0;
  var sameOriginAuthenticated = false;
  final localhost = HttpClient();
  cdn.listen((request) async {
    cdnHits++;
    check(
      request.uri.queryParameters['sig'] == 'cdn-signed-url',
      'CDN signature',
    );
    check(
      request.headers.value('X-Emby-Token') == null,
      'no Emby token to CDN',
    );
    check(
      request.headers.value('Authorization') == null,
      'no auth header to CDN',
    );
    check(request.headers.value('Cookie') == null, 'no cookie to CDN');
    check(
      request.headers.value('Range') == 'bytes=0-2',
      'range survives redirect',
    );
    final response = request.response;
    response.statusCode = 206;
    response.headers.set('Content-Range', 'bytes 0-2/4');
    response.contentLength = 3;
    if (request.method == 'GET') response.write('abc');
    await response.close();
  });
  emby.listen((request) async {
    final response = request.response;
    final cdnUrl = 'https://127.0.0.1:${cdn.port}/real.mp4?sig=cdn-signed-url';
    if (request.uri.path == '/direct.mp4') {
      sameOriginAuthenticated = request.headers.value('X-Emby-Token') == token;
      response.statusCode = 206;
      response.contentLength = 3;
      response.headers.set('Content-Range', 'bytes 0-2/4');
      response.write('abc');
    } else {
      response.statusCode = 302;
      response.headers.set('Location', switch (request.uri.path) {
        '/chain.mp4' ||
        '/down.mp4' => 'https://127.0.0.1:${relay.port}${request.uri.path}',
        '/same.mp4' => '/direct.mp4',
        '/loop.mp4' => '/loop.mp4',
        '/http.mp4' => 'http://127.0.0.1:${cdn.port}/real.mp4',
        '/leak.mp4' => '$cdnUrl&api_key=$token',
        _ => cdnUrl,
      });
    }
    await response.close();
  });

  Future<void> probe(String path, int expected, {bool approve = true}) async {
    var approvalCount = 0;
    int? failure;
    final outbound = HttpClient(context: trust);
    final bridge = await HttpOverrides.runZoned(
      () => EmbyStream.open(
        Uri.parse('http://127.0.0.1:${emby.port}$path'),
        {
          'X-Emby-Token': token,
          'X-Emby-Authorization': 'fixture',
          'Authorization': 'Example fixture',
          'Cookie': 'fixture=1',
        },
        (status) => failure = status,
        approveExternalOrigin: (origin) async {
          approvalCount++;
          check(
            (origin.port == cdn.port || origin.port == relay.port) &&
                origin.path.isEmpty &&
                !origin.hasQuery,
            'approval only displays origin',
          );
          return approve;
        },
      ),
      createHttpClient: (_) => outbound,
    );
    try {
      for (var i = 0; i < (path == '/cdn.mp4' && approve ? 2 : 1); i++) {
        final method = i == 0 ? 'GET' : 'HEAD';
        final request = await localhost.openUrl(method, bridge.url);
        request.headers.set('Range', 'bytes=0-2');
        final response = await request.close().timeout(
          const Duration(seconds: 5),
        );
        check(
          response.statusCode == (expected == 0 ? 206 : 502),
          'status for $path',
        );
        check(
          failure == (expected == 0 ? null : expected),
          'failure for $path',
        );
        final body = await utf8.decoder.bind(response).join();
        if (expected == 0) {
          check(body == (method == 'GET' ? 'abc' : ''), 'body for $path');
          check(
            response.headers.value('Content-Range') == 'bytes 0-2/4',
            'range metadata',
          );
        }
      }
      check(
        approvalCount ==
            switch (path) {
              '/chain.mp4' => 2,
              '/cdn.mp4' || '/down.mp4' => 1,
              _ => 0,
            },
        'approval for $path',
      );
    } finally {
      await bridge.close();
    }
  }

  try {
    await probe('/same.mp4', 0);
    check(sameOriginAuthenticated, 'same origin Emby auth preserved');
    await probe('/cdn.mp4', 312, approve: false);
    await probe('/http.mp4', 311);
    await probe('/leak.mp4', 311);
    await probe('/loop.mp4', 310);
    check(cdnHits == 0, 'no connection before approval');
    await probe('/cdn.mp4', 0);
    check(cdnHits == 2, 'only approved GET and HEAD reached CDN');
    await probe('/chain.mp4', 0);
    await probe('/down.mp4', 311);
    check(cdnHits == 3, 'two approvals required before final hop');
    print(
      'PASS: same-origin 302 and approved HTTPS CDN, Range/HEAD, no credential forwarding, HTTP/loop/refusal rejected.',
    );
  } finally {
    localhost.close(force: true);
    await emby.close(force: true);
    await relay.close(force: true);
    await cdn.close(force: true);
  }
}
