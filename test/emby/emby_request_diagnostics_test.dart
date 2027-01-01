import 'dart:io';
import 'dart:convert';

import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_request_diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'short capped HTTP pages with a larger total are not the final page',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <String>[];
      server.listen((request) async {
        final q = request.uri.queryParameters;
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path.endsWith('/Views')) {
          request.response.write(
            jsonEncode({
              'Items': [
                {'Id': 'allowed'},
              ],
            }),
          );
        } else {
          final start = int.parse(q['StartIndex']!);
          final limit = int.parse(q['Limit']!);
          final parent = q['ParentId'];
          calls.add('$parent:$start');
          final rows = [
            for (
              var i = start;
              i < 105 && i < start + limit && i < start + 17;
              i++
            )
              {
                'Id': '$parent-$i',
                'Name': 'fixture $i',
                'Type': parent == 'allowed' ? 'Movie' : 'Episode',
              },
          ];
          request.response.write(
            jsonEncode({'TotalRecordCount': 105, 'Items': rows}),
          );
        }
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'device');
      addTearDown(client.close);
      final account = EmbyAccount(uri, 'user', 'name', 'token', 'device');
      final a = await client.homeCatalog(account);
      final b = await client.homeCatalog(account, start: 50);
      final c = await client.homeCatalog(account, start: 100);
      expect([a.length, b.length, c.length], [50, 50, 5]);
      expect([...a, ...b, ...c].map((row) => row.id).toSet(), hasLength(105));
      expect(calls, [
        'allowed:0',
        'allowed:17',
        'allowed:34',
        'allowed:50',
        'allowed:67',
        'allowed:84',
        'allowed:100',
      ]);
      calls.clear();
      final first = await client.library(account, parent: 'season');
      final second = await client.library(account, parent: 'season', start: 50);
      final last = await client.library(account, parent: 'season', start: 100);
      expect([first.length, second.length, last.length], [50, 50, 5]);
      expect(
        [...first, ...second, ...last].map((row) => row.id).toSet(),
        hasLength(105),
      );
      expect(calls, [
        'season:0',
        'season:17',
        'season:34',
        'season:50',
        'season:67',
        'season:84',
        'season:100',
      ]);
    },
  );

  test(
    'item details use only the explicit authorized identity, account and endpoint',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <String>[];
      var mode = 0;
      server.listen((request) async {
        calls.add(request.uri.path);
        expect(request.method, 'GET');
        expect(request.uri.path, '/Users/fixture-user/Items/fixture-item');
        expect(request.uri.queryParameters, isEmpty);
        expect(request.headers.value('X-Emby-Token'), 'fixture-token');
        expect(
          request.headers.value('Authorization'),
          contains('DeviceId="fixture-device"'),
        );
        request.response.headers.contentType = ContentType.json;
        if (mode == 3) {
          request.response.statusCode = 403;
        } else {
          request.response.write(
            jsonEncode({
              'Id': mode == 1 ? 'other-item' : 'fixture-item',
              'Type': mode == 2 ? 'Movie' : 'Series',
              'Overview': 'authorized synopsis',
              'ProductionYear': 2024,
              'Genres': ['Documentary'],
            }),
          );
        }
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'fixture-device');
      addTearDown(client.close);
      final account = EmbyAccount(
        uri,
        'fixture-user',
        'name',
        'fixture-token',
        'fixture-device',
      );
      final opened = EmbyItem({
        'Id': 'fixture-item',
        'Type': 'Series',
        'Name': 'fixture',
      });
      final result = await client.itemDetails(account, opened);
      expect(result.overview, 'authorized synopsis');
      expect(result.productionYear, '2024');
      expect(result.raw['Genres'], ['Documentary']);
      mode = 1;
      await expectLater(
        client.itemDetails(account, opened),
        throwsA(isA<EmbyError>()),
      );
      mode = 2;
      await expectLater(
        client.itemDetails(account, opened),
        throwsA(isA<EmbyError>()),
      );
      mode = 3;
      await expectLater(
        client.itemDetails(account, opened),
        throwsA(isA<EmbyError>().having((e) => e.statusCode, 'status', 403)),
      );
      final differentDevice = EmbyAccount(
        uri,
        'fixture-user',
        'name',
        'fixture-token',
        'different-device',
      );
      await expectLater(
        client.itemDetails(differentDevice, opened),
        throwsA(isA<EmbyError>()),
      );
      expect(calls, List.filled(4, '/Users/fixture-user/Items/fixture-item'));
      expect(
        EmbyRequestDiagnostics.entries.join('\n'),
        isNot(contains('fixture-token')),
      );
    },
  );

  test(
    'diagnostics distinguish authentication and catalog refusal without secrets',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.statusCode =
            request.uri.path.endsWith('AuthenticateByName') ? 401 : 403;
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'PRIVATE_DEVICE');
      addTearDown(client.close);
      final account = EmbyAccount(
        uri,
        'PRIVATE_USER',
        'PRIVATE_USERNAME',
        'PRIVATE_TOKEN',
        'PRIVATE_DEVICE',
      );
      await expectLater(
        client.login('PRIVATE_USERNAME', 'PRIVATE_PASSWORD'),
        throwsA(isA<EmbyError>().having((e) => e.statusCode, 'status', 401)),
      );
      await expectLater(
        client.homeCatalog(account, searchTerm: 'PRIVATE_QUERY'),
        throwsA(isA<EmbyError>().having((e) => e.statusCode, 'status', 403)),
      );
      final report = EmbyRequestDiagnostics.entries.join('\n');
      expect(report, contains('login HTTP HTTP 401 httpError'));
      expect(report, contains('libraries HTTP HTTP 403 httpError'));
      expect(report, isNot(contains('PRIVATE_')));
      expect(report, isNot(contains('127.0.0.1')));
      expect(report, isNot(contains('AuthenticateByName')));
    },
  );

  test(
    'auth uses documented Emby scheme, same user/device and token, and redacts policy',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final seen = <String>[];
      server.listen((request) async {
        final auth = request.headers.value('Authorization') ?? '';
        final token = request.headers.value('X-Emby-Token');
        final login = request.uri.path.endsWith('AuthenticateByName');
        seen.add(auth);
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        if (login &&
            auth.startsWith('Emby ') &&
            auth.contains('Client="Baka Emby"') &&
            auth.contains('DeviceId="PRIVATE_DEVICE"') &&
            auth.contains('Version="0.2.34"') &&
            !auth.contains('UserId=') &&
            !auth.contains('Token=') &&
            token == null) {
          request.response.write(
            jsonEncode({
              'AccessToken': 'PRIVATE_TOKEN',
              'User': {
                'Id': 'PRIVATE_USER',
                'Name': 'PRIVATE_USERNAME',
                'Policy': {
                  'EnableAllFolders': false,
                  'EnabledFolders': ['PRIVATE_FOLDER'],
                  'EnableAllDevices': true,
                  'Unexpected': 'PRIVATE_NONSUMMARY',
                },
              },
            }),
          );
        } else if (!login &&
            auth.startsWith('Emby ') &&
            auth.contains('UserId="PRIVATE_USER"') &&
            auth.contains('DeviceId="PRIVATE_DEVICE"') &&
            auth.contains('Token="PRIVATE_TOKEN"') &&
            token == 'PRIVATE_TOKEN') {
          request.response.write(jsonEncode({'Items': []}));
        } else {
          request.response.statusCode = 403;
        }
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'PRIVATE_DEVICE');
      addTearDown(client.close);
      final account = await client.login(
        'PRIVATE_USERNAME',
        'PRIVATE_PASSWORD',
      );
      expect(await client.homeCatalog(account), isEmpty);
      expect(await client.library(account), isEmpty);
      expect(seen.length, 3);
      final report = EmbyRequestDiagnostics.entries.join('\n');
      expect(report, contains('EnableAllFolders=false'));
      expect(report, contains('EnabledFoldersCount=1'));
      expect(report, contains('EnableAllDevices=true'));
      expect(report, isNot(contains('PRIVATE_')));
    },
  );

  test(
    '403 reason is a redacted static category and does not trigger a retry',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var count = 0;
      server.listen((request) async {
        count++;
        request.response.statusCode = 403;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'message':
                'Client not allowed PRIVATE_USERNAME PRIVATE_TOKEN https://PRIVATE_URL',
          }),
        );
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'PRIVATE_DEVICE');
      addTearDown(client.close);
      final account = EmbyAccount(
        uri,
        'PRIVATE_USER',
        'PRIVATE_USERNAME',
        'PRIVATE_TOKEN',
        'PRIVATE_DEVICE',
      );
      await expectLater(
        client.homeCatalog(account),
        throwsA(isA<EmbyError>().having((e) => e.statusCode, 'status', 403)),
      );
      expect(count, 1);
      final report = EmbyRequestDiagnostics.entries.last;
      expect(report, contains('refusal=clientRestriction'));
      expect(report, isNot(contains('PRIVATE_')));
      expect(report, isNot(contains('Client not allowed')));
    },
  );

  test(
    'authorized views precede scoped pages; never query root or ungranted folder',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <String>[];
      server.listen((request) async {
        final p = request.uri.path;
        final q = request.uri.queryParameters;
        request.response.headers.contentType = ContentType.json;
        if (p.endsWith('/Views')) {
          expect(q['IncludeExternalContent'], 'false');
          expect(request.headers.value('accept'), 'application/json');
          calls.add('views');
          request.response.write(
            jsonEncode({
              'Items': [
                {'Id': 'A', 'Type': 'CollectionFolder'},
                {'Id': 'B', 'Type': 'CollectionFolder'},
              ],
            }),
          );
        } else {
          expect(q['Fields'], 'ProviderIds,Genres');
          final parent = q['ParentId'];
          final offset = int.parse(q['StartIndex']!);
          final limit = int.parse(q['Limit']!);
          calls.add('$parent:$offset:$limit');
          if (!const {'A', 'B'}.contains(parent)) {
            request.response.statusCode = 403;
          } else {
            final total = parent == 'A' ? 45 : 12;
            request.response.write(
              jsonEncode({
                'TotalRecordCount': total,
                'Items': [
                  for (var i = offset; i < total && i < offset + limit; i++)
                    {'Id': '$parent-$i', 'Type': 'Movie', 'Name': 'Movie'},
                ],
              }),
            );
          }
        }
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'device');
      addTearDown(client.close);
      final account = EmbyAccount(uri, 'user', 'name', 'token', 'device');
      final first = await client.homeCatalog(account);
      final second = await client.homeCatalog(account, start: first.length);
      expect(first.length, 50);
      expect(second.length, 7);
      expect([...first, ...second].map((i) => i.id).toSet().length, 57);
      expect(calls, ['views', 'A:0:50', 'B:0:5', 'B:5:50']);
    },
  );

  test(
    'view permission denial stops all downstream catalog requests',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <String>[];
      server.listen((request) async {
        calls.add(request.uri.pathSegments.last);
        request.response.statusCode = 403;
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'device');
      addTearDown(client.close);
      final account = EmbyAccount(uri, 'user', 'name', 'token', 'device');
      await expectLater(
        client.homeCatalog(account),
        throwsA(isA<EmbyError>().having((e) => e.statusCode, 'status', 403)),
      );
      expect(calls, ['Views']);
    },
  );

  test('authorized server type filter has its own paging cursor', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final calls = <String>[];
    server.listen((request) async {
      final q = request.uri.queryParameters;
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path.endsWith('/Views')) {
        calls.add('views');
        request.response.write(
          jsonEncode({
            'Items': [
              {'Id': 'allowed'},
            ],
          }),
        );
      } else {
        expect(q['ParentId'], 'allowed');
        expect(q['IncludeItemTypes'], 'Series');
        expect(q['SearchTerm'], '中文');
        final start = int.parse(q['StartIndex']!);
        final limit = int.parse(q['Limit']!);
        calls.add('series:$start');
        request.response.write(
          jsonEncode({
            'TotalRecordCount': 51,
            'Items': [
              for (var i = start; i < 51 && i < start + limit; i++)
                {'Id': 'item-$i', 'Name': '剧集 $i', 'Type': 'Series'},
            ],
          }),
        );
      }
      await request.response.close();
    });
    final uri = Uri.parse('http://127.0.0.1:${server.port}');
    final client = EmbyClient(uri, 'device');
    addTearDown(client.close);
    final account = EmbyAccount(uri, 'user', 'name', 'token', 'device');
    expect(
      await client.homeCatalog(account, searchTerm: '中文', itemType: 'Series'),
      hasLength(50),
    );
    await expectLater(
      client.homeCatalog(
        account,
        start: 50,
        searchTerm: '中文',
        itemType: 'Movie',
      ),
      throwsA(isA<EmbyError>()),
    );
    expect(
      await client.homeCatalog(
        account,
        start: 50,
        searchTerm: '中文',
        itemType: 'Series',
      ),
      hasLength(1),
    );
    expect(calls, ['views', 'series:0', 'series:50']);
    await expectLater(
      client.homeCatalog(account, itemType: 'Episode'),
      throwsA(isA<EmbyError>()),
    );
    expect(calls, hasLength(3));
  });

  test(
    'a denied scoped search stops immediately, without trying second view',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <String>[];
      server.listen((request) async {
        final p = request.uri.pathSegments.last;
        request.response.headers.contentType = ContentType.json;
        if (p == 'Views') {
          expect(
            request.uri.queryParameters['IncludeExternalContent'],
            'false',
          );
          calls.add('Views');
          request.response.write(
            jsonEncode({
              'Items': [
                {'Id': 'first'},
                {'Id': 'second'},
              ],
            }),
          );
        } else {
          calls.add(request.uri.queryParameters['ParentId'] ?? 'root');
          expect(request.uri.queryParameters['SearchTerm'], 'search-fixture');
          request.response.statusCode = 403;
          request.response.write('Forbidden');
        }
        await request.response.close();
      });
      final uri = Uri.parse('http://127.0.0.1:${server.port}');
      final client = EmbyClient(uri, 'device');
      addTearDown(client.close);
      final account = EmbyAccount(uri, 'user', 'name', 'token', 'device');
      await expectLater(
        client.homeCatalog(account, searchTerm: 'search-fixture'),
        throwsA(isA<EmbyError>().having((e) => e.statusCode, 'status', 403)),
      );
      expect(calls, ['Views', 'first']);
      expect(
        EmbyRequestDiagnostics.entries.last,
        contains('search HTTP HTTP 403'),
      );
    },
  );

  test('refusal classifier returns only bounded known categories', () {
    for (final pair in <(String, EmbyRefusal)>[
      ('Device not authorized', EmbyRefusal.deviceRestriction),
      ('Token expired', EmbyRefusal.tokenRejected),
      ('account disabled', EmbyRefusal.accountDisabled),
      ('Library access denied', EmbyRefusal.libraryPermission),
      ('ip address blocked', EmbyRefusal.networkPolicy),
      ('<html>Permission denied</html>', EmbyRefusal.gatewayHtml),
      ('', EmbyRefusal.empty),
      ('private random string', EmbyRefusal.genericForbidden),
    ]) {
      expect(EmbyRequestDiagnostics.classifyRefusal(pair.$1), pair.$2);
    }
  });

  test('diagnostic ring is bounded', () {
    for (var i = 0; i < 100; i++) {
      EmbyRequestDiagnostics.record(
        EmbyRequestStage.catalog,
        status: 403,
        elapsedMs: i,
        outcome: EmbyRequestOutcome.httpError,
        secure: true,
      );
    }
    expect(EmbyRequestDiagnostics.entries.length, 60);
    expect(EmbyRequestDiagnostics.entries.last, contains('99ms'));
    expect(EmbyRequestDiagnostics.entries.first, contains('40ms'));
  });
}
