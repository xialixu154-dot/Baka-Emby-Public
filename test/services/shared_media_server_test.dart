import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:baka/services/shared_media/shared_media_server.dart';
import 'package:baka/services/offline_share/offline_shared_transfer.dart';
import 'package:baka/services/download/download_bandwidth_governor.dart';
import 'package:baka/sharing/shared_library_client.dart' as guest;
import 'package:baka/storage/shared_history.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

late Directory identityDir;
Future<void> _process(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments);
  if (result.exitCode != 0)
    throw StateError('$executable fixture failed: ${result.stderr}');
}

Future<SharedMediaTlsIdentity> identity() async {
  final stem = DateTime.now().microsecondsSinceEpoch.toString();
  final cert = File(p.join(identityDir.path, '$stem.der')),
      key = File(p.join(identityDir.path, '$stem.key'));
  await _process('java', [
    '-cp',
    identityDir.path,
    'SharedMediaTlsIdentityFixture',
    cert.path,
    key.path,
  ]);
  final identity = SharedMediaTlsIdentity(
    certificateDer: await cert.readAsBytes(),
    privateKeyPkcs8: await key.readAsBytes(),
  );
  await cert.delete();
  await key.delete();
  return identity;
}

HttpClient pinned(SharedMediaPairing pair, {String? fingerprint}) {
  return HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = const Duration(seconds: 5)
    ..badCertificateCallback = ((cert, host, port) =>
        host == pair.host &&
        port == pair.port &&
        sha256.convert(cert.der).toString() ==
            (fingerprint ?? pair.fingerprint));
}

Future<HttpClientResponse> request(
  HttpClient client,
  SharedMediaPairing pair,
  String route, {
  String method = 'GET',
  String? range,
  bool auth = true,
  String? token,
}) async {
  final req = await client.openUrl(
    method,
    Uri.parse('https://${pair.host}:${pair.port}$route'),
  );
  req.followRedirects = false;
  if (auth)
    req.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${token ?? pair.token}',
    );
  if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
  return req.close();
}

Future<List<int>> read(HttpClientResponse res) => res.expand((v) => v).toList();
SharedLibraryItem item(
  File file, {
  String title = '影片',
  int? size,
  String? groupKey,
  bool Function()? authorized,
}) => SharedLibraryItem(
  filePath: file.path,
  title: title,
  episode: '第 1 集',
  filename: p.basename(file.path),
  expectedSize: size,
  groupKey: groupKey,
  isStillAuthorized: authorized ?? () => true,
);
Future<SharedMediaServer> start(
  Directory root,
  List<SharedLibraryItem> items, {
  int port = 0,
  DownloadBandwidthGovernor? bandwidth,
  List<int>? resumeKey,
}) async => SharedMediaServer.start(
  host: InternetAddress.loopbackIPv4,
  port: port,
  identity: await identity(),
  root: root,
  candidates: items,
  allowLoopbackForTesting: true,
  bandwidth: bandwidth,
  resumeKey: resumeKey,
);
Future<List<Map>> library(HttpClient c, SharedMediaPairing pair) async {
  final res = await request(c, pair, '/v1/library');
  expect(res.statusCode, 200);
  final raw = utf8.decode(await read(res));
  expect(raw, isNot(contains('source-secret')));
  expect(raw, isNot(contains('filePath')));
  final body = jsonDecode(raw) as Map;
  expect(body['version'], 1);
  return (body['items'] as List).cast<Map>();
}

class CountingSharedClient extends guest.SharedLibraryClient {
  CountingSharedClient(super.pairing);
  final lengths=<int>[];
  final proofRanges=<(int,int)>[];
  @override Future<String> readPrefixDigest(guest.SharedLibraryItem item,int offset,int length){
    proofRanges.add((offset,length));return super.readPrefixDigest(item,offset,length);
  }
  @override Future<Uint8List> readVerifiedChunk(guest.SharedLibraryItem item,int offset,int length){
    lengths.add(length);return super.readVerifiedChunk(item,offset,length);
  }
}
void demand(DownloadBandwidthGovernor governor,Object owner,{bool stalled=true}){
  governor.update(owner,active:true,loadingOrStalled:stalled,position:Duration.zero,
    buffered:stalled?Duration.zero:const Duration(seconds:30),
    duration:const Duration(minutes:2),bitrateBitsPerSecond:8*1024*1024,
    measuredCacheBytesPerSecond:50*1024*1024,bufferCapacityBytes:64*1024*1024);
}

