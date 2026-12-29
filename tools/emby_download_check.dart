import 'dart:io';
import 'package:baka/emby/emby_client.dart';

Future<void> main() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final base = Uri.parse('http://127.0.0.1:${server.port}');
  final a = EmbyAccount(base, '1', 'fixture', 'fixture-token', 'device');
  final client = EmbyClient(base, a.device);
  final http = HttpClient();
  var seen = 0;
  server.listen((r) async {
    if (r.uri.path == '/redirected') {
      if (r.headers.value('X-Emby-Token') != 'fixture-token') throw StateError('same origin auth missing');
      seen++;
      r.response.headers.contentType = ContentType.binary;
      r.response.contentLength = 3;
      r.response.add([1, 2, 3]);
      await r.response.close();
      return;
    }
    if (r.headers.value('X-Emby-Token') != 'fixture-token' ||
        r.uri.pathSegments.last != 'Download')
      throw StateError('bad auth or path');
    seen++;
    final code = int.parse(r.uri.pathSegments[1]);
    r.response.statusCode = code == 201 ? 200 : code;
    if (code == 302) r.response.headers.set('Location', '/redirected');
    r.response.headers.contentType = code == 201
        ? ContentType.html
        : ContentType.binary;
    r.response.contentLength = 3;
    r.response.add([1, 2, 3]);
    await r.response.close();
  });
  try {
    for (final code in [401, 403, 302, 201, 200]) {
      try {
        final r = await client.downloadResponse(http, a, '$code');
        if ((code != 200 && code != 302) || (await r.expand((b) => b).length) != 3)
          throw StateError('unexpected response');
      } on EmbyError catch (e) {
        if (code == 200 || code == 302 || code == 403 && !e.message.contains('权限')) rethrow;
      }
    }
    if (seen != 6) throw StateError('redirect');
    print(
      'PASS authenticated Download, 401, 403, same-origin redirect followed, HTML denied',
    );
  } finally {
    http.close(force: true);
    client.close();
    await server.close(force: true);
  }
}
