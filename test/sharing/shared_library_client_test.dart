import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/sharing/shared_library_client.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _token = 'synthetic_fixture_pairing_token_0123456789abcdef';
const _id = 'fixture_opaque_mediaid_01';
const _size = 32 * 1024;
final _media = Uint8List.fromList(List.generate(_size, (i) => i % 251));
const _cert = 'test/sharing/fixtures/shared_fixture_cert.pem';
const _key = 'test/sharing/fixtures/shared_fixture_key.pem';

String _pin() {
  final pem = File(_cert)
      .readAsStringSync()
      .split('\n')
      .where((l) => !l.startsWith('-----') && l.trim().isNotEmpty)
      .join();
  return sha256.convert(base64Decode(pem)).toString();
}

class _Fixture {
  _Fixture(this.server);
  final HttpServer server;
  bool revoked = false, redirect = false, malformedRange = false;
  bool duplicateResumeIds = false;
  int libraryRequests = 0, mediaRequests = 0, authFailures = 0;
  final requests = <(String, String?)>[];

  static Future<_Fixture> start() async {
    final context = SecurityContext()
      ..useCertificateChain(_cert)
      ..usePrivateKey(_key);
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    final fixture = _Fixture(server);
    server.listen(fixture.serve, onError: (Object _) {});
    return fixture;
  }

  Map<String, dynamic> pair({String token = _token, String? pin}) => {
    'v': 1,
    'host': '127.0.0.1',
    'port': server.port,
    'fingerprint': pin ?? _pin(),
    'token': token,
  };
  SharedLibraryClient client({String token = _token, String? pin}) =>
      SharedLibraryClient(
        SharedLibraryPairing.fromJson(
          pair(token: token, pin: pin),
          allowLoopbackForTesting: true,
        ),
      );

  Future<void> serve(HttpRequest req) async {
    final r = req.response;
    try {
      if (req.headers.value('authorization') != 'Bearer $_token' || revoked) {
        authFailures++;
        r.statusCode = 401;
        r.contentLength = 0;
        await r.close();
        return;
      }
      if (req.uri.path == '/v1/library') {
        libraryRequests++;
        final bytes = utf8.encode(
          jsonEncode({
            'version': 1,
            'items': [
              {
                'id': _id,
                'title': 'Synthetic film',
                'episode': null,
                'season': null,
                'size': _size,
                'filename': 'fixture.mp4',
                if (duplicateResumeIds) 'resumeId': List.filled(64, 'a').join(),
                if (duplicateResumeIds)
                  'resumeRevision': List.filled(64, 'b').join(),
              },
              if (duplicateResumeIds)
                {
                  'id': 'fixture_opaque_mediaid_02',
                  'title': 'duplicate slot',
                  'size': _size,
                  'filename': 'other.mp4',
                  'resumeId': List.filled(64, 'a').join(),
                  'resumeRevision': List.filled(64, 'c').join(),
                },
            ],
          }),
        );
        r.headers.contentType = ContentType.json;
        r.contentLength = bytes.length;
        r.add(bytes);
        await r.close();
        return;
      }
      if (req.uri.path != '/v1/media/$_id') {
        r.statusCode = 404;
        r.contentLength = 0;
        await r.close();
        return;
      }
      mediaRequests++;
      requests.add((req.method, req.headers.value('range')));
      if (redirect) {
        r.statusCode = 302;
        r.headers.set('location', 'https://external.invalid/secret');
        r.contentLength = 0;
        await r.close();
        return;
      }
      final range = req.headers.value('range');
      var from = 0, to = _size - 1;
      if (range != null) {
        final m = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
        from = int.parse(m[1]!);
        to = int.parse(m[2]!);
        r.statusCode = 206;
        r.headers.set(
          'content-range',
          'bytes ' +
              (malformedRange ? from + 1 : from).toString() +
              '-$to/$_size',
        );
      }
      r.headers.set('content-type', 'video/mp4');
      r.headers.set('accept-ranges', 'bytes');
      r.contentLength = to - from + 1;
      if (req.method != 'HEAD') r.add(_media.sublist(from, to + 1));
      await r.close();
    } catch (_) {
      try {
        await r.close();
      } catch (_) {}
    }
  }

  Future<void> close() => server.close(force: true);
}

Future<(int, Map<String, String>, List<int>)> _local(
  String uri, {
  String method = 'GET',
  String? range,
}) async {
  final client = HttpClient()..findProxy = ((_) => 'DIRECT');
  try {
    final req = await client.openUrl(method, Uri.parse(uri));
    req.followRedirects = false;
    if (range != null) req.headers.set('range', range);
    final response = await req.close();
    final headers = <String, String>{};
    response.headers.forEach((key, values) => headers[key] = values.join(','));
    final bytes = await response.fold<List<int>>(
      [],
      (previous, chunk) => previous..addAll(chunk),
    );
    return (response.statusCode, headers, bytes);
  } finally {
    client.close(force: true);
  }
}