void main() {
  setUpAll(() async {
    identityDir = await Directory.systemTemp.createTemp('baka-share-test-jca-');
    await _process('javac', [
      '-d',
      identityDir.path,
      'android/app/src/main/java/ani/baka/SharedMediaTlsIdentity.java',
      'tools/SharedMediaTlsIdentityFixture.java',
    ]);
  });
  tearDownAll(() async => identityDir.delete(recursive: true));
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('baka-share-media-');
  });
  tearDown(() async => root.delete(recursive: true));
  Future<File> small() async =>
      File(p.join(root.path, 'test.mp4'))
          .writeAsBytes(List.generate(256, (i) => i));

  Matcher startFailure(SharedMediaStartStage stage) =>
      isA<SharedMediaStartException>().having((e) => e.stage, 'stage', stage);

  test('shared library only groups explicit download groups without exposing host keys', () async {
    final files = <File>[];
    for (var i = 0; i < 4; i++) {
      files.add(await File(p.join(root.path, 'group-$i.mkv')).writeAsBytes([i, 2, 3]));
    }
    SharedLibraryItem row(int n, String? group) => SharedLibraryItem(
      filePath: files[n].path, title: 'same-name', filename: p.basename(files[n].path),
      season: n == 0 ? 1 : 2, episode: '第 ${n + 1} 集', groupKey: group,
      isStillAuthorized: () => true);
    final server = await start(root, [
      row(0, 'source-secret-a'), row(1, 'source-secret-a'),
      row(2, 'source-secret-b'), row(3, null)]);
    addTearDown(server.stop);
    final rawClient = pinned(server.pairing);
    addTearDown(() => rawClient.close(force: true));
    final rows = await library(rawClient, server.pairing);
    expect(rows[0]['group'], rows[1]['group']);
    expect(rows[0]['group'], isNotNull);
    expect(rows[2]['group'], isNot(rows[0]['group']));
    expect(rows[3]['group'], isNull);
    expect(rows[0]['season'], 1);
    expect(rows[1]['season'], 2);
    final c = guest.SharedLibraryClient(guest.SharedLibraryPairing.fromJson(
      server.pairing.toJson(), allowLoopbackForTesting: true));
    addTearDown(c.close);
    final remote = await c.list();
    expect(remote[0].group, remote[1].group);
    expect(remote[2].group, isNot(remote[0].group));
    expect(remote[3].group, isNull);
  });

  test(
    'shared player switches exact authorized season episodes through one lease',
    () async {
      var stillAllowed = true;
      final files = <File>[];
      for (var i = 0; i < 6; i++) {
        files.add(
          await File(
            p.join(root.path, 'shared-episode-$i.mp4'),
          ).writeAsBytes([i, 0x22, 0x33, 0x44]),
        );
      }
      SharedLibraryItem row(
        int n,
        String? group,
        int? season,
        String? episode,
        bool Function() permitted,
      ) => SharedLibraryItem(
        filePath: files[n].path,
        title: 'Identical display title',
        filename: p.basename(files[n].path),
        groupKey: group,
        season: season,
        episode: episode,
        isStillAuthorized: permitted,
      );
      final server = await start(root, [
        row(0, 'source-secret-a', 2, '第 1 集', () => true),
        row(1, 'source-secret-a', 1, '第 9 集', () => stillAllowed),
        row(2, 'source-secret-b', 1, '第 9 集', () => true),
        row(3, null, null, null, () => true),
        row(4, 'source-secret-a', null, '未知季特别节目', () => true),
        row(5, 'source-secret-a', 1, '第 10 集', () => false),
      ], resumeKey: List.filled(32, 7));
      addTearDown(server.stop);
      final pair = server.pairing;
      final client = guest.SharedLibraryClient(
        guest.SharedLibraryPairing.fromJson(
          pair.toJson(),
          allowLoopbackForTesting: true,
        ),
      );
      addTearDown(client.close);
      final catalog = await client.list();
      expect(catalog.length, 5);
      final selected = catalog.firstWhere(
        (e) => e.filename == 'shared-episode-0.mp4',
      );
      final prior = catalog.firstWhere(
        (e) => e.filename == 'shared-episode-1.mp4',
      );
      final special = catalog.firstWhere(
        (e) => e.filename == 'shared-episode-4.mp4',
      );
      final unrelated = catalog.firstWhere(
        (e) => e.filename == 'shared-episode-2.mp4',
      );
      final movie = catalog.firstWhere(
        (e) => e.filename == 'shared-episode-3.mp4',
      );
      final lease = await client.open(selected);
      addTearDown(lease.close);
      final playback = lease.request;
      expect(playback.source, '_shared');
      expect(playback.metadata['episodeSeries'], true);
      expect(playback.episodes.map((e) => e.title), [
        '季 1 · 第 9 集',
        '季 2 · 第 1 集',
        '季数未知 · 未知季特别节目',
      ]);
      expect(playback.metadata['episodeSeasons'], [1, 2, -2]);
      expect(playback.selection.episodeIndex, 1);
      expect(playback.episodeAt(1)!.lineAt(1), lease.url);
      final urls = playback.episodes.map((e) => e.lineAt(1)!).toList();
      expect(urls.toSet().length, 3);
      for (final url in urls) {
        expect(Uri.parse(url).host, '127.0.0.1');
        expect(Uri.parse(url).port, Uri.parse(lease.url).port);
        expect(url, isNot(contains(pair.token)));
        for (final entry in catalog) expect(url, isNot(contains(entry.id)));
      }
      expect(jsonEncode(playback.metadata), isNot(contains(pair.token)));
      expect(jsonEncode(playback.metadata), isNot(contains(prior.id)));
      expect(jsonEncode(playback.metadata), isNot(contains(unrelated.id)));
      final player = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => player.close(force: true));
      Future<(int, List<int>)> pull(String url, {String? range}) async {
        final req = await player.getUrl(Uri.parse(url));
        if (range != null) req.headers.set('range', range);
        final res = await req.close();
        return (res.statusCode, await read(res));
      }

      expect(
        SharedHistoryStore.requestIdentity(playback),
        guest.sharedHistoryIdentity(client, selected),
      );
      playback.select(0);
      expect(
        SharedHistoryStore.requestIdentity(playback),
        guest.sharedHistoryIdentity(client, prior),
      );
      final first = await pull(urls[0]);
      expect(first.$1, 200);
      expect(first.$2, [1, 0x22, 0x33, 0x44]);
      playback.select(2);
      expect(
        SharedHistoryStore.requestIdentity(playback),
        guest.sharedHistoryIdentity(client, special),
      );
      final tail = await pull(urls[2], range: 'bytes=1-2');
      expect(tail.$1, 206);
      expect(tail.$2, [0x22, 0x33]);
      playback.select(1);
      final back = await pull(urls[1]);
      expect(back.$1, 200);
      expect(back.$2, [0, 0x22, 0x33, 0x44]);
      expect(
        SharedHistoryStore.requestIdentity(playback),
        guest.sharedHistoryIdentity(client, selected),
      );
      final forged = Uri.parse(
        lease.url,
      ).replace(path: '/${unrelated.id}/media');
      expect((await pull(forged.toString())).$1, 404);
      stillAllowed = false;
      expect((await pull(urls[0])).$1, 404); // host revalidates the download
      expect((await pull(urls[1])).$1, 200);
      final single = await client.open(movie);
      addTearDown(single.close);
      expect(single.request.episodes.length, 1);
      expect(single.request.metadata['episodeSeries'], false);
      await lease.close();
      await expectLater(pull(urls[2]), throwsA(anything));
    },
  );

  test('retry only address-not-ready, cancel and bound retries', () async {
    final delays = <Duration>[];
    var calls = 0;
    Future<int> recovering() async {
      calls++;
      if (calls <= 2) throw const SocketException('private', osError: OSError('private', 99));
      return 42;
    }
    expect(await bindSharedMediaWithRetry(recovering, delay: (d) async {delays.add(d);}), 42);
    expect(calls, 3);
    expect(delays, [const Duration(milliseconds: 200), const Duration(milliseconds: 500)]);
    calls = 0;
    Future<int> unavailable() async {
      calls++;
      throw const SocketException('must not leak', osError: OSError('address', 99));
    }
    await expectLater(bindSharedMediaWithRetry(unavailable, delay: (_) async {}),
        throwsA(startFailure(SharedMediaStartStage.address)));
    expect(calls, 4);
    calls = 0;
    var current = true;
    await expectLater(bindSharedMediaWithRetry(unavailable, isCurrent: () => current,
        delay: (_) async {current = false;}),
        throwsA(startFailure(SharedMediaStartStage.cancelled)));
    expect(calls, 1);
    calls = 0;
    await expectLater(bindSharedMediaWithRetry(() async {
      calls++;
      throw const SocketException('must not leak', osError: OSError('permission', 13));
    }, delay: (_) async {}),
        throwsA(startFailure(SharedMediaStartStage.bind)));
    expect(calls, 1);
  });

  test('real host startup distinguishes empty files, missing directory and TLS identity', () async {
    final good = await small();
    await expectLater(start(root, []), throwsA(startFailure(SharedMediaStartStage.noFiles)));
    await expectLater(start(root, [item(good, size: 999)]), throwsA(startFailure(SharedMediaStartStage.noFiles)));
    final missing = Directory(p.join(root.path, 'missing'));
    await expectLater(start(missing, [item(good)]), throwsA(startFailure(SharedMediaStartStage.storage)));
    final invalidIdentity = SharedMediaTlsIdentity(certificateDer: [1], privateKeyPkcs8: [2]);
    await expectLater(SharedMediaServer.start(host: InternetAddress.loopbackIPv4,
      identity: invalidIdentity, root: root, candidates: [item(good)],
      allowLoopbackForTesting: true), throwsA(startFailure(SharedMediaStartStage.identity)));
    final first = await start(root, [item(good)]);
    addTearDown(first.stop);
    await expectLater(start(root, [item(good)], port: first.pairing.port),
        throwsA(startFailure(SharedMediaStartStage.bind)));
  });

  test(
    'strict private IPv4, independent ephemeral native JCA TLS identities',
    () async {
      for (final host in [
        '0.0.0.0',
        '127.0.0.1',
        '8.8.8.8',
        '::',
        '::1',
        '224.0.0.1',
        '192.168.49.255',
      ]) {
        expect(isSharedMediaPrivateAddress(InternetAddress(host)), false);
      }
      expect(
        isSharedMediaPrivateAddress(InternetAddress('192.168.49.1')),
        true,
      );
      expect(
        isSharedMediaPrivateAddress(
          InternetAddress.loopbackIPv4,
          allowLoopbackForTesting: true,
        ),
        true,
      );
      final a = await identity(), b = await identity();
      expect(a.fingerprint, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(a.fingerprint, isNot(b.fingerprint));
      expect(() => a.consume(), returnsNormally);
      expect(() => a.consume(), throwsStateError);
      final file = await small();
      await expectLater(
        SharedMediaServer.start(
          host: InternetAddress.anyIPv4,
          identity: b,
          root: root,
          candidates: [item(file)],
        ),
        throwsA(startFailure(SharedMediaStartStage.address)),
      );
    },
  );

  test(
    'real pinned TLS, authorization only in header, default library read-only',
    () async {
      final file = await small();
      final server = await start(root, [
        item(file, title: '电影 source-secret'.replaceAll(' source-secret', '')),
      ]);
      addTearDown(server.stop);
      final pair = server.pairing;
      expect(pair.token, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      expect(pair.toJson().keys.toSet(), {
        'v',
        'host',
        'port',
        'fingerprint',
        'token',
      });
      final bad = pinned(pair, fingerprint: '0' * 64);
      addTearDown(() => bad.close(force: true));
      await expectLater(request(bad, pair, '/v1/library'), throwsA(anything));
      final plain = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      addTearDown(() => plain.close(force: true));
      await expectLater(() async {
        final r = await plain.getUrl(
          Uri.parse('http://127.0.0.1:${pair.port}/v1/library'),
        );
        await r.close().timeout(const Duration(seconds: 3));
      }(), throwsA(anything));
      final c = pinned(pair);
      addTearDown(() => c.close(force: true));
      for (final check in [(false, null), (true, 'wrong-token')]) {
        final res = await request(
          c,
          pair,
          '/v1/library',
          auth: check.$1,
          token: check.$2,
        );
        expect(res.statusCode, 401);
        expect(await read(res), isEmpty);
      }
      final query = await request(
        c,
        pair,
        '/v1/library?token=${pair.token}',
        auth: false,
      );
      expect(query.statusCode, 401);
      await query.drain<void>();
      final items = await library(c, pair);
      expect(items, hasLength(1));
      expect(items.single.keys.toSet(), {
        'id',
        'title',
        'episode',
        'size',
        'filename',
      });
      expect(items.single['id'], matches(RegExp(r'^[A-Za-z0-9_-]{22}$')));
      expect(items.single['filename'], 'test.mp4');
      expect(items.single['size'], 256);
      final route = '/v1/media/${items.single['id']}';
      for (final badRoute in [
        '/',
        '/v1/media/%2e%2e/etc/passwd',
        '/v1/media/unknown',
        '$route?x=1',
        '/v1/media/%2Fetc%2Fpasswd',
      ]) {
        final res = await request(c, pair, badRoute);
        expect(res.statusCode, 404, reason: badRoute);
        await res.drain<void>();
      }
      final post = await request(c, pair, route, method: 'PUT');
      expect(post.statusCode, 405);
      await post.drain<void>();
      expect(await file.length(), 256);
    },
  );

  test(
    'HEAD exact length; GET whole or single range with exact 206 and 416',
    () async {
      final file = await small();
      final server = await start(root, [item(file)]);
      addTearDown(server.stop);
      final pair = server.pairing, c = pinned(pair);
      addTearDown(() => c.close(force: true));
      final route = '/v1/media/${(await library(c, pair)).single['id']}';
      final head = await request(
        c,
        pair,
        route,
        method: 'HEAD',
        range: 'bytes=0-3',
      );
      expect(head.statusCode, 200);
      expect(head.contentLength, 256);
      expect(await read(head), isEmpty);
      expect(head.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      final whole = await request(c, pair, route);
      expect(whole.statusCode, 200);
      expect(whole.contentLength, 256);
      expect(await read(whole), List.generate(256, (i) => i));
      for (final row in [
        ('bytes=2-9', 2, 9),
        ('bytes=250-', 250, 255),
        ('bytes=-6', 250, 255),
        ('bytes=254-999', 254, 255),
      ]) {
        final r = await request(c, pair, route, range: row.$1);
        expect(r.statusCode, 206);
        expect(r.contentLength, row.$3 - row.$2 + 1);
        expect(
          r.headers.value(HttpHeaders.contentRangeHeader),
          'bytes ${row.$2}-${row.$3}/256',
        );
        expect(
          await read(r),
          List.generate(row.$3 - row.$2 + 1, (i) => row.$2 + i),
        );
      }
      for (final value in [
        'bytes=256-',
        'bytes=9-2',
        'bytes=0-1,4-5',
        'bytes=-0',
        'bytes=-',
        'items=0-1',
        'bytes=999999999999999999999-',
      ]) {
        final r = await request(c, pair, route, range: value);
        expect(r.statusCode, 416, reason: value);
        expect(r.headers.value(HttpHeaders.contentRangeHeader), 'bytes */256');
        expect(await read(r), isEmpty);
      }
    },
  );

  test('reject path escape, symlinks, partials, stale and revoked download entries', () async {
    final good = await small();
    final outside = await Directory.systemTemp.createTemp('outside-share-');
    addTearDown(() => outside.delete(recursive: true));
    final secret = await File(p.join(outside.path, 'source-secret.mp4'))
        .writeAsBytes([1, 2, 3]);
    final symlink = Link(p.join(root.path, 'link.mp4'));
    await symlink.create(secret.path);
    final dirLink = Link(p.join(root.path, 'folder'));
    await dirLink.create(outside.path);
    final partial = await File(p.join(root.path, 'movie.part.mp4'))
        .writeAsBytes([1]);
    final manifest = await File(p.join(root.path, 'index.m3u8'))
        .writeAsString('#EXTM3U');
    final stale = await File(p.join(root.path, 'stale.mkv')).writeAsBytes([5]);
    var authorized = true;
    final server = await start(root, [
      item(good, authorized: () => authorized),
      item(secret),
      item(File(symlink.path)),
      item(File(p.join(dirLink.path, 'source-secret.mp4'))),
      item(partial),
      item(manifest),
      item(stale, size: 100),
    ]);
    addTearDown(server.stop);
    expect(server.itemCount, 1);
    final pair = server.pairing, c = pinned(pair);
    addTearDown(() => c.close(force: true));
    final route = '/v1/media/${(await library(c, pair)).single['id']}';
    authorized = false;
    expect(await library(c, pair), isEmpty);
    final denied = await request(c, pair, route);
    expect(denied.statusCode, 404);
    await denied.drain<void>();
    authorized = true;
    await good.delete();
    await Link(good.path).create(secret.path);
    final replaced = await request(c, pair, route);
    expect(replaced.statusCode, 404);
    await replaced.drain<void>();
  });

  test(
    'large stream sends bounded chunks and stop revokes old port/token',
    () async {
      final file = File(p.join(root.path, 'large.mkv'));
      final size = 48 * 1024 * 1024;
      final writer = await file.open(mode: FileMode.write);
      await writer.truncate(size);
      await writer.setPosition(size - 3);
      await writer.writeFrom([9, 8, 7]);
      await writer.close();
      final server = await start(root, [item(file, size: size)]);
      addTearDown(server.stop);
      final pair = server.pairing, c = pinned(pair);
      addTearDown(() => c.close(force: true));
      final route = '/v1/media/${(await library(c, pair)).single['id']}';
      final tail = await request(c, pair, route, range: 'bytes=-3');
      expect(await read(tail), [9, 8, 7]);
      var total = 0, maxChunk = 0;
      final whole = await request(c, pair, route);
      await for (final chunk in whole) {
        total += chunk.length;
        maxChunk = max(maxChunk, chunk.length);
      }
      expect(total, size);
      expect(maxChunk, lessThanOrEqualTo(1024 * 1024));
      await server.stop();
      await server.stop();
      expect(server.running, false);
      expect(() => server.pairing, throwsStateError);
      final fresh = await start(root, [item(file)], port: pair.port);
      addTearDown(fresh.stop);
      final newPair = fresh.pairing, c2 = pinned(newPair);
      addTearDown(() => c2.close(force: true));
      expect(newPair.token, isNot(pair.token));
      expect(newPair.fingerprint, isNot(pair.fingerprint));
      final old = await request(c2, newPair, '/v1/library', token: pair.token);
      expect(old.statusCode, 401);
      await old.drain<void>();
    },
  );

  test('stop closes a stream that peer has stopped consuming', () async {
    final file = File(p.join(root.path, 'pending.mkv'));
    final writer = await file.open(mode: FileMode.write);
    await writer.truncate(96 * 1024 * 1024);
    await writer.close();
    final server = await start(root, [item(file)]);
    addTearDown(server.stop);
    final pair = server.pairing, c = pinned(pair);
    addTearDown(() => c.close(force: true));
    final route = '/v1/media/${(await library(c, pair)).single['id']}';
    final res = await request(c, pair, route);
    final first = Completer<void>();
    final sub = res.listen(
      (chunk) {
        if (!first.isCompleted) first.complete();
      },
      onError: (Object _) {},
      cancelOnError: true,
    );
    await first.future.timeout(const Duration(seconds: 5));
    sub.pause();
    await server.stop().timeout(const Duration(seconds: 6));
    expect(server.running, false);
    await sub.cancel();
    final denied = pinned(pair);
    addTearDown(() => denied.close(force: true));
    await expectLater(request(denied, pair, '/v1/library'), throwsA(anything));
  });
  test('real server and player client seek in a sparse 72 GiB file without downloading it', () async {
    // Sparse test only allocates a few filesystem blocks; tests 64-bit offsets,
    // not real radio throughput or actual copying of a 72 GiB movie.
    final file = File(p.join(root.path, 'large-test.mkv'));
    const size = 72 * 1024 * 1024 * 1024;
    final writer = await file.open(mode: FileMode.write);
    await writer.truncate(size);
    await writer.setPosition(size - 4);
    await writer.writeFrom([17, 23, 42, 91]);
    await writer.close();
    final server = await start(root, [item(file, size: size)]);
    addTearDown(server.stop);
    final pair = server.pairing;
    final client = guest.SharedLibraryClient(
      guest.SharedLibraryPairing.fromJson(
        pair.toJson(),
        allowLoopbackForTesting: true,
      ),
    );
    addTearDown(client.close);
    final items = await client.list();
    expect(items.single.size, size);
    expect(items.single.title, '影片');
    final lease = await client.open(items.single);
    addTearDown(lease.close);
    expect(lease.request.source, '_shared');
    expect(lease.url, isNot(contains(pair.token)));
    expect(lease.url, isNot(contains(items.single.id)));
    final player = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => player.close(force: true));
    final req = await player.getUrl(Uri.parse(lease.url));
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=${size - 4}-${size - 1}');
    final res = await req.close();
    expect(res.statusCode, 206);
    expect(
      res.headers.value('content-range'),
      'bytes ${size - 4}-${size - 1}/$size',
    );
    expect(await read(res), [17, 23, 42, 91]);
    await lease.close();
    await server.stop();
    await expectLater(
      client.list(),
      throwsA(isA<guest.SharedLibraryException>()),
    );
  });
  test('same shared lease supports rapid seek cancellation and new exact ranges', () async {
    const size = 7 * 1024 * 1024 * 1024;
    final file = File(p.join(root.path, 'seek-cancel.mkv'));
    final writer = await file.open(mode: FileMode.write);
    await writer.truncate(size);
    final offsets = List.generate(12, (i) => (i + 1) * 512 * 1024 * 1024);
    for (var i = 0; i < offsets.length; i++) {
      await writer.setPosition(offsets[i]);
      await writer.writeFrom([i + 1, 42, 91, 17]);
    }
    await writer.close();
    final server = await start(root, [item(file, size: size)]);
    addTearDown(server.stop);
    final client = guest.SharedLibraryClient(
      guest.SharedLibraryPairing.fromJson(
        server.pairing.toJson(),
        allowLoopbackForTesting: true,
      ),
    );
    addTearDown(client.close);
    final lease = await client.open((await client.list()).single);
    addTearDown(lease.close);
    for (var i = 0; i < offsets.length; i++) {
      final player = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        final req = await player.getUrl(Uri.parse(lease.url));
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=${offsets[i]}-');
        final res = await req.close().timeout(const Duration(seconds: 8));
        expect(res.statusCode, 206, reason: 'seek #${i + 1}');
        final first = await res
            .expand((chunk) => chunk)
            .take(4)
            .toList()
            .timeout(const Duration(seconds: 8));
        expect(first, [i + 1, 42, 91, 17]);
      } finally {
        player.close(force: true);
      }
    }
    final player = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => player.close(force: true));
    final req = await player.getUrl(Uri.parse(lease.url));
    req.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=${offsets.first}-${offsets.first + 3}',
    );
    final res = await req.close().timeout(const Duration(seconds: 8));
    expect(res.statusCode, 206);
    expect(await read(res), [1, 42, 91, 17]);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('A/B/A and reconnect preserve original bytes at sparse 72GiB offsets', () async{
    const size=72*1024*1024*1024;
    Future<File> make(String name,List<int> tail)async{
      final file=File(p.join(root.path,name));
      final writer=await file.open(mode:FileMode.write);
      await writer.truncate(size);await writer.setPosition(size-tail.length);
      await writer.writeFrom(tail);await writer.close();return file;
    }
    final a=await make('original-4k-a.mkv',[1,2,3,4]), b=await make('original-4k-b.mkv',[9,8,7,6]);
    final server=await start(root,[item(a,title:'A',size:size),item(b,title:'B',size:size)]);
    addTearDown(server.stop);
    final pairing=guest.SharedLibraryPairing.fromJson(server.pairing.toJson(),allowLoopbackForTesting:true);
    final player=HttpClient()..findProxy=(_) => 'DIRECT';addTearDown(()=>player.close(force:true));
    Future<void> play(guest.SharedLibraryClient client,guest.SharedLibraryItem film,List<int> bytes)async{
      final lease=await client.open(film);
      try{
        final req=await player.getUrl(Uri.parse(lease.url));req.headers.set(HttpHeaders.rangeHeader,'bytes=${size-4}-${size-1}');
        final res=await req.close();expect(res.statusCode,206);expect(res.headers.value(HttpHeaders.contentRangeHeader),'bytes ${size-4}-${size-1}/$size');expect(await read(res),bytes);
      }finally{await lease.close();}
      await expectLater(player.getUrl(Uri.parse(lease.url)).then((r)=>r.close()),throwsA(anything));
    }
    final client=guest.SharedLibraryClient(pairing);addTearDown(client.close);
    final files=await client.list();final filmA=files.singleWhere((f)=>f.title=='A'),filmB=files.singleWhere((f)=>f.title=='B');
    await play(client,filmA,[1,2,3,4]);await play(client,filmB,[9,8,7,6]);await play(client,filmA,[1,2,3,4]);
    await client.close();final again=guest.SharedLibraryClient(pairing);addTearDown(again.close);
    await play(again,(await again.list()).singleWhere((f)=>f.title=='A'),[1,2,3,4]);
  });

  test('explicit original transfer verifies chunks, pauses, repairs corrupt partial and adopts only complete file', ()async{
    const chunk=guest.SharedLibraryClient.verifiedChunkSize;
    final original=File(p.join(root.path,'transfer-original.mkv'));
    final sourceBytes=Uint8List(chunk*2+31);
    for(var i=0;i<sourceBytes.length;i++){sourceBytes[i]=i%251;}
    await original.writeAsBytes(sourceBytes);
    final server=await start(root,[item(original,size:sourceBytes.length)]);addTearDown(server.stop);
    final pairing=guest.SharedLibraryPairing.fromJson(server.pairing.toJson(),allowLoopbackForTesting:true);
    final client=guest.SharedLibraryClient(pairing);addTearDown(client.close);
    final media=(await client.list()).single;
    final directory=Directory(p.join(root.path,'received'));
    var adopts=0,begin=0,end=0;
    const transfer=OfflineSharedTransfer();
    Future<bool> adopt(String path,String stableId)async{
      expect(offlineShareTransferActive,isTrue);
      expect(stableId,OfflineSharedTransfer.stableId(client,media));
      expect(await File(path).readAsBytes(),sourceBytes);adopts++;return true;
    }
    Future<String> copy(guest.SharedLibraryClient from,guest.SharedLibraryItem file,SharedTransferControl control,{int space=100*1024*1024,bool pause=false})=>transfer.receive(
      client:from,item:file,directory:directory,availableBytes:()async=>space,control:control,
      onProgress:(received,total){expect(total,sourceBytes.length);if(pause&&received==chunk)control.pause();},
      adopt:adopt,beginForeground:()async{begin++;},endForeground:()async{end++;});
    await expectLater(copy(client,media,SharedTransferControl(),space:1),throwsA(isA<guest.SharedLibraryException>()));
    expect(adopts,0);
    await expectLater(copy(client,media,SharedTransferControl(),pause:true),throwsA(isA<SharedTransferPaused>()));
    expect(offlineShareTransferActive,isFalse);expect(adopts,0);
    final id=OfflineSharedTransfer.stableId(client,media);
    final partial=File(p.join(directory.path,'shared-$id.part')),journal=File(p.join(directory.path,'shared-$id.digests'));
    expect(await partial.length(),chunk);expect(await journal.length(),32);
    expect(await File(p.join(directory.path,'shared-$id.mkv')).exists(),isFalse);
    final corrupt=await partial.readAsBytes();corrupt[1]^=1;await partial.writeAsBytes(corrupt);
    await client.close();final again=guest.SharedLibraryClient(pairing);addTearDown(again.close);
    final same=(await again.list()).single;expect(OfflineSharedTransfer.stableId(again,same),id);
    final path=await copy(again,same,SharedTransferControl());
    expect(adopts,1);expect(begin,end);expect(await File(path).length(),sourceBytes.length);
    expect(await original.readAsBytes(),sourceBytes);expect(await partial.exists(),isFalse);expect(await journal.exists(),isFalse);
  });

  test('new TLS session resumes only after bounded proof without retransmitting existing media', () async {
    const chunk = guest.SharedLibraryClient.verifiedChunkSize;
    const kept = chunk * 9;
    final bytes = Uint8List(chunk * 10 + 31);
    for (var i=0;i<bytes.length;i++) { bytes[i]=i%251; }
    final source = await File(p.join(root.path, 'reconnect.mkv')).writeAsBytes(bytes);
    final directory = Directory(p.join(root.path, 'received'));
    final key = List<int>.generate(32, (i) => i + 1);
    final first = await start(root, [item(source,groupKey:'explicit-private-series')], resumeKey: key);
    addTearDown(first.stop);
    CountingSharedClient connect(SharedMediaServer server) => CountingSharedClient(
      guest.SharedLibraryPairing.fromJson(server.pairing.toJson(), allowLoopbackForTesting: true));
    final a = connect(first); addTearDown(a.close);
    final old = (await a.list()).single;
    expect(old.resumeId, matches(RegExp(r'^[0-9a-f]{64}$')));
    final control = SharedTransferControl();
    const transfer = OfflineSharedTransfer();
    Future<String> copy(CountingSharedClient client, guest.SharedLibraryItem media,
        SharedTransferControl c, {bool pause = false}) => transfer.receive(
      client: client, item: media, directory: directory,
      availableBytes: () async => 100 * 1024 * 1024, control: c,
      onProgress: (received, _) { if (pause && received == kept) c.pause(); },
      adopt: (path, _) async { expect(await File(path).readAsBytes(), bytes); return true; });
    await expectLater(copy(a, old, control, pause: true), throwsA(isA<SharedTransferPaused>()));
    final id = OfflineSharedTransfer.stableId(a, old);
    final oldPartial = File(p.join(directory.path, 'shared-$id.part'));
    expect(await oldPartial.length(), kept);
    await a.close(); await first.stop();

    final second = await start(root, [item(source,groupKey:'explicit-private-series')], resumeKey: key);
    addTearDown(second.stop);
    final b = connect(second); addTearDown(b.close);
    final fresh = (await b.list()).single;
    expect(fresh.id, isNot(old.id));
    expect(b.pairing.fingerprint, isNot(a.pairing.fingerprint));
    expect(fresh.resumeId, old.resumeId);
    expect(fresh.resumeRevision, old.resumeRevision);
    expect(guest.sharedHistoryIdentity(b,fresh),guest.sharedHistoryIdentity(a,old));
    expect(fresh.group, isNot(old.group));
    expect(fresh.resumeGroup, old.resumeGroup);
    expect(fresh.resumeGroup, isNotNull);
    expect(guest.sharedImportGroupIdentity(b,fresh),guest.sharedImportGroupIdentity(a,old));
    expect(fresh.resumeGroup,isNot(contains('explicit-private-series')));
    expect(OfflineSharedTransfer.stableId(b, fresh), id);
    final digest = await b.readPrefixDigest(fresh, 0, chunk);
    expect(digest, sha256.convert(sha256.convert(bytes.sublist(0, chunk)).bytes).toString());
    await expectLater(b.readPrefixDigest(fresh, 1, chunk), throwsA(isA<guest.SharedLibraryException>()));
    b.proofRanges.clear();
    final result = await copy(b, fresh, SharedTransferControl());
    expect(b.proofRanges, [(0, chunk * 8), (chunk * 8, chunk)]);
    expect(b.lengths.fold<int>(0, (sum, n) => sum + n), bytes.length - kept);
    expect(await File(result).readAsBytes(), bytes);
    expect(await oldPartial.exists(), isFalse);
  });

  test('72 GiB sparse file digest proof and verified range use exact 64-bit offsets', () async {
    const offset=72*1024*1024*1024, count=31;
    final payload=List<int>.generate(count,(i)=>i+1);
    final source=File(p.join(root.path,'large-resume.mkv'));
    final out=await source.open(mode:FileMode.write);
    try {await out.truncate(offset+count);await out.setPosition(offset);await out.writeFrom(payload);}
    finally {await out.close();}
    final server=await start(root,[item(source)],resumeKey:List<int>.filled(32,7));
    addTearDown(server.stop);
    final c=guest.SharedLibraryClient(guest.SharedLibraryPairing.fromJson(
      server.pairing.toJson(),allowLoopbackForTesting:true));
    addTearDown(c.close);
    final media=(await c.list()).single;
    expect(media.size,offset+count);
    expect(await c.readPrefixDigest(media,offset,count),
      sha256.convert(sha256.convert(payload).bytes).toString());
    expect(await c.readVerifiedChunk(media,offset,count),payload);
  });

  test('changed source revision or same-revision altered bytes never erase partial', () async {
    const chunk = guest.SharedLibraryClient.verifiedChunkSize;
    final source = File(p.join(root.path, 'changed.mkv'));
    final bytes = Uint8List(chunk + 123)..fillRange(0, chunk + 123, 7);
    final originalTime = DateTime.utc(2025, 1, 1);
    await source.writeAsBytes(bytes); await source.setLastModified(originalTime);
    final key = List<int>.filled(32, 6);
    final directory = Directory(p.join(root.path, 'received'));
    final hostGovernor = DownloadBandwidthGovernor();
    addTearDown(hostGovernor.dispose);
    Future<(SharedMediaServer, CountingSharedClient, guest.SharedLibraryItem)> session() async {
      final server = await start(root, [item(source)], resumeKey: key, bandwidth: hostGovernor);
      addTearDown(server.stop);
      final client = CountingSharedClient(guest.SharedLibraryPairing.fromJson(
        server.pairing.toJson(), allowLoopbackForTesting: true));
      addTearDown(client.close);
      return (server, client, (await client.list()).single);
    }
    const transfer = OfflineSharedTransfer();
    Future<String> copy(CountingSharedClient client, guest.SharedLibraryItem media, SharedTransferControl control, {bool pause = false}) => transfer.receive(
      client: client, item: media, directory: directory,
      availableBytes: () async => 100 * 1024 * 1024, control: control,
      onProgress: (n, _) { if (pause && n == chunk) control.pause(); },
      adopt: (_, __) async { fail('must never adopt a changed source'); });
    final (server, a, old) = await session();
    await expectLater(copy(a, old, SharedTransferControl(), pause: true), throwsA(isA<SharedTransferPaused>()));
    await a.close(); await server.stop();
    final id = OfflineSharedTransfer.stableId(a, old);
    final part = File(p.join(directory.path,'shared-$id.part'));
    final journal = File(p.join(directory.path,'shared-$id.digests'));
    final before = await part.readAsBytes(), hashBefore = await journal.readAsBytes();
    await source.setLastModified(DateTime.utc(2025, 2, 1));
    final (changed, b, newer) = await session();
    expect(newer.resumeId, old.resumeId);
    expect(newer.resumeRevision, isNot(old.resumeRevision));
    expect(guest.sharedHistoryIdentity(b,newer),isNot(guest.sharedHistoryIdentity(a,old)));
    await expectLater(copy(b, newer, SharedTransferControl()), throwsA(isA<guest.SharedLibraryException>()));
    expect(b.lengths, isEmpty);
    await b.close(); await changed.stop();
    bytes[0] = 8; await source.writeAsBytes(bytes); await source.setLastModified(originalTime);
    final (_, c, disguised) = await session();
    expect(disguised.resumeRevision, old.resumeRevision);
    final hostOwner = Object(); demand(hostGovernor, hostOwner);
    await expectLater(c.readPrefixDigest(disguised, 0, chunk),
        throwsA(isA<guest.SharedTransferDeferred>()));
    hostGovernor.remove(hostOwner);
    await expectLater(copy(c, disguised, SharedTransferControl()), throwsA(isA<guest.SharedLibraryException>()));
    expect(c.lengths, isEmpty);
    expect(await part.readAsBytes(), before);
    expect(await journal.readAsBytes(), hashBefore);
    expect(await transfer.clearIncomplete(directory), 1);
    expect(await part.exists(), isFalse);
    expect(await journal.exists(), isFalse);
    expect(await File(p.join(directory.path,'shared-$id.revision')).exists(), isFalse);
  });

  test('failed adoption leaves verified original for retry', ()async{
    final file=File(p.join(root.path,'transfer-small.mp4'));
    final bytes=Uint8List.fromList(List.generate(12345,(i)=>i%255));await file.writeAsBytes(bytes);
    final server=await start(root,[item(file,size:bytes.length)]);addTearDown(server.stop);
    final client=guest.SharedLibraryClient(guest.SharedLibraryPairing.fromJson(server.pairing.toJson(),allowLoopbackForTesting:true));addTearDown(client.close);
    final media=(await client.list()).single;final directory=Directory(p.join(root.path,'receiver'));var attempts=0;
    Future<String> copy()=>const OfflineSharedTransfer().receive(client:client,item:media,directory:directory,availableBytes:()async=>100*1024*1024,
      control:SharedTransferControl(),onProgress:(_,__){},adopt:(path,_)async{attempts++;expect(await File(path).readAsBytes(),bytes);return attempts==2;});
    await expectLater(copy(),throwsA(isA<guest.SharedLibraryException>()));
    expect(offlineShareTransferActive,isFalse);
    final path=await copy();expect(attempts,2);expect(await File(path).readAsBytes(),bytes);
  });

  test('explicit cleanup removes only unfinished opaque partials and journals', ()async{
    final directory=await Directory(p.join(root.path,'cleanup')).create();
    final stale='shared-'+List.filled(64,'a').join(),completed='shared-'+List.filled(64,'b').join(),linked='shared-'+List.filled(64,'c').join();
    Future<File> make(String name,int length)async=>File(p.join(directory.path,name)).writeAsBytes(List.filled(length,1));
    final part=await make('$stale.part',111),journal=await make('$stale.digests',32);
    final finalFile=await make('$completed.mkv',222), finalPart=await make('$completed.part',3),finalJournal=await make('$completed.digests',32),normal=await make('normal-download.part',99);
    final link=await Link(p.join(directory.path,'$linked.part')).create(finalFile.path);
    const transfer=OfflineSharedTransfer();
    final summary=await transfer.incompleteSummary(directory);
    expect(summary.count,1);expect(summary.bytes,143);expect(await transfer.clearIncomplete(directory),1);
    expect(await part.exists(),isFalse);expect(await journal.exists(),isFalse);
    expect(await finalFile.length(),222);expect(await finalPart.exists(),isTrue);expect(await finalJournal.exists(),isTrue);expect(await normal.exists(),isTrue);expect(await link.exists(),isTrue);
    expect(await transfer.clearIncomplete(directory),0);
  });

  test('real shared playback remains available while original transfer waits for guest and host playback', ()async{
    final source=File(p.join(root.path,'concurrent.mkv'));
    final bytes=Uint8List.fromList(List.generate(300*1024,(i)=>i%251));await source.writeAsBytes(bytes);
    final hostGovernor=DownloadBandwidthGovernor(),guestGovernor=DownloadBandwidthGovernor();
    final hostOwner=Object(),guestOwner=Object();demand(hostGovernor,hostOwner);demand(guestGovernor,guestOwner);
    addTearDown(hostGovernor.dispose);addTearDown(guestGovernor.dispose);
    final server=await start(root,[item(source,size:bytes.length)],bandwidth:hostGovernor);addTearDown(server.stop);
    final client=CountingSharedClient(guest.SharedLibraryPairing.fromJson(server.pairing.toJson(),allowLoopbackForTesting:true));addTearDown(client.close);
    final media=(await client.list()).single;final directory=Directory(p.join(root.path,'concurrent-received'));
    final waiting=<String>[];var adopted=false;final control=SharedTransferControl();
    final receive=const OfflineSharedTransfer().receive(client:client,item:media,directory:directory,availableBytes:()async=>100*1024*1024,control:control,
      bandwidth:guestGovernor,onWaiting:waiting.add,onProgress:(_,__){},adopt:(path,_)async{expect(await File(path).readAsBytes(),bytes);adopted=true;return true;});
    await Future<void>.delayed(const Duration(milliseconds:350));
    expect(client.lengths,isEmpty);expect(waiting,contains('本机播放优先，等待缓冲'));expect(adopted,isFalse);
    final lease=await client.open(media);addTearDown(lease.close);
    final player=HttpClient()..findProxy=(_) => 'DIRECT';addTearDown(()=>player.close(force:true));
    final req=await player.getUrl(Uri.parse(lease.url));req.headers.set(HttpHeaders.rangeHeader,'bytes=11-4096');final response=await req.close();
    expect(response.statusCode,206);expect(await read(response),bytes.sublist(11,4097));
    guestGovernor.remove(guestOwner);
    for(var i=0;i<30&&!waiting.contains('对方播放优先，等待接收');i++)await Future<void>.delayed(const Duration(milliseconds:50));
    expect(waiting,contains('对方播放优先，等待接收'));expect(adopted,isFalse);expect(client.lengths,isNotEmpty);
    final req2=await player.getUrl(Uri.parse(lease.url));req2.headers.set(HttpHeaders.rangeHeader,'bytes=100-199');expect(await read(await req2.close()),bytes.sublist(100,200));
    hostGovernor.remove(hostOwner);final path=await receive.timeout(const Duration(seconds:12));
    expect(adopted,isTrue);expect(await File(path).readAsBytes(),bytes);expect(offlineShareTransferActive,isFalse);
    await lease.close();
  });

  test('active playback uses small ranges and held transfer can cancel without request',()async{
    final source=File(p.join(root.path,'priority-subranges.mp4'));
    final bytes=Uint8List.fromList(List.generate(350*1024,(i)=>i%253));await source.writeAsBytes(bytes);
    final server=await start(root,[item(source,size:bytes.length)]);addTearDown(server.stop);
    final client=CountingSharedClient(guest.SharedLibraryPairing.fromJson(server.pairing.toJson(),allowLoopbackForTesting:true));addTearDown(client.close);
    final media=(await client.list()).single;
    final clock=Stopwatch()..start();var extra=0;final governor=DownloadBandwidthGovernor(nowMicroseconds:()=>clock.elapsedMicroseconds+extra);addTearDown(governor.dispose);
    final owner=Object();demand(governor,owner);final control=SharedTransferControl();final directory=Directory(p.join(root.path,'priority-received'));
    Future<String> transfer(SharedTransferControl c)=>const OfflineSharedTransfer().receive(client:client,item:media,directory:directory,availableBytes:()async=>100*1024*1024,control:c,bandwidth:governor,onProgress:(_,__){},
      adopt:(path,_)async{expect(await File(path).readAsBytes(),bytes);return true;});
    final cancelled=transfer(control);await Future<void>.delayed(const Duration(milliseconds:250));expect(client.lengths,isEmpty);
    control.pause();await expectLater(cancelled.timeout(const Duration(seconds:2)),throwsA(isA<SharedTransferPaused>()));expect(client.lengths,isEmpty);
    demand(governor,owner,stalled:false);extra=2000000;demand(governor,owner,stalled:false);
    expect(governor.policy.hold,isFalse);expect(governor.policy.bytesPerSecond,isNotNull);
    await transfer(SharedTransferControl()).timeout(const Duration(seconds:12));
    expect(client.lengths.length,greaterThan(1));expect(client.lengths.every((l)=>l<=128*1024),isTrue);expect(client.lengths.reduce((a,b)=>a+b),bytes.length);
  });


  test('synthetic silent 4K A/B/A seeks decode the same frames through the TLS shared proxy', () async {
    ProcessResult encoders;
    try {
      encoders=await Process.run('ffmpeg',['-hide_banner','-encoders']);
    } on ProcessException {
      markTestSkipped('FFmpeg unavailable; no 4K decoder claim');return;
    }
    if(encoders.exitCode!=0||!encoders.stdout.toString().contains('libx264')){
      markTestSkipped('libx264 unavailable; no 4K decoder claim');return;
    }
    Future<ProcessResult> ff(List<String> args) async {
      final r=await Process.run('ffmpeg',['-hide_banner','-loglevel','error',...args])
          .timeout(const Duration(seconds:80));
      // Do not print a temporary playback capability URL in error output.
      expect(r.exitCode,0,reason:'synthetic FFmpeg operation');
      return r;
    }
    Future<String> decode(String input,String at) async {
      final r=await ff(['-threads','2','-ss',at,'-i',input,'-map','0:v:0',
        '-an','-t','0.5','-f','framemd5','-']);
      final rows=r.stdout.toString().split('\n')
          .where((l)=>l.isNotEmpty&&!l.startsWith('#')).toList();
      expect(rows.length,12);
      return rows.map((l)=>l.split(',').last.trim()).join('\n');
    }
    final a=File(p.join(root.path,'synthetic-a.mp4'));
    final b=File(p.join(root.path,'synthetic-b.mp4'));
    for(final (file,filter) in [(a,'testsrc2=size=3840x2160:rate=24'),
      (b,'testsrc2=size=3840x2160:rate=24,hue=h=90')]){
      await ff(['-f','lavfi','-i',filter,'-an','-t','3','-c:v','libx264',
        '-threads','2','-preset','ultrafast','-crf','12','-g','24',
        '-pix_fmt','yuv420p','-movflags','+faststart',file.path]);
    }
    final expectedA=await decode(a.path,'1.0'),expectedB=await decode(b.path,'1.5'),
       expectedA2=await decode(a.path,'2.0');
    expect(expectedA,isNot(expectedB));
    final server=await start(root,[item(a,title:'A'),item(b,title:'B')]);
    addTearDown(server.stop);
    final c=guest.SharedLibraryClient(guest.SharedLibraryPairing.fromJson(
      server.pairing.toJson(),allowLoopbackForTesting:true));
    addTearDown(c.close);
    final items=await c.list(),first=items.singleWhere((i)=>i.title=='A'),second=items.singleWhere((i)=>i.title=='B');
    for(final (media,where,expected) in [(first,'1.0',expectedA),(second,'1.5',expectedB),(first,'2.0',expectedA2)]){
      final lease=await c.open(media);
      try{expect(await decode(lease.url,where),expected);}finally{await lease.close();}
    }
  },timeout:const Timeout(Duration(minutes:4)));
}
