import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/pages/download/offline_share_page.dart';
import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:baka/services/offline_share/offline_pairing_control.dart';
import 'package:baka/services/offline_share/offline_pairing_roles.dart';
import 'package:baka/services/shared_media/shared_media_server.dart' as media;
import 'package:baka/services/offline_share/offline_share_invite.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:baka/sharing/shared_library_client.dart';
import 'package:baka/services/offline_share/offline_shared_transfer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _ReceivingClient extends SharedLibraryClient {
  _ReceivingClient(super.pairing, {this.gate});
  final Completer<void>? gate;
  final bytes = Uint8List.fromList(List.generate(32, (i) => i));
  int requests = 0;
  static const media = SharedLibraryItem(
    id: 'fixture-media-12345',
    title: '共享影片示例',
    episode: '第 1 集',
    size: 32,
    filename: 'sample.mkv',
  );
  @override
  Future<List<SharedLibraryItem>> list() async => [media];
  @override
  Future<Uint8List> readVerifiedChunk(
    SharedLibraryItem item,
    int offset,
    int length,
  ) async {
    requests++;
    await gate?.future;
    return bytes.sublist(offset, offset + length);
  }
}

class _ImportFixture extends DownloadService {
  _ImportFixture(this.directory, this.expected);
  final Directory directory;
  final Uint8List expected;
  int imports = 0;
  @override
  Future<void> init() async {}
  @override
  Future<Directory> sharedImportDirectory() async => directory;
  @override
  Future<bool> importVerifiedSharedFile({
    required String path,
    required String stableId,
    required String title,
    String? episode,
    int? season,
    String? groupIdentity,
  }) async {
    expect(offlineShareTransferActive, isTrue);
    expect(File(path).readAsBytesSync(), expected);
    expect(title, '共享影片示例');
    expect(stableId.length, 64);
    imports++;
    return true;
  }
}

class _PairControl extends OfflinePairingControlClient {
  _PairControl(super.invite);
  bool remoteConfirmed = false, localConfirmed = false;
  OfflineMediaRole? selection;
  int revision = 1;
  final calls = <String>[];
  @override
  bool get canReceive =>
      selection == OfflineMediaRole.receive &&
      localConfirmed &&
      remoteConfirmed;
  @override
  bool get canProvide => false;
  @override
  Future<Map<String, dynamic>> call(
    String op, {
    int? revision,
    OfflineMediaRole? role,
    media.SharedMediaPairing? descriptor,
  }) async {
    calls.add(op);
    if (op == 'choose') {
      expect(revision, this.revision);
      selection = role;
      this.revision++;
      localConfirmed = false;
    }
    if (op == 'confirm') {
      expect(revision, this.revision);
      localConfirmed = true;
    }
    return {
      'state': canReceive
          ? 'ready'
          : selection == null
          ? 'waiting'
          : 'confirming',
      'revision': this.revision,
      'code': '123456',
      'local': 'provide',
      'remote': selection?.name,
      'localConfirmed': remoteConfirmed,
      'remoteConfirmed': localConfirmed,
    };
  }

  @override
  media.SharedMediaPairing? receivedMedia(Map<String, dynamic> response) =>
      canReceive
      ? media.SharedMediaPairing(
          host: invite.host,
          port: 43212,
          fingerprint: List.filled(64, 'b').join(),
          token: List.filled(43, 'c').join(),
        )
      : null;
}

