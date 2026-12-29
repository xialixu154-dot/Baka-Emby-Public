import 'dart:convert';
import 'dart:io';

import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:baka/storage/webdav_diagnostics.dart';
import 'package:baka/storage/webdav_storage_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';

String _collection(String href) =>
    '<response><href>$href</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>';
String _video(String href) =>
    '<response><href>$href</href><propstat><prop><resourcetype/><getcontentlength>100</getcontentlength></prop><status>HTTP/1.1 200 OK</status></propstat></response>';

void main() {
  test('WebDAV only accepts authorized same-origin listing entries and credentials are not logged', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = 'http://127.0.0.1:${server.port}';
    final otherOrigin = 'http://127.0.0.1:${other.port}';
    final provider = WebDavStorageProvider(
      StorageConfig(
        name: 'PRIVATE_LABEL',
        type: StorageProviderType.webdav,
        path: '$origin/PRIVATE_ROOT/',
        username: 'PRIVATE_USER',
        password: 'PRIVATE_PASSWORD',
      ),
    );
    var foreignCalls = 0;
    other.listen((request) async {
      foreignCalls++;
      await request.drain<void>();
      await request.response.close();
    });
    addTearDown(() async {
      provider.dispose();
      await server.close(force: true);
      await other.close(force: true);
    });
    const root = '/PRIVATE_ROOT/';
    final header =
        'Basic ${base64Encode(utf8.encode('PRIVATE_USER:PRIVATE_PASSWORD'))}';
    var status = 207;
    var calls = 0;
    server.listen((request) async {
      calls++;
      expect(request.method, 'PROPFIND');
      expect(request.headers.value('authorization'), header);
      await request.drain<void>();
      request.response.statusCode = status;
      if (status == 302) {
        request.response.headers.set('location', '$otherOrigin/$root');
      } else if (status == 207) {
        request.response.write(
          '<multistatus xmlns="DAV:">${_collection(root)}'
          '${_video('${root}PRIVATE_MOVIE.mkv')}'
          '${_video('$otherOrigin${root}FOREIGN.mkv')}'
          '${_video('/OUTSIDE.mkv')}'
          '<response><propstat><prop/><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>',
        );
      }
      await request.response.close();
    });
    await provider.testConnection();
    final dir = await provider.listDirectory(provider.rootPath);
    expect(dir.items.map((e) => e.name), ['PRIVATE_MOVIE.mkv']);
    expect(dir.items.single.path, '$origin${root}PRIVATE_MOVIE.mkv');
    expect(provider.httpHeaders?['Authorization'], header);
    expect(calls, 2);
    await expectLater(
      provider.listDirectory('$otherOrigin$root'),
      throwsFormatException,
    );
    await expectLater(
      provider.listDirectory('$origin/OUTSIDE/'),
      throwsFormatException,
    );
    expect(calls, 2);
    status = 302;
    await expectLater(provider.testConnection(), throwsA(isA<DioException>()));
    expect(foreignCalls, 0);
    expect(WebDavDiagnostics.entries.last, contains('HTTP 302 redirect'));
    for (final code in [401, 403, 502]) {
      status = code;
      try {
        await provider.testConnection();
        fail('unexpected success: $code');
      } on DioException catch (e) {
        expect(WebDavDiagnostics.userMessage(e), contains('HTTP $code'));
      }
      expect(WebDavDiagnostics.entries.last, contains('HTTP $code'));
    }
    final log = WebDavDiagnostics.entries.join('\n');
    for (final secret in ['PRIVATE', origin, otherOrigin, header, 'FOREIGN']) {
      expect(log, isNot(contains(secret)));
    }
  });

  test(
    'reject embedded credentials or fragments and preserve normal HTTPS inputs',
    () {
      expect(
        () => WebDavStorageProvider.parseServer(
          'https://user:password@example.com/dav',
        ),
        throwsFormatException,
      );
      expect(
        () => WebDavStorageProvider.parseServer(
          'https://example.com/dav#fragment',
        ),
        throwsFormatException,
      );
      expect(
        WebDavStorageProvider.parseServer('https://example.com/dav').scheme,
        'https',
      );
    },
  );
}
