import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:baka/playback/engine/webdav_playback_proxy.dart';
import 'package:baka/storage/webdav_diagnostics.dart';

Future<void> main() async {
  final fixtureDir = await Directory.systemTemp.createTemp(
    'baka-webdav-fixture-',
  );
  Future<void> generate(String name, String size, String duration) async {
    final result = await Process.run('ffmpeg', [
      '-hide_banner',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=$size:rate=24',
      '-t',
      duration,
      '-an',
      '-c:v',
      'libx264',
      '-preset',
      'ultrafast',
      '-threads',
      '2',
      '-g',
      '24',
      '-crf',
      '18',
      '-movflags',
      '+faststart',
      '-y',
      '${fixtureDir.path}/$name',
    ]);
    if (result.exitCode != 0)
      throw StateError('Synthetic fixture generation failed');
  }

  await generate('fixture.mp4', '1920x1080', '4');
  await generate('fixture-4k.mp4', '3840x2160', '2');
  final files = {
    '/dav/fixture.mp4': File('${fixtureDir.path}/fixture.mp4'),
    '/dav/fixture-4k.mp4': File('${fixtureDir.path}/fixture-4k.mp4'),
  };
  final seen = <String>[];
  var failNextFirstMovie = false;
  var failedRedirects = 0;
  var switchRequests = 0;
  final foreign = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var foreignRequests = 0;
  foreign.listen((req) async {
    foreignRequests++;
    req.response.statusCode = 403;
    await req.response.close();
  });
  Future<void> streamFixture(HttpRequest req, File f) async {
    final r = req.response;
    final total = await f.length();
    var first = 0, last = total - 1;
    final range = req.headers.value('range');
    if (range != null) {
      final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (m == null) {
        r.statusCode = 416;
        await r.close();
        return;
      }
      first = int.parse(m[1]!);
      last = m[2]!.isEmpty ? total - 1 : int.parse(m[2]!).clamp(0, total - 1);
      if (first >= total || last < first) {
        r.statusCode = 416;
        await r.close();
        return;
      }
      r.statusCode = 206;
      r.headers.set('content-range', 'bytes $first-$last/$total');
    }
    seen.add('${req.uri.path} ${range ?? "full"} -> ${r.statusCode}');
    r.headers.set('accept-ranges', 'bytes');
    r.headers.contentType = ContentType('video', 'mp4');
    r.contentLength = last - first + 1;
    if (req.method != 'HEAD') await r.addStream(f.openRead(first, last + 1));
    await r.close();
  }

  // Local CDN used only by this fixture, reached through a test transport
  // that maps the exact validated public-looking signed URL to loopback.
  final encodedUrl = Uri.parse(
    'https://cdn.example.net/%E5%BD%B1%E7%89%87%25.mp4?sig=token%2525abc',
  );
  final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var cdnRequests = 0;
  cdn.listen((req) async {
    if (req.headers.value('authorization') != null ||
        req.headers.value('cookie') != null) {
      req.response.statusCode = 403;
      await req.response.close();
      return;
    }
    cdnRequests++;
    await streamFixture(req, files['/dav/fixture-4k.mp4']!);
  });
  final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  origin.listen((req) async {
    final r = req.response;
    if (req.headers.value('authorization') != 'Basic Zml4dHVyZTpwYXNz') {
      r.statusCode = 401;
      await r.close();
      return;
    }
    if (req.uri.path == '/dav/redirect.mp4') {
      r.redirect(
        Uri.parse('http://127.0.0.1:${foreign.port}/should-not-reach'),
      );
      return;
    }
    if (req.uri.path == '/dav/encoded.mp4') {
      r.statusCode = 302;
      r.headers.set('location', encodedUrl.toString());
      await r.close();
      return;
    }
    var filePath = req.uri.path;
    if (filePath.startsWith('/switch/')) {
      switchRequests++;
      final name = filePath.substring('/switch/'.length);
      if (failNextFirstMovie && name == 'fixture.mp4') {
        failNextFirstMovie = false;
        r.statusCode = 302;
        r.headers.set('location', '/broken');
      } else {
        r.statusCode = 302;
        r.headers.set('location', '/dav/$name');
      }
      await r.close();
      return;
    }
    if (filePath == '/broken') {
      failedRedirects++;
      // A real HTTP transport disconnect before response headers.
      final socket = await r.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }
    final f = files[filePath];
    if (f == null) {
      r.statusCode = 404;
      await r.close();
      return;
    }
    await streamFixture(req, f);
  });
  final headers = {'Authorization': 'Basic Zml4dHVyZTpwYXNz'};
  try {
    for (final entry in files.entries) {
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('http://127.0.0.1:${origin.port}${entry.key}'),
        headers: headers,
        clientFactory: http.Client.new,
      );
      try {
        final seek = entry.key.contains('4k') ? '1.2' : '2.2';
        final sw = Stopwatch()..start();
        final result = await Process.run('ffmpeg', [
          '-hide_banner',
          '-loglevel',
          'error',
          '-ss',
          seek,
          '-i',
          proxy.url,
          '-frames:v',
          '1',
          '-f',
          'null',
          '-',
        ]);
        if (result.exitCode != 0)
          throw StateError('actual decoder failed ${result.exitCode}');
        if (proxy.rangeSupport != RangeSupport.partial)
          throw StateError('did not observe upstream 206');
        print(
          'actual synthetic video decode+seek succeeded ${entry.key} at ${seek}s in ${sw.elapsedMilliseconds}ms',
        );
      } finally {
        await proxy.close();
      }
    }
    // Reproduce movie A -> B -> A. The first CDN hop for the reopened A
    // disconnects; the authorised redirect is refreshed and decoding resumes.
    for (final name in ['fixture.mp4', 'fixture-4k.mp4', 'fixture.mp4']) {
      if (switchRequests > 0 && name == 'fixture.mp4')
        failNextFirstMovie = true;
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('http://127.0.0.1:${origin.port}/switch/$name'),
        headers: headers,
        clientFactory: http.Client.new,
      );
      try {
        final result = await Process.run('ffmpeg', [
          '-hide_banner',
          '-loglevel',
          'error',
          '-ss',
          '1.1',
          '-i',
          proxy.url,
          '-frames:v',
          '1',
          '-f',
          'null',
          '-',
        ]);
        if (result.exitCode != 0 || proxy.rangeSupport != RangeSupport.partial)
          throw StateError('switch playback failed ${result.exitCode}');
      } finally {
        await proxy.close();
      }
    }
    if (failedRedirects == 0)
      throw StateError('transport failure was not injected');
    if (!WebDavDiagnostics.mediaEntries.any(
      (line) => line.contains('complete') && line.contains('refreshes=1'),
    ))
      throw StateError('redirect refresh was not verified');
    print(
      'actual A/B/A synthetic decode and seek succeeded with transient redirect failure',
    );
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('http://127.0.0.1:${origin.port}/dav/redirect.mp4'),
      headers: headers,
      clientFactory: http.Client.new,
    );
    try {
      final response = await http.get(Uri.parse(proxy.url));
      if (response.statusCode != 403 || foreignRequests != 0)
        throw StateError('foreign redirect not blocked');
      print('cross-origin redirect blocked, foreignRequests=$foreignRequests');
    } finally {
      await proxy.close();
    }
    for (final download in [false, true]) {
      final encoded = await WebDavPlaybackProxy.start(
        Uri.parse('http://127.0.0.1:${origin.port}/dav/encoded.mp4'),
        headers: headers,
        download: download,
        clientFactory: () => _LocalCdnFixtureClient(encodedUrl, cdn.port),
      );
      try {
        if (download) {
          final response = await http.get(Uri.parse(encoded.url));
          final expected = await files['/dav/fixture-4k.mp4']!.readAsBytes();
          if (response.statusCode != 200 ||
              response.bodyBytes.length != expected.length) {
            throw StateError('encoded CDN download failed');
          }
          for (var i = 0; i < expected.length; i++) {
            if (expected[i] != response.bodyBytes[i])
              throw StateError('download bytes changed');
          }
          print(
            'encoded CDN download exact-byte match: ${expected.length} bytes',
          );
        } else {
          final decoded = await Process.run('ffmpeg', [
            '-hide_banner',
            '-loglevel',
            'error',
            '-ss',
            '1.2',
            '-i',
            encoded.url,
            '-frames:v',
            '1',
            '-f',
            'null',
            '-',
          ]);
          if (decoded.exitCode != 0 ||
              encoded.rangeSupport != RangeSupport.partial) {
            throw StateError('encoded CDN actual decode failed');
          }
          print(
            'encoded Chinese/percent CDN actual 4K decode and seek succeeded',
          );
        }
      } finally {
        await encoded.close();
      }
    }
    if (cdnRequests < 2) throw StateError('CDN fixture was never reached');
    print(seen.join('\n'));
  } finally {
    await origin.close(force: true);
    await foreign.close(force: true);
    await cdn.close(force: true);
    await fixtureDir.delete(recursive: true);
  }
}

class _LocalCdnFixtureClient extends http.BaseClient {
  _LocalCdnFixtureClient(this.signedUri, this.port);
  final Uri signedUri;
  final int port;
  final http.Client _inner = http.Client();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.host != signedUri.host) return _inner.send(request);
    if (request.url.toString() != signedUri.toString() ||
        request.headers.containsKey('authorization') ||
        request.headers.containsKey('cookie')) {
      throw StateError('signed URI changed or private header leaked');
    }
    // Only fixtures map an external-looking URI to the local byte server.
    final forwarded =
        http.Request(
            request.method,
            Uri.parse('http://127.0.0.1:$port/fixture-4k.mp4'),
          )
          ..followRedirects = false
          ..headers.addAll(request.headers);
    return _inner.send(forwarded);
  }

  @override
  void close() => _inner.close();
}