void main() {
  test(
    'duplicate opaque resume slots are rejected instead of colliding in local partial files',
    () async {
      final fixture = await _Fixture.start();
      addTearDown(() => fixture.server.close(force: true));
      fixture.duplicateResumeIds = true;
      final client = fixture.client();
      addTearDown(client.close);
      await expectLater(client.list(), throwsA(isA<SharedLibraryException>()));
      expect(fixture.mediaRequests, 0);
    },
  );

  TestWidgetsFlutterBinding.ensureInitialized();
  final oldOverrides = HttpOverrides.current;
  setUp(() {
    HttpOverrides.global = null;
  });
  tearDown(() {
    HttpOverrides.global = oldOverrides;
  });

  test(
    'Pairing rejects public hosts, noncanonical addresses, normal loopback and bad fields',
    () {
      final base = {
        'v': 1,
        'host': '192.168.49.1',
        'port': 12345,
        'fingerprint': _pin(),
        'token': _token,
      };
      expect(SharedLibraryPairing.fromJson(base).host, '192.168.49.1');
      for (final host in [
        '8.8.8.8',
        '127.0.0.1',
        '192.168.49.001',
        'example.com',
        '0.0.0.0',
        '192.168.49.255',
        '::1',
      ]) {
        expect(
          () => SharedLibraryPairing.fromJson({...base, 'host': host}),
          throwsA(isA<SharedLibraryException>()),
        );
      }
      expect(
        () => SharedLibraryPairing.fromJson({...base, 'token': 'short'}),
        throwsA(isA<SharedLibraryException>()),
      );
      expect(
        () =>
            SharedLibraryPairing.fromJson({...base, 'fingerprint': 'not-pin'}),
        throwsA(isA<SharedLibraryException>()),
      );
    },
  );

  test('TLS pin and auth enforced before library access', () async {
    final fixture = await _Fixture.start();
    addTearDown(fixture.close);
    final wrongPin = fixture.client(pin: List.filled(64, '0').join());
    addTearDown(wrongPin.close);
    await expectLater(wrongPin.list(), throwsA(isA<SharedLibraryException>()));
    expect(fixture.libraryRequests, 0);
    expect(fixture.authFailures, 0);
    final wrongToken = fixture.client(
      token: 'bad_synthetic_token_01234567890123456789',
    );
    addTearDown(wrongToken.close);
    await expectLater(
      wrongToken.list(),
      throwsA(
        isA<SharedLibraryException>().having(
          (e) => e.message,
          'message',
          contains('授权已失效'),
        ),
      ),
    );
    expect(fixture.authFailures, 1);
    final client = fixture.client();
    addTearDown(client.close);
    final items = await client.list();
    expect(items.single.title, 'Synthetic film');
    expect(items.single.episode, '');
    expect(items.single.size, _size);
    expect(fixture.libraryRequests, 1);
  });

  test(
    'Original player lease supports pinned TLS GET, HEAD, seek, suffix, and no auth URI',
    () async {
      final fixture = await _Fixture.start();
      addTearDown(fixture.close);
      final client = fixture.client();
      addTearDown(client.close);
      final item = (await client.list()).single;
      final play = await client.open(item);
      addTearDown(play.close);
      expect(play.request.source, '_shared');
      expect(play.request.episodes.single.lineAt(1), play.url);
      expect(play.url, startsWith('http://127.0.0.1:'));
      expect(play.url, isNot(contains(_token)));
      expect(play.url, isNot(contains(_id)));
      expect(jsonEncode(play.request.metadata), isNot(contains(_token)));
      final head = await _local(play.url, method: 'HEAD');
      expect(head.$1, 200);
      expect(head.$2['content-length'], '$_size');
      expect(head.$3, isEmpty);
      final all = await _local(play.url);
      expect(all.$1, 200);
      expect(all.$3, _media);
      final seek = await _local(play.url, range: 'bytes=1234-4321');
      expect(seek.$1, 206);
      expect(seek.$2['content-range'], 'bytes 1234-4321/$_size');
      expect(seek.$3, _media.sublist(1234, 4322));
      final suffix = await _local(play.url, range: 'bytes=-19');
      expect(suffix.$1, 206);
      expect(suffix.$3, _media.sublist(_size - 19));
      final badRange = await _local(play.url, range: 'bytes=$_size-');
      expect(badRange.$1, 416);
      expect(badRange.$2['content-range'], 'bytes */$_size');
      expect(fixture.requests, [
        ('HEAD', null),
        ('GET', null),
        ('GET', 'bytes=1234-4321'),
        (
          'GET',
          'bytes=' + (_size - 19).toString() + '-' + (_size - 1).toString(),
        ),
      ]);
      expect(fixture.authFailures, 0);
    },
  );

  test(
    'Revocation, malformed response, redirects and closed playback never accepted',
    () async {
      final fixture = await _Fixture.start();
      addTearDown(fixture.close);
      final client = fixture.client();
      addTearDown(client.close);
      final play = await client.open((await client.list()).single);
      fixture.redirect = true;
      expect((await _local(play.url)).$1, 502);
      fixture.redirect = false;
      fixture.malformedRange = true;
      expect((await _local(play.url, range: 'bytes=5-6')).$1, 502);
      fixture.malformedRange = false;
      fixture.revoked = true;
      expect((await _local(play.url)).$1, 401);
      await expectLater(client.list(), throwsA(isA<SharedLibraryException>()));
      await play.close();
      await expectLater(_local(play.url), throwsA(anything));
      fixture.revoked = false;
      expect((await client.list()).length, 1);
      final next = await client.open((await client.list()).single);
      await client.close();
      await expectLater(_local(next.url), throwsA(anything));
      await expectLater(client.list(), throwsA(isA<SharedLibraryException>()));
    },
  );
}
