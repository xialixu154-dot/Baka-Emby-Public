import 'dart:async';
import 'dart:io';

import 'package:baka/emby/emby_client.dart';
import 'package:flutter_test/flutter_test.dart';

class _Headers extends Fake implements HttpHeaders {
  final values = <String, List<String>>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = [value.toString()];
  }

  @override
  List<String>? operator [](String name) => values[name.toLowerCase()];
  @override
  String? value(String name) => this[name]?.single;
  @override
  ContentType? get contentType => value('content-type') == null
      ? null
      : ContentType.parse(value('content-type')!);
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(
    this.statusCode, {
    String? location,
    String type = 'video/mp4',
    this.contentLength = 3,
  }) {
    headers.set('content-type', type);
    if (location != null) headers.set('location', location);
  }
  @override
  final int statusCode, contentLength;
  @override
  final headers = _Headers();
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value([1, 2, 3]).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.response);
  final _Response response;
  @override
  final headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async {
    expect(followRedirects, isFalse);
    return response;
  }
}

class _Client extends Fake implements HttpClient {
  _Client(this.responses);
  final List<_Response> responses;
  final urls = <Uri>[];
  final requests = <_Request>[];
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    urls.add(url);
    final request = _Request(responses[requests.length]);
    requests.add(request);
    return request;
  }
}

void main() {
  final origin = Uri.parse('https://emby.example.test:443/media');
  final account = EmbyAccount(
    origin,
    'u',
    'test',
    'fixture-token-913',
    'device',
  );
  final emby = EmbyClient(origin, account.device);
  tearDownAll(emby.close);
  test(
    '302 same-origin keeps auth, approved external CDN strips auth permanently',
    () async {
      final http = _Client([
        _Response(302, location: '/next'),
        _Response(
          307,
          location: 'https://cdn.example.test/video?signature=xyz',
        ),
        _Response(308, location: '/asset'),
        _Response(302, location: 'https://emby.example.test/final'),
        _Response(200),
      ]);
      final asked = <Uri>[];
      final result = await emby.downloadResponse(
        http,
        account,
        '123',
        approveExternalOrigin: (uri) async {
          asked.add(uri);
          return true;
        },
      );
      expect(await result.expand((x) => x).toList(), [1, 2, 3]);
      expect(http.urls.first.path, '/media/Items/123/Download');
      expect(asked, [Uri.parse('https://cdn.example.test')]);
      for (var i = 0; i < http.requests.length; i++) {
        final h = http.requests[i].headers;
        expect(h.value('x-emby-token'), i < 2 ? account.token : null);
        expect(h.value('authorization') != null, i < 2);
        if (i < 2)
          expect(
            h.value('authorization'),
            contains('Token="${account.token}"'),
          );
        expect(h.value('accept-encoding'), 'identity');
      }
    },
  );
  test('unknown CDN may not be contacted before user approves', () async {
    final http = _Client([
      _Response(302, location: 'https://cdn.example.test/a?secret=signed'),
    ]);
    try {
      await emby.downloadResponse(http, account, '123');
      fail('unexpected download');
    } on EmbyError catch (e) {
      expect(
        pendingDownloadOrigin(e.message),
        Uri.parse('https://cdn.example.test'),
      );
      expect(e.message, isNot(contains('signed')));
    }
    expect(http.requests.length, 1);
  });
  test(
    'reject non-HTTPS, URL userinfo, token leak, loops and denied accounts',
    () async {
      for (final location in [
        'http://cdn.example.test/media',
        'https://user@cdn.example.test/media',
        'https://cdn.example.test/a?api_key=fixture-token-913',
        'https://cdn.example.test/a?api_key=fixture%252Dtoken%252D913',
        emby.endpoint(['Items', '123', 'Download']).toString(),
      ]) {
        final http = _Client([_Response(302, location: location)]);
        await expectLater(
          emby.downloadResponse(
            http,
            account,
            '123',
            approveExternalOrigin: (_) async => true,
          ),
          throwsA(isA<EmbyError>()),
        );
        expect(http.requests.length, 1);
      }
      for (final response in [
        _Response(401),
        _Response(403),
        _Response(206),
        _Response(200, type: 'text/html'),
        _Response(200, type: 'application/json'),
        _Response(200, contentLength: 0),
      ]) {
        final http = _Client([response]);
        await expectLater(
          emby.downloadResponse(http, account, '123'),
          throwsA(isA<EmbyError>()),
        );
        expect(http.requests.length, 1);
      }
    },
  );
  test('Emby range validates exact representation and never restarts on ignored or changed range', () async {
    const etag = '"fixture-strong"';
    final good = _Response(206, contentLength: 3)
      ..headers.set('content-range', 'bytes 2-4/5')
      ..headers.set('etag', etag);
    final ok = _Client([good]);
    final response = await emby.downloadResponse(
      ok,
      account,
      '123',
      resumeAt: 2,
      validator: etag,
    );
    expect(response.statusCode, 206);
    expect(await response.expand((x) => x).toList(), [1, 2, 3]);
    expect(ok.requests.single.headers.value('range'), 'bytes=2-');
    expect(ok.requests.single.headers.value('if-range'), etag);
    for (final bad in [
      _Response(200, contentLength: 5),
      _Response(416),
      _Response(206, contentLength: 3)
        ..headers.set('content-range', 'bytes 2-4/5')
        ..headers.set('etag', '"different"'),
      _Response(206, contentLength: 3)
        ..headers.set('content-range', 'bytes 3-5/6')
        ..headers.set('etag', etag),
    ]) {
      final http = _Client([bad]);
      await expectLater(
        emby.downloadResponse(
          http,
          account,
          '123',
          resumeAt: 2,
          validator: etag,
        ),
        throwsA(
          isA<EmbyError>().having(
            (e) => e.message,
            'message',
            startsWith(downloadRestartRequiredPrefix),
          ),
        ),
      );
      expect(http.requests.length, 1);
      expect(http.requests.single.headers.value('range'), 'bytes=2-');
    }
  });
}
