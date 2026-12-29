import 'dart:convert';
import 'dart:io';

import 'package:baka/emby/emby_client.dart';

void check(bool ok, String test) {
  if (!ok) throw StateError(test);
}

Future<void> main() async {
  final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  const token = 'test-secret';
  var wrongRedirect = 0;
  var subtitleRequests = 0;
  origin.listen((r) async {
    try {
      final path = r.uri.path;
      final response = r.response;
      if (path == '/emby/Users/AuthenticateByName') {
        final req = jsonDecode(await utf8.decoder.bind(r).join()) as Map;
        check(
          req['Pw'] == 'secret' && req['Username'] == 'fixture',
          'login body',
        );
        response.write(
          jsonEncode({
            'User': {'Id': 'uid', 'Name': 'fixture'},
            'AccessToken': token,
          }),
        );
        return;
      }
      if (path == '/leak') {
        wrongRedirect++;
        response.statusCode = 500;
        return;
      }
      check(r.headers.value('X-Emby-Token') == token, 'token header');
      if (path == '/emby/Users/uid/Views') {
        response.write(
          jsonEncode({
            'Items': [
              {'Id': 'library', 'Name': 'TV', 'Type': 'CollectionFolder'},
            ],
          }),
        );
      } else if (path == '/emby/Users/uid/Items' &&
          r.uri.queryParameters['SearchTerm'] == '中文 A&B') {
        check(
          r.uri.queryParameters['Recursive'] == 'true',
          'search recursively',
        );
        check(
          r.uri.queryParameters['IncludeItemTypes'] == 'Movie,Series',
          'search uses media types',
        );
        response.write(
          jsonEncode({
            'Items': [
              {'Id': 'search', 'Name': '中文 A&B', 'Type': 'Series'},
            ],
          }),
        );
      } else if (path == '/emby/Users/uid/Items' &&
          r.uri.queryParameters['Recursive'] == 'true') {
        check(
          r.uri.queryParameters['IncludeItemTypes'] == 'Movie,Series',
          'home catalog types',
        );
        check(
          r.uri.queryParameters['StartIndex'] == '50',
          'home catalog pagination',
        );
        response.write(
          jsonEncode({
            'Items': [
              {'Id': 'movie', 'Name': 'On home', 'Type': 'Movie'},
            ],
          }),
        );
      } else if (path == '/emby/Users/uid/Items' &&
          r.uri.queryParameters['ParentId'] == 'library') {
        response.write(
          jsonEncode({
            'Items': [
              {'Id': 'episode', 'Name': 'test', 'Type': 'Episode'},
            ],
          }),
        );
      } else if (path == '/emby/Items/episode/PlaybackInfo') {
        final request = jsonDecode(await utf8.decoder.bind(r).join()) as Map;
        check(
          request['EnableDirectPlay'] == true &&
              request['EnableTranscoding'] == false,
          'no transcoding',
        );
        response.write(
          jsonEncode({
            'MediaSources': [
              {
                'Id': 'media',
                'Container': 'mp4',
                'SupportsDirectPlay': true,
                'MediaStreams': [
                  {
                    'Type': 'Subtitle',
                    'Index': 3,
                    'IsExternal': true,
                    'IsTextSubtitleStream': true,
                    'DisplayTitle': '简体中文',
                  },
                  {
                    'Type': 'Subtitle',
                    'Index': 7,
                    'IsExternal': true,
                    'IsTextSubtitleStream': true,
                    'DisplayTitle': '登录页测试',
                  },
                  {
                    'Type': 'Subtitle',
                    'Index': 4,
                    'IsExternal': true,
                    'IsTextSubtitleStream': true,
                    'DisplayTitle': '跳转测试',
                  },
                  {
                    'Type': 'Subtitle',
                    'Index': 5,
                    'IsExternal': false,
                    'IsTextSubtitleStream': true,
                    'DisplayTitle': '内置',
                  },
                  {
                    'Type': 'Subtitle',
                    'Index': 6,
                    'IsExternal': true,
                    'IsTextSubtitleStream': false,
                    'DisplayTitle': 'PGS',
                  },
                ],
              },
            ],
          }),
        );
      } else if (path == '/emby/Videos/episode/media/Subtitles/3/Stream.srt') {
        subtitleRequests++;
        response.headers.contentType = ContentType.text;
        response.add(utf8.encode('1\n00:00:00,100 --> 00:00:02,000\n中文测试\n'));
      } else if (path == '/emby/Videos/episode/media/Subtitles/7/Stream.srt') {
        subtitleRequests++;
        response.headers.contentType = ContentType.html;
        response.write(
          '<html><form>Login</form>00:00:00,100 --> 00:00:02,000</html>',
        );
      } else if (path == '/emby/Videos/episode/media/Subtitles/4/Stream.srt') {
        subtitleRequests++;
        response.statusCode = 302;
        response.headers.set('Location', '/leak');
      } else if (path == '/emby/Videos/episode/stream.mp4') {
        check(
          r.uri.queryParameters['Static'] == 'true' &&
              r.uri.queryParameters['MediaSourceId'] == 'media',
          'direct address',
        );
        if (r.headers.value('Range') == 'bytes=0-2') {
          response.statusCode = 206;
          response.headers.set('Content-Range', 'bytes 0-2/4');
          response.contentLength = 3;
          response.write('abc');
        } else {
          response.contentLength = 4;
          if (r.method != 'HEAD') response.write('abcd');
        }
      } else if (path == '/redirect.mp4') {
        response.statusCode = 302;
        response.headers.set(
          'Location',
          'http://localhost:${r.requestedUri.port}/leak',
        );
      } else {
        response.statusCode = 404;
      }
    } finally {
      await r.response.close();
    }
  });
  final base = Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: origin.port,
    path: '/emby',
  );
  final client = EmbyClient(base, 'test-device');
  final local = HttpClient();
  EmbyStream? stream;
  EmbyStream? redirect;
  try {
    check(
      EmbyClient.parseServer('https://example.test/emby').path == '/emby',
      'valid HTTPS',
    );
    for (final invalid in [
      'http://example.test',
      'https://x:y@example.test',
      'https://example.test/?token=x',
    ]) {
      try {
        EmbyClient.parseServer(invalid);
        throw StateError('invalid URL accepted');
      } on EmbyError {
        // This input must be rejected.
      }
    }
    final account = await client.login('fixture', 'secret');
    final serialized = EmbyAccount(
      client.server.replace(scheme: 'https'),
      account.user,
      account.name,
      account.token,
      account.device,
    ).toJson();
    check(
      EmbyAccount.fromJson(jsonDecode(jsonEncode(serialized)) as Map).token ==
          token,
      'account round trip',
    );
    final libraries = await client.library(account);
    final home = await client.homeCatalog(account, start: 50);
    check(home.single.title == 'On home', 'direct home catalog');
    final matches = await client.homeCatalog(account, searchTerm: '中文 A&B');
    check(matches.single.title == '中文 A&B', 'full-library search and encoding');
    check(libraries.single.folder, 'library folder');
    final item = (await client.library(
      account,
      parent: libraries.single.id,
    )).single;
    check(!item.folder, 'episode playable');
    final playback = await client.directWithSubtitles(account, item);
    final direct = playback.url;
    check(playback.subtitles.length == 3, 'only external text tracks');
    check(subtitleRequests == 0, 'subtitle download is lazy');
    final zh = playback.subtitles.first;
    check(zh.label == '简体中文' && zh.index == 3, 'language label and Emby index');
    check(utf8.decode(await zh.load()).contains('中文测试'), 'srt bytes');
    try {
      await playback.subtitles[1].load();
      throw StateError('HTML login response accepted as subtitles');
    } on EmbyError {
      // This input must be rejected.
    }
    try {
      await playback.subtitles.last.load();
      throw StateError('unsafe subtitle redirect accepted');
    } on EmbyError {
      // This input must be rejected.
    }
    check(
      subtitleRequests == 3 && wrongRedirect == 0,
      'subtitle redirect refused',
    );
    stream = await EmbyStream.open(
      direct,
      client.headers(account),
      (_) => throw StateError('stream failed'),
    );
    check(!stream.url.toString().contains(token), 'token not exposed');
    final request = await local.getUrl(stream.url);
    request.headers.set('Range', 'bytes=0-2');
    final bytes = await request.close();
    check(
      bytes.statusCode == 206 &&
          bytes.headers.value('Content-Range') == 'bytes 0-2/4',
      'range metadata',
    );
    check(await utf8.decoder.bind(bytes).join() == 'abc', 'range data');
    final head = await (await local.headUrl(stream.url)).close();
    check(head.contentLength == 4, 'HEAD');
    await head.drain<void>();
    final unknown = await (await local.getUrl(
      stream.url.replace(path: '/other'),
    )).close();
    check(unknown.statusCode == 404, 'arbitrary loopback path refused');
    await unknown.drain<void>();
    var failure = 0;
    redirect = await EmbyStream.open(
      base.replace(path: '/redirect.mp4'),
      client.headers(account),
      (code) => failure = code,
    );
    final bad = await (await local.getUrl(redirect.url)).close();
    check(
      bad.statusCode == 502 &&
          bad.headers.value('Location') == null &&
          failure == 311 &&
          wrongRedirect == 0,
      'credentials never forwarded on redirects',
    );
    await bad.drain<void>();
    print(
      'PASS: login, library, direct playback, Range, HEAD, token isolation, SRT, HTML refusal and redirects.',
    );
  } finally {
    local.close(force: true);
    client.close();
    await stream?.close();
    await redirect?.close();
    await origin.close(force: true);
  }
}
