import 'dart:async';
import 'dart:io';

import 'package:baka/playback/engine/webdav_playback_proxy.dart';
import 'package:baka/storage/webdav_diagnostics.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('real loopback streaming passes Range, HEAD, and same-origin auth without leaking local token', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requestCount = 0;
    final bytes = List<int>.generate(128, (i) => i);
    server.listen((r) async {
      requestCount++;
      expect(r.headers.value('authorization'), 'Basic dGVzdA==');
      if (r.uri.path == '/redirect') {
        r.response.statusCode = 302;
        r.response.headers.set('location', '/video');
        await r.response.close();
        return;
      }
      expect(r.uri.path, '/video');
      r.response.headers.set('accept-ranges', 'bytes');
      if (r.method == 'HEAD') {
        r.response.contentLength = bytes.length;
      } else if (r.headers.value('range') == 'bytes=16-31') {
        r.response.statusCode = 206;
        r.response.headers.set('content-range', 'bytes 16-31/128');
        r.response.contentLength = 16;
        r.response.add(bytes.sublist(16, 32));
      } else {
        r.response.contentLength = bytes.length;
        r.response.add(bytes);
      }
      await r.response.close();
    });
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('http://127.0.0.1:' + server.port.toString() + '/redirect'),
      headers: {'Authorization': 'Basic dGVzdA=='},
      clientFactory: http.Client.new,
    );
    addTearDown(proxy.close);
    final address = Uri.parse(proxy.url);
    final head = await http.head(address);
    expect(head.statusCode, 200);
    expect(head.headers['content-length'], '128');
    final range = await http.get(address, headers: {'Range': 'bytes=16-31'});
    expect(range.statusCode, 206);
    expect(range.bodyBytes, bytes.sublist(16, 32));
    expect(range.headers['content-range'], 'bytes 16-31/128');
    expect(proxy.rangeSupport, RangeSupport.partial);
    expect((await http.get(address.replace(path: '/unknown'))).statusCode, 404);
    expect((await http.post(address)).statusCode, 405);
    expect(
      (await http.get(address, headers: {'Range': 'bytes=0-1,4-6'})).statusCode,
      416,
    );
    expect(requestCount, 4);
  });

  test(
    'cross-origin redirect is refused before auth or any request reaches it',
    () async {
      final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final source = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => target.close(force: true));
      addTearDown(() => source.close(force: true));
      var requests = 0;
      target.listen((r) async {
        requests++;
        await r.response.close();
      });
      source.listen((r) async {
        r.response.statusCode = 302;
        r.response.headers.set(
          'location',
          'http://127.0.0.1:' + target.port.toString() + '/foreign',
        );
        await r.response.close();
      });
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('http://127.0.0.1:' + source.port.toString() + '/media'),
        headers: {'Authorization': 'Basic dGVzdA=='},
        clientFactory: http.Client.new,
      );
      addTearDown(proxy.close);
      final result = await http.get(Uri.parse(proxy.url));
      expect(result.statusCode, 403);
      expect(proxy.upstreamStatus, 403);
      expect(proxy.retryable, isFalse);
      expect(requests, 0);
    },
  );

  test(
    'ignoring Range is reported truthfully and original bytes remain intact',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) async {
        r.response.contentLength = 3;
        r.response.add([1, 2, 3]);
        await r.response.close();
      });
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('http://127.0.0.1:' + server.port.toString() + '/file'),
        clientFactory: http.Client.new,
      );
      addTearDown(proxy.close);
      final result = await http.get(
        Uri.parse(proxy.url),
        headers: {'Range': 'bytes=2-'},
      );
      expect(result.statusCode, 200);
      expect(result.bodyBytes, [1, 2, 3]);
      expect(proxy.rangeSupport, RangeSupport.ignored);
    },
  );
  test('server-provided HTTPS redirect drops every user header; no reattachment on a return hop', () async {
    final calls = <http.Request>[];
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('https://dav.example.org/video'),
      headers: {
        'Authorization': 'Basic Zml4dHVyZS11c2VyOnNlY3JldDcxOQ==',
        'Cookie': 'session=local-secret',
        'X-Custom': 'private',
        'Referer': 'https://private.example.org',
      },
      clientFactory: () => MockClient((r) async {
        calls.add(r);
        if (r.url.path == '/video') {
          return http.Response(
            '',
            302,
            headers: {
              'location': 'https://cdn.example.net/signed?sig=cdn-signature',
            },
          );
        }
        if (r.url.host == 'cdn.example.net') {
          expect(r.url.query, 'sig=cdn-signature');
          return http.Response(
            '',
            302,
            headers: {'location': 'https://dav.example.org/return'},
          );
        }
        return http.Response.bytes(
          [4, 5],
          206,
          headers: {'content-range': 'bytes 4-5/10', 'content-length': '2'},
        );
      }),
    );
    addTearDown(proxy.close);
    final result = await http.get(
      Uri.parse(proxy.url),
      headers: {'Range': 'bytes=4-5'},
    );
    expect(result.statusCode, 206);
    expect(result.bodyBytes, [4, 5]);
    expect(calls.length, 3);
    expect(
      calls.first.headers.keys.map((k) => k.toLowerCase()),
      contains('authorization'),
    );
    for (final redirected in calls.skip(1)) {
      expect(redirected.headers.keys.map((k) => k.toLowerCase()).toSet(), {
        'accept-encoding',
        'range',
      });
      expect(redirected.headers['range'], 'bytes=4-5');
    }
    expect(proxy.rangeSupport, RangeSupport.partial);
  });

  test('blocks private IP literals, unsafe ports and original credential in a redirect URL', () async {
    for (final location in [
      'https://127.0.0.1/file',
      'https://localhost./file',
      'https://127.1/file',
      'https://other.example.org:1234/file',
      'https://other.example.org/?secret=secret719',
      'http://other.example.org/file',
    ]) {
      var count = 0;
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('https://dav.example.org/video'),
        headers: {'Authorization': 'Basic Zml4dHVyZS11c2VyOnNlY3JldDcxOQ=='},
        clientFactory: () => MockClient((r) async {
          count++;
          return http.Response('', 302, headers: {'location': location});
        }),
      );
      try {
        final answer = await http.get(Uri.parse(proxy.url));
        expect(answer.statusCode, 403, reason: location);
        expect(count, 1);
        expect(proxy.redirectRefused, isTrue);
      } finally {
        await proxy.close();
      }
    }
  });

  test(
    'malformed partial is rejected rather than fabricating seek support',
    () async {
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('https://dav.example.org/video'),
        clientFactory: () => MockClient(
          (r) async => http.Response.bytes(
            [4, 5],
            206,
            headers: {'content-range': 'bytes 1-2/10', 'content-length': '2'},
          ),
        ),
      );
      addTearDown(proxy.close);
      final answer = await http.get(
        Uri.parse(proxy.url),
        headers: {'Range': 'bytes=4-5'},
      );
      expect(answer.statusCode, 502);
      expect(proxy.rangeSupport, RangeSupport.unknown);
    },
  );
  test(
    'media diagnostics classify real server refusal without secrets',
    () async {
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('https://dav.example.org/secret-title?token=private-token'),
        headers: {'Authorization': 'Basic c2VjcmV0OnBhc3M='},
        clientFactory: () =>
            MockClient((_) async => http.Response('private body', 503)),
      );
      addTearDown(proxy.close);
      final answer = await http.get(
        Uri.parse(proxy.url),
        headers: {'Range': 'bytes=0-'},
      );
      expect(answer.statusCode, 503);
      expect(proxy.retryable, isTrue);
      expect(answer.body, isEmpty);
      final record = WebDavDiagnostics.mediaEntries.last;
      expect(record, contains('playback GET range HTTPS HTTP 503 httpError'));
      expect(record, isNot(contains('secret-title')));
      expect(record, isNot(contains('private-token')));
      expect(record, isNot(contains('private body')));
    },
  );

  test('HTML error page returned as 200 is not a playable file or retryable network failure', () async {
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('https://dav.example.org/file'),
      clientFactory: () => MockClient(
        (_) async => http.Response(
          '<html>login</html>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        ),
      ),
    );
    addTearDown(proxy.close);
    final answer = await http.get(Uri.parse(proxy.url));
    expect(answer.statusCode, 502);
    expect(answer.body, isEmpty);
    expect(proxy.invalidMediaResponse, isTrue);
    expect(proxy.retryable, isFalse);
    expect(
      WebDavDiagnostics.mediaEntries.last,
      contains('HTTP 200 invalidResponse'),
    );
  });

  test('upstream stream failure remains retryable', () async {
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('https://dav.example.org/file'),
      clientFactory: () => MockClient.streaming(
        (_, __) async => http.StreamedResponse(
          (() async* {
            yield [1, 2];
            await Future<void>.delayed(const Duration(milliseconds: 20));
            throw const SocketException('private socket error');
          })(),
          200,
        ),
      ),
    );
    addTearDown(proxy.close);
    try {
      await http.get(Uri.parse(proxy.url));
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(proxy.retryable, isTrue);
    expect(WebDavDiagnostics.mediaEntries.last, contains('networkError'));
    expect(
      WebDavDiagnostics.mediaEntries.last,
      isNot(contains('private socket error')),
    );
  });

  test(
    'local client cancellation does not classify as upstream network failure',
    () async {
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('https://dav.example.org/file'),
        clientFactory: () => MockClient.streaming(
          (_, __) async => http.StreamedResponse(
            (() async* {
              for (var i = 0; i < 64; i++) {
                yield List<int>.filled(256 * 1024, i);
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
            })(),
            200,
          ),
        ),
      );
      addTearDown(proxy.close);
      final before = WebDavDiagnostics.mediaEntries.last;
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final response = await (await client.getUrl(Uri.parse(proxy.url)))
          .close();
      await response.first;
      client.close(force: true);
      for (
        var i = 0;
        i < 100 &&
            (WebDavDiagnostics.mediaEntries.last == before ||
                !WebDavDiagnostics.mediaEntries.last.contains(
                  'playback GET full',
                ));
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(WebDavDiagnostics.mediaEntries.last, isNot(before));
      expect(
        WebDavDiagnostics.mediaEntries.last,
        contains('playback GET full'),
      );
      expect(proxy.retryable, isFalse);
      expect(
        WebDavDiagnostics.mediaEntries.last,
        isNot(contains('networkError')),
      );
    },
  );
  test(
    'redirect hop uses a fresh client even after redirect body cancellation',
    () async {
      var clients = 0;
      final seen = <http.Request>[];
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('http://dav.example.org/file'),
        headers: {'Authorization': 'Basic Zml4dHVyZTpwYXNz'},
        clientFactory: () {
          clients++;
          var used = false;
          return MockClient((request) async {
            if (used) throw const SocketException('connection reset');
            used = true;
            seen.add(request);
            if (request.url.host == 'dav.example.org') {
              return http.Response(
                'redirect',
                302,
                headers: {'location': 'https://cdn.example.net/file?sign=test'},
              );
            }
            expect(
              request.headers.keys.map((k) => k.toLowerCase()),
              isNot(contains('authorization')),
            );
            return http.Response.bytes(
              [3, 4],
              206,
              headers: {'content-range': 'bytes 2-3/4', 'content-length': '2'},
            );
          });
        },
      );
      addTearDown(proxy.close);
      final result = await http.get(
        Uri.parse(proxy.url),
        headers: {'range': 'bytes=2-'},
      );
      expect(result.statusCode, 206);
      expect(result.bodyBytes, [3, 4]);
      expect(clients, 2);
      expect(seen.length, 2);
    },
  );

  test('fast target failure refreshes the authorised origin once and never leaks credentials', () async {
    var originCalls = 0;
    final targets = <String>[];
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('http://dav.example.org/file'),
      headers: {'Authorization': 'Basic Zml4dHVyZTpwYXNz'},
      clientFactory: () => MockClient((request) async {
        if (request.url.host == 'dav.example.org') {
          originCalls++;
          expect(
            request.headers.keys.map((k) => k.toLowerCase()),
            contains('authorization'),
          );
          return http.Response(
            '',
            302,
            headers: {
              'location': 'https://cdn.example.net/file?sign=$originCalls',
            },
          );
        }
        expect(
          request.headers.keys.map((k) => k.toLowerCase()),
          isNot(contains('authorization')),
        );
        targets.add(request.url.query);
        if (targets.length == 1)
          throw const SocketException(
            'Connection reset by peer',
            osError: OSError('reset', 104),
          );
        return http.Response.bytes(
          [7, 8],
          206,
          headers: {'content-range': 'bytes 6-7/8', 'content-length': '2'},
        );
      }),
    );
    addTearDown(proxy.close);
    final result = await http.get(
      Uri.parse(proxy.url),
      headers: {'range': 'bytes=6-'},
    );
    expect(result.statusCode, 206);
    expect(result.bodyBytes, [7, 8]);
    expect(originCalls, 2);
    expect(targets, ['sign=1', 'sign=2']);
    expect(proxy.retryable, isFalse);
    expect(WebDavDiagnostics.mediaEntries.last, contains('refreshes=1'));
    expect(
      WebDavDiagnostics.mediaEntries.join('\n'),
      isNot(contains('sign=1')),
    );
  });

  test(
    'second fast target failure is bounded and records DNS without a hostname',
    () async {
      var origins = 0;
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('http://dav.example.org/file'),
        clientFactory: () => MockClient((req) async {
          if (req.url.host == 'dav.example.org') {
            origins++;
            return http.Response(
              '',
              302,
              headers: {
                'location': 'https://cdn.example.net/file?sign=private',
              },
            );
          }
          throw const SocketException(
            'Failed host lookup: private.example.net',
            osError: OSError('not known', -2),
          );
        }),
      );
      addTearDown(proxy.close);
      final result = await http.get(Uri.parse(proxy.url));
      expect(result.statusCode, 502);
      expect(origins, 2);
      expect(proxy.retryable, isTrue);
      final last = WebDavDiagnostics.mediaEntries.last;
      expect(last, contains('fault=dns'));
      expect(last, contains('errno=-2'));
      expect(last, contains('target=redirectExternalHttps'));
      expect(last, isNot(contains('private.example.net')));
    },
  );

  test('TLS error is not retried or bypassed', () async {
    var origins = 0;
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('https://dav.example.org/file'),
      clientFactory: () => MockClient((req) async {
        if (req.url.host == 'dav.example.org') {
          origins++;
          return http.Response(
            '',
            302,
            headers: {'location': 'https://cdn.example.net/file'},
          );
        }
        throw const HandshakeException('private certificate details');
      }),
    );
    addTearDown(proxy.close);
    final result = await http.get(Uri.parse(proxy.url));
    expect(result.statusCode, 502);
    expect(origins, 1);
    expect(proxy.retryable, isFalse);
    expect(WebDavDiagnostics.mediaEntries.last, contains('fault=tls'));
    expect(
      WebDavDiagnostics.mediaEntries.last,
      isNot(contains('private certificate details')),
    );
  });
  test('redirect body cancellation failure does not prevent following its Location', () async {
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('https://dav.example.org/file'),
      clientFactory: () => MockClient.streaming((req, _) async {
        if (req.url.host == 'dav.example.org') {
          final c = StreamController<List<int>>(
            onCancel: () async {
              throw const SocketException('redirect body reset');
            },
          );
          return http.StreamedResponse(
            c.stream,
            302,
            headers: {'location': 'https://cdn.example.net/file'},
          );
        }
        return http.StreamedResponse(
          Stream.value([3, 4]),
          206,
          headers: {'content-range': 'bytes 2-3/4', 'content-length': '2'},
        );
      }),
    );
    addTearDown(proxy.close);
    final result = await http.get(
      Uri.parse(proxy.url),
      headers: {'Range': 'bytes=2-'},
    );
    expect(result.statusCode, 206);
    expect(result.bodyBytes, [3, 4]);
    expect(proxy.retryable, isFalse);
  });
  test('valid CDN redirect parser failure refreshes signed URL via independent transport', () async {
    var origin = 0;
    var ordinaryExternal = 0;
    var alternative = 0;
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('http://dav.example.org/file'),
      headers: {
        'Authorization': 'Basic Zml4dHVyZTpwYXNz',
        'Cookie': 'secret-cookie',
      },
      clientFactory: () => MockClient((request) async {
        if (request.url.host == 'dav.example.org') {
          origin++;
          expect(request.headers['authorization'], isNotNull);
          return http.Response(
            '',
            302,
            headers: {'location': 'https://cdn.example.net/file?sign=$origin'},
          );
        }
        ordinaryExternal++;
        throw const FormatException('private remote response details');
      }),
      fallbackClientFactory: (target) => MockClient((request) async {
        alternative++;
        expect(target, request.url);
        expect(request.headers.keys.map((key) => key.toLowerCase()).toSet(), {
          'accept-encoding',
          'range',
        });
        expect(request.followRedirects, isFalse);
        expect(request.url.query, 'sign=$origin');
        final from = int.parse(
          request.headers['range']!.substring(6).split('-').first,
        );
        return http.Response.bytes(
          [from, from + 1],
          206,
          headers: {
            'content-range': 'bytes $from-${from + 1}/10',
            'content-length': '2',
          },
        );
      }),
    );
    addTearDown(proxy.close);
    final first = await http.get(
      Uri.parse(proxy.url),
      headers: {'range': 'bytes=0-1'},
    );
    expect(first.bodyBytes, [0, 1]);
    expect(first.statusCode, 206);
    expect(origin, 2);
    expect(ordinaryExternal, 1);
    expect(alternative, 1);
    expect(WebDavDiagnostics.mediaEntries.last, contains('transport=native'));
    expect(WebDavDiagnostics.mediaEntries.last, contains('refreshes=1'));
    expect(
      WebDavDiagnostics.mediaEntries.join('\n'),
      contains('fault=clientFormat'),
    );
    expect(
      WebDavDiagnostics.mediaEntries.join('\n'),
      isNot(contains('private remote response details')),
    );
    final second = await http.get(
      Uri.parse(proxy.url),
      headers: {'range': 'bytes=6-7'},
    );
    expect(second.statusCode, 206);
    expect(second.bodyBytes, [6, 7]);
    expect(ordinaryExternal, 1);
    expect(alternative, 2);
    expect(origin, 3);
  });

  test('argument error after valid HTTPS jump remains distinct from redirect refusal', () async {
    var origin = 0;
    var alternative = 0;
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('http://dav.example.org/file'),
      clientFactory: () => MockClient((request) async {
        if (request.url.host == 'dav.example.org') {
          origin++;
          return http.Response(
            '',
            302,
            headers: {'location': 'https://cdn.example.net/file'},
          );
        }
        throw ArgumentError('private argument');
      }),
      fallbackClientFactory: (_) => MockClient((request) async {
        alternative++;
        throw const FormatException('private format failure');
      }),
    );
    addTearDown(proxy.close);
    final result = await http.get(
      Uri.parse(proxy.url),
      headers: {'range': 'bytes=0-'},
    );
    expect(result.statusCode, 502);
    expect(origin, 2);
    expect(alternative, 1);
    expect(proxy.redirectRefused, isFalse);
    expect(proxy.retryable, isFalse);
    expect(
      WebDavDiagnostics.mediaEntries.join('\n'),
      contains('fault=clientArgument'),
    );
    expect(WebDavDiagnostics.mediaEntries.last, contains('fault=clientFormat'));
    expect(WebDavDiagnostics.mediaEntries.last, contains('phase=connect'));
    expect(WebDavDiagnostics.mediaEntries.last, contains('transport=native'));
    expect(
      WebDavDiagnostics.mediaEntries.join('\n'),
      isNot(contains('private argument')),
    );
  });

  test(
    'alternative transport cannot override refused or TLS-invalid redirects',
    () async {
      for (final url in [
        'https://127.0.0.1/file',
        'https://cdn.example.net/file',
      ]) {
        var alternative = 0;
        final proxy = await WebDavPlaybackProxy.start(
          Uri.parse('https://dav.example.org/file'),
          clientFactory: () => MockClient((request) async {
            if (request.url.host == 'dav.example.org') {
              return http.Response('', 302, headers: {'location': url});
            }
            throw const HandshakeException('certificate verification failed');
          }),
          fallbackClientFactory: (_) {
            alternative++;
            throw StateError('disallowed');
          },
        );
        try {
          final result = await http.get(Uri.parse(proxy.url));
          expect(result.statusCode, url.contains('127.0.0.1') ? 403 : 502);
          expect(alternative, 0);
        } finally {
          await proxy.close();
        }
      }
    },
  );

  test(
    'download does not silently use alternative transport or restart bytes',
    () async {
      var alternative = 0;
      var origin = 0;
      final proxy = await WebDavPlaybackProxy.start(
        Uri.parse('http://dav.example.org/file'),
        download: true,
        clientFactory: () => MockClient((request) async {
          if (request.url.host == 'dav.example.org') {
            origin++;
            return http.Response(
              '',
              302,
              headers: {'location': 'https://cdn.example.net/file'},
            );
          }
          throw const FormatException('remote format failure');
        }),
        fallbackClientFactory: (_) {
          alternative++;
          throw StateError('disallowed');
        },
      );
      addTearDown(proxy.close);
      final result = await http.get(
        Uri.parse(proxy.url),
        headers: {'range': 'bytes=8-'},
      );
      expect(result.statusCode, 502);
      expect(alternative, 0);
      expect(origin, 1);
    },
  );
  test('Chinese and literal-percent CDN URLs play and download without alteration or auth', () async {
    for (final download in [false, true]) {
      for (final address in [
        'https://cdn.example.net/%E5%BD%B1%E7%89%87.mp4?sig=abc%25token',
        'https://cdn.example.net/100%25.mp4?signature=abc%2525def',
        'https://cdn.example.net/%25E5%25BD%25B1.mp4?sig=abc',
        'https://cdn.example.net/bucket%2F%25E7%2594%25B5%25E5%25BD%25B1.mkv?sig=r%25xyz',
      ]) {
        final target = Uri.parse(address);
        var reached = 0;
        final proxy = await WebDavPlaybackProxy.start(
          Uri.parse('http://dav.example.org/video'),
          download: download,
          headers: {
            'Authorization': 'Basic Zml4dHVyZTpwYXNz',
            'Cookie': 'session=fixture-cookie',
          },
          clientFactory: () => MockClient((request) async {
            if (request.url.host == 'dav.example.org') {
              expect(request.headers['authorization'], isNotNull);
              return http.Response('', 302, headers: {'location': address});
            }
            reached++;
            expect(request.url.toString(), target.toString());
            expect(request.headers['authorization'], isNull);
            expect(request.headers['cookie'], isNull);
            return http.Response.bytes(
              [1, 2],
              download ? 200 : 206,
              headers: {
                if (!download) 'content-range': 'bytes 0-1/2',
                'content-length': '2',
              },
            );
          }),
        );
        try {
          final r = await http.get(
            Uri.parse(proxy.url),
            headers: download ? {} : {'range': 'bytes=0-'},
          );
          expect(r.statusCode, download ? 200 : 206);
          expect(r.bodyBytes, [1, 2]);
          expect(reached, 1);
          expect(WebDavDiagnostics.mediaEntries.last, contains('complete'));
          expect(WebDavDiagnostics.mediaEntries.last, isNot(contains('sig=')));
        } finally {
          await proxy.close();
        }
      }
    }
  });

  test('nested authorization mixed with Chinese and literal-percent text still blocked', () async {
    var externalCalls = 0;
    final proxy = await WebDavPlaybackProxy.start(
      Uri.parse('http://dav.example.org/video'),
      headers: {
        'Authorization': 'Basic Zml4dHVyZTpmaXh0dXJlcGFzcw==',
        'Cookie': 'session=fixture-cookie',
      },
      clientFactory: () => MockClient((request) async {
        if (request.url.host == 'dav.example.org') {
          return http.Response(
            '',
            302,
            headers: {
              'location': 'https://cdn.example.net/%E5%BD%B1%25invalid?secret=%2566%2569%2578%2574%2575%2572%2565%2570%2561%2573%2573',
            },
          );
        }
        externalCalls++;
        return http.Response('unexpected', 200);
      }),
    );
    addTearDown(proxy.close);
    final r = await http.get(Uri.parse(proxy.url));
    expect(r.statusCode, 403);
    expect(externalCalls, 0);
  });
}