void main() {
  testWidgets(
    'location-blocked host can retry explicitly without scanning or touching downloads',
    (tester) async {
      final events = StreamController<Object?>.broadcast();
      final calls = <String>[];
      var revision = 0;
      var location = false;
      Map<String, Object?> state({
        String phase = 'idle',
        String role = 'none',
        String? error,
      }) => {
        'revision': ++revision,
        'phase': phase,
        'role': role,
        'supported': true,
        'wifiEnabled': true,
        'permissionGranted': true,
        'notificationPermissionGranted': true,
        'locationEnabled': location,
        'foregroundActive': false,
        'groupFormed': false,
        'errorCode': error,
      };
      final p2p = OfflineP2p.testing(
        invoke: (method, args) async {
          calls.add(method);
          if (method == 'createGroup')
            return location
                ? state(phase: 'creating', role: 'host')
                : state(phase: 'error', error: 'locationDisabled');
          return state();
        },
        nativeEvents: events.stream,
      );
      addTearDown(() async {
        await p2p.dispose(disconnectSession: false);
        await events.close();
      });
      await tester.pumpWidget(MaterialApp(home: OfflineSharePage(p2p: p2p)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('显示我的共享二维码'));
      await tester.pumpAndSettle();
      expect(find.textContaining('请打开系统位置信息'), findsOneWidget);
      expect(find.text('配对尚未启动'), findsOneWidget);
      expect(calls.where((v) => v == 'createGroup').length, 1);
      location = true;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.textContaining('请打开系统位置信息'), findsNothing);
      expect(find.text('正在准备安全配对'), findsOneWidget);
      expect(calls.where((v) => v == 'createGroup').length, 2);
      expect(calls, isNot(contains('discoverPeers')));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'v2 role confirmation gates media; scan direction does not auto-read files',
    (tester) async {
      final events = StreamController<Object?>.broadcast();
      final calls = <String>[];
      var rev = 0;
      Map<String, Object?> state(String phase) => {
        'revision': ++rev,
        'phase': phase,
        'role': phase == 'idle' ? 'none' : 'guest',
        'supported': true,
        'wifiEnabled': true,
        'permissionGranted': true,
        'notificationPermissionGranted': true,
        'locationEnabled': true,
        'groupFormed': phase == 'connected',
        'isGroupOwner': false,
        'groupOwnerAddress': phase == 'connected' ? '192.168.49.1' : null,
        'localAddress': phase == 'connected' ? '192.168.49.2' : null,
        'peers': [
          {'name': '测试手机', 'address': '02:11:22:33:44:55', 'status': 3},
        ],
      };
      final p2p = OfflineP2p.testing(
        invoke: (method, args) async {
          calls.add(method);
          return switch (method) {
            'discoverPeers' => state('discovering'),
            'connect' => state('connected'),
            _ => state('idle'),
          };
        },
        nativeEvents: events.stream,
      );
      final qr = jsonEncode({
        'v': 2,
        'kind': 'baka-local-pair-v2',
        'host': '192.168.49.1',
        'port': 43211,
        'fingerprint': List.filled(64, 'a').join(),
        'token': List.filled(43, 't').join(),
        'peerHint': '02:11:22:33:44:55',
      });
      _PairControl? control;
      var mediaOpens = 0;
      addTearDown(() async {
        await p2p.dispose(disconnectSession: false);
        await events.close();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineSharePage(
            p2p: p2p,
            startScanning: true,
            scanCodeOverride: () async => qr,
            controlClientFactory: (invite) => control = _PairControl(invite),
            clientFactory: (pairing) {
              mediaOpens++;
              return _ReceivingClient(pairing);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('123456'), findsOneWidget);
      expect(mediaOpens, 0);
      expect(control!.calls, contains('join'));
      await tester.tap(find.text('观看 / 接收影片'));
      await tester.pumpAndSettle();
      expect(mediaOpens, 0);
      await tester.tap(find.text('确认连接'));
      await tester.pumpAndSettle();
      expect(mediaOpens, 0);
      expect(find.text('本机已确认，等待对方'), findsOneWidget);
      control!.remoteConfirmed = true;
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(mediaOpens, 1);
      expect(find.text('共享影片示例'), findsOneWidget);
      expect(calls, isNot(contains('beginReceive')));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final clips = <String>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clips.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.tap(find.byTooltip('复制共享诊断'));
      await tester.pumpAndSettle();
      expect(clips, hasLength(1));
      expect(clips.single, contains('libraryReady count=1'));
      expect(clips.single, isNot(contains('共享影片示例')));
      expect(clips.single, isNot(contains('sample.mkv')));
      expect(clips.single, isNot(contains(List.filled(43, 't').join())));
      expect(clips.single, isNot(contains('02:11:22:33:44:55')));
      await tester.tap(find.text('断开连接'));
      await tester.pumpAndSettle();
      expect(calls.last, 'disconnect');
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'offline guest discovers only after explicit action, waits for P2P handshake, and disconnects',
    (tester) async {
      final events = StreamController<Object?>.broadcast();
      final calls = <String>[];
      var revision = 0;
      var granted = false;
      Map<String, Object?> snapshot({
        String phase = 'idle',
        String role = 'none',
        bool connected = false,
        bool peers = false,
      }) => {
        'revision': ++revision,
        'phase': phase,
        'role': role,
        'supported': true,
        'wifiEnabled': true,
        'permissionGranted': granted,
        'locationEnabled': true,
        'notificationPermissionGranted': true,
        'foregroundActive': false,
        'discoveryActive': peers,
        'groupFormed': connected,
        'isGroupOwner': false,
        'groupOwnerAddress': connected ? '192.168.49.1' : null,
        'peers': peers
            ? [
                {'name': '一加测试手机', 'address': '02:11:22:33:44:55', 'status': 3},
              ]
            : const [],
      };
      final p2p = OfflineP2p.testing(
        invoke: (method, args) async {
          calls.add(method);
          switch (method) {
            case 'requestPermissions':
              granted = true;
              return snapshot();
            case 'discoverPeers':
              return snapshot(phase: 'discovering', role: 'guest', peers: true);
            case 'connect':
              expect(args?['deviceAddress'], '02:11:22:33:44:55');
              return snapshot(phase: 'connecting', role: 'guest', peers: true);
            default:
              return snapshot();
          }
        },
        nativeEvents: events.stream,
      );
      addTearDown(() async {
        await p2p.dispose(disconnectSession: false);
        await events.close();
      });
      await tester.pumpWidget(MaterialApp(home: OfflineSharePage(p2p: p2p)));
      await tester.pumpAndSettle();
      expect(calls, ['refresh']);
      expect(find.text('显示我的共享二维码'), findsOneWidget);
      expect(find.text('手动连接附近设备'), findsOneWidget);
      await tester.tap(find.text('手动连接附近设备'));
      await tester.pumpAndSettle();
      expect(calls, [
        'refresh',
        'refresh',
        'requestPermissions',
        'discoverPeers',
      ]);
      expect(find.text('一加测试手机'), findsOneWidget);
      await tester.tap(find.text('一加测试手机'));
      await tester.pump();
      expect(find.text('扫描对方的共享二维码'), findsNothing);
      events.add(snapshot(phase: 'connected', role: 'guest', connected: true));
      await tester.pumpAndSettle();
      expect(find.text('扫描对方的共享二维码'), findsOneWidget);
      await tester.tap(find.text('断开连接'));
      await tester.pumpAndSettle();
      expect(calls.last, 'disconnect');
      expect(find.text('手动连接附近设备'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'QR-first discovers exact current peer, refuses wrong group and retries manually',
    (tester) async {
      final events = StreamController<Object?>.broadcast();
      final calls = <String>[];
      var revision = 0;
      const address = '02:11:22:33:44:55';
      final pin = List.filled(64, 'a').join();
      final qr = jsonEncode({
        'v': 1,
        'host': '192.168.49.1',
        'port': 49222,
        'fingerprint': pin,
        'token': List.filled(43, 't').join(),
        'peerHint': '02:00:00:00:00:00',
      });
      Map<String, Object?> state(String phase, {String? hint, String? owner}) =>
          {
            'revision': ++revision,
            'phase': phase,
            'role': phase == 'idle' ? 'none' : 'guest',
            'supported': true,
            'wifiEnabled': true,
            'permissionGranted': true,
            'locationEnabled': true,
            'notificationPermissionGranted': true,
            'discoveryActive': phase == 'discovering',
            'groupFormed': owner != null,
            'isGroupOwner': false,
            'groupOwnerAddress': owner,
            'pairingPeerAddress': hint,
            'peers': [
              {'name': '相同的手机名', 'address': '02:22:33:44:55:66', 'status': 3},
              {'name': '相同的手机名', 'address': address, 'status': 3},
            ],
          };
      final p2p = OfflineP2p.testing(
        invoke: (method, args) async {
          calls.add(method);
          if (method == 'discoverPeers') {
            expect(args?['pairingNonce'], pin.substring(0, 32));
            return state('discovering');
          }
          if (method == 'connect') {
            expect(args?['deviceAddress'], address);
            return state('connecting');
          }
          return state('idle');
        },
        nativeEvents: events.stream,
      );
      addTearDown(() async {
        await p2p.dispose(disconnectSession: false);
        await events.close();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineSharePage(
            p2p: p2p,
            startScanning: true,
            scanCodeOverride: () async => qr,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, contains('discoverPeers'));
      expect(calls, isNot(contains('connect')));
      events.add(state('discovering', hint: address));
      await tester.pump();
      await tester.pump();
      expect(calls.where((c) => c == 'connect'), hasLength(1));
      events.add(state('connected', owner: '192.168.49.2'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(calls.last, 'disconnect');
      await tester.tap(find.text('重新搜索附近设备'));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c == 'discoverPeers'), hasLength(2));
      expect(calls.where((c) => c == 'connect'), hasLength(1));
      await tester.tap(find.text('断开连接'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );

  test('old QR and current hints validated without exposing credentials', () {
    final pin = List.filled(64, 'b').join();
    final json = {
      'v': 1,
      'host': '192.168.49.1',
      'port': 43211,
      'fingerprint': pin,
      'token': List.filled(43, 's').join(),
    };
    final old = OfflineShareInvite.parse(jsonEncode(json));
    expect(old.peerHint, isNull);
    expect(old.nonce, pin.substring(0, 32));
    final current = OfflineShareInvite.parse(
      OfflineShareInvite.encode(json, '02:11:22:33:44:55'),
    );
    expect(current.peerHint, '02:11:22:33:44:55');
    expect(current.toString(), isNot(contains(pin)));
    expect(
      current.acceptsConnectedGroup(
        const OfflineP2pState(
          groupFormed: true,
          groupOwnerAddress: '192.168.49.1',
        ),
      ),
      isFalse,
    );
    expect(
      () => OfflineShareInvite.parse(jsonEncode({...json, 'host': '8.8.8.8'})),
      throwsA(anything),
    );
    expect(OfflineShareInvite.validPeerAddress('ff:ff:ff:ff:ff:ff'), isNull);
  });

  testWidgets(
    'explicit receive only; notification pauses transfer without disconnect, then completes',
    (tester) async {
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('baka-receive-ui'),
      ))!;
      final events = StreamController<Object?>.broadcast();
      final calls = <String>[];
      var revision = 0, receiveStopRevision = 0;
      final pin = List.filled(64, 'c').join();
      final qr = jsonEncode({
        'v': 1,
        'host': '192.168.49.1',
        'port': 43211,
        'fingerprint': pin,
        'token': List.filled(43, 't').join(),
        'peerHint': '02:11:22:33:44:55',
      });
      Map<String, Object?> state(String phase, {bool foreground = false}) => {
        'revision': ++revision,
        'phase': phase,
        'role': phase == 'idle' ? 'none' : 'guest',
        'supported': true,
        'wifiEnabled': true,
        'permissionGranted': true,
        'notificationPermissionGranted': true,
        'locationEnabled': true,
        'groupFormed': phase == 'connected',
        'isGroupOwner': false,
        'groupOwnerAddress': phase == 'connected' ? '192.168.49.1' : null,
        'foregroundActive': foreground,
        'receiveStopRevision': receiveStopRevision,
        'peers': [
          {'name': '测试手机', 'address': '02:11:22:33:44:55', 'status': 3},
        ],
      };
      final p2p = OfflineP2p.testing(
        invoke: (method, args) async {
          calls.add(method);
          switch (method) {
            case 'discoverPeers':
              return state('discovering');
            case 'connect':
              return state('connected');
            case 'beginReceive':
              return state('connected', foreground: true);
            case 'endReceive':
              return state('connected');
            case 'availableBytes':
              return 100 * 1024 * 1024;
            default:
              return state('idle');
          }
        },
        nativeEvents: events.stream,
      );
      final importer = _ImportFixture(
        dir,
        Uint8List.fromList(List.generate(32, (i) => i)),
      );
      _ReceivingClient? client;
      final gate = Completer<void>();
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: OfflineSharePage(
              p2p: p2p,
              startScanning: true,
              scanCodeOverride: () async => qr,
              clientFactory: (pairing) =>
                  client = _ReceivingClient(pairing, gate: gate),
              downloadServiceOverride: importer,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('共享影片示例'), findsOneWidget);
        expect(client!.requests, 0);
        expect(importer.imports, 0);
        expect(calls, isNot(contains('beginReceive')));
        await tester.tap(find.byTooltip('接收完整原文件'));
        await tester.pump();
        for (var i = 0; i < 150 && client!.requests == 0; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(client!.requests, 1);
        expect(offlineShareTransferActive, isTrue);
        expect(importer.imports, 0);
        final tile = find.ancestor(
          of: find.text('共享影片示例'),
          matching: find.byType(ListTile),
        );
        expect(tester.widget<ListTile>(tile).onTap, isNotNull);
        receiveStopRevision++;
        events.add(state('connected'));
        await tester.pump();
        gate.complete();
        for (var i = 0; i < 150 && offlineShareTransferActive; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        await tester.pumpAndSettle();
        expect(importer.imports, 0);
        expect(p2p.state.guestConnected, isTrue);
        expect(calls, isNot(contains('disconnect')));
        expect(tester.widget<ListTile>(tile).onTap, isNotNull);
        expect(find.textContaining('已暂停'), findsOneWidget);
        await tester.tap(find.byTooltip('接收完整原文件'));
        await tester.pump();
        for (
          var i = 0;
          i < 150 && (importer.imports == 0 || offlineShareTransferActive);
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        await tester.pumpAndSettle();
        expect(importer.imports, 1);
        expect(client!.requests, 2);
        expect(
          calls,
          containsAllInOrder(['beginReceive', 'availableBytes', 'endReceive']),
        );
        expect(find.byTooltip('已接收到缓存'), findsOneWidget);
        expect(offlineShareTransferActive, isFalse);
      } finally {
        if (!gate.isCompleted) gate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        addTearDown(() async {
          await p2p.dispose(disconnectSession: false);
          await events.close();
          try {
            dir.deleteSync(recursive: true);
          } catch (_) {}
        });
      }
    },
  );
}
