import 'dart:async';

import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> raw(
  int revision,
  String phase, {
  String role = 'none',
  bool group = false,
  bool owner = false,
  String? address,
  List<Map<String, Object?>> peers = const [],
  String? error,
  bool permission = true,
}) => {
  'revision': revision,
  'phase': phase,
  'role': role,
  'supported': true,
  'wifiEnabled': true,
  'permissionGranted': permission,
  'locationEnabled': true,
  'groupFormed': group,
  'isGroupOwner': owner,
  'groupOwnerAddress': address,
  'peers': peers,
  'errorCode': error,
};

void main() {
  test('create accepted is not connected; newer group-ready event wins a stale result', () async {
    final native = StreamController<Object?>.broadcast(sync: true);
    final accepted = Completer<Object?>();
    final p = OfflineP2p.testing(
      invoke: (method, args) {
        expect(method, 'createGroup');
        return accepted.future;
      },
      nativeEvents: native.stream,
    );
    addTearDown(() async {
      await p.dispose(disconnectSession: false);
      await native.close();
    });
    final creating = p.createGroup();
    native.add(raw(1, 'creating', role: 'host'));
    expect(p.state.connected, isFalse);
    native.add({
      ...raw(
        2,
        'connected',
        role: 'host',
        group: true,
        owner: true,
        address: '192.168.49.1',
      ),
      'foregroundActive': true,
      'clientCount': 0,
      'groupOwnerName': 'Host',
      'localAddress': '192.168.49.1',
    });
    accepted.complete(raw(1, 'creating', role: 'host'));
    expect((await creating).hostReady, isTrue);
    expect(p.state.foregroundActive, isTrue);
    expect(p.state.clientCount, 0);
    expect(p.state.groupOwnerName, 'Host');
  });

  test(
    'discovery and guest selection use explicit address; no automatic connect',
    () async {
      final native = StreamController<Object?>.broadcast(sync: true);
      final calls = <String>[];
      Map<String, Object?>? args;
      final p = OfflineP2p.testing(
        invoke: (method, arguments) async {
          calls.add(method);
          args = arguments;
          return method == 'discoverPeers'
              ? raw(
                  1,
                  'discovering',
                  role: 'guest',
                  peers: [
                    {
                      'name': 'Nearby host',
                      'address': 'AA:BB:CC:DD:EE:FF',
                      'status': 3,
                    },
                    {'name': 'Malformed', 'address': 'x', 'status': 3},
                  ],
                )
              : raw(2, 'connecting', role: 'guest');
        },
        nativeEvents: native.stream,
      );
      addTearDown(() async {
        await p.dispose(disconnectSession: false);
        await native.close();
      });
      await p.discoverPeers();
      expect(calls, ['discoverPeers']);
      expect(p.state.peers.map((peer) => peer.name), ['Nearby host']);
      expect(p.state.connected, isFalse);
      await p.connect(p.state.peers.single.address);
      expect(args, {'deviceAddress': 'aa:bb:cc:dd:ee:ff'});
      expect(p.state.connected, isFalse);
      native.add({
        ...raw(
          3,
          'connected',
          role: 'guest',
          group: true,
          address: '192.168.49.1',
        ),
        'localAddress': '192.168.49.2',
      });
      expect(p.state.guestConnected, isTrue);
      expect(p.state.localAddress, '192.168.49.2');
    },
  );

  test(
    'permission denial is explicit and does not begin discovery or group',
    () async {
      final native = StreamController<Object?>.broadcast();
      final calls = <String>[];
      final p = OfflineP2p.testing(
        invoke: (method, args) async {
          calls.add(method);
          return raw(1, 'error', permission: false, error: 'permissionDenied');
        },
        nativeEvents: native.stream,
      );
      addTearDown(() async {
        await p.dispose(disconnectSession: false);
        await native.close();
      });
      final denied = await p.requestPermissions();
      expect(denied.permissionGranted, isFalse);
      expect(denied.errorCode, 'permissionDenied');
      expect(denied.connected, isFalse);
      expect(calls, ['requestPermissions']);
    },
  );

  test('disconnect/notification stop clears endpoints, stale connecting events cannot restore session', () async {
    final native = StreamController<Object?>.broadcast(sync: true);
    final p = OfflineP2p.testing(
      invoke: (method, args) async {
        expect(method, 'disconnect');
        return raw(3, 'disconnecting');
      },
      nativeEvents: native.stream,
    );
    addTearDown(() async {
      await p.dispose(disconnectSession: false);
      await native.close();
    });
    final stream = p.states.listen((_) {});
    addTearDown(stream.cancel);
    native.add(
      raw(
        2,
        'connected',
        role: 'host',
        group: true,
        owner: true,
        address: '192.168.49.1',
      ),
    );
    expect(p.state.hostReady, isTrue);
    await p.disconnect();
    expect(p.state.groupOwnerAddress, isNull);
    expect(p.state.connected, isFalse);
    native.add(
      raw(
        2,
        'connected',
        role: 'host',
        group: true,
        owner: true,
        address: '192.168.49.1',
      ),
    );
    expect(p.state.connected, isFalse);
    native.add(raw(4, 'idle', error: 'userStopped'));
    expect(p.state.errorCode, 'userStopped');
    expect(p.state.role, OfflineP2pRole.none);
  });

  test('incomplete or wrong-role native connection is rejected', () {
    for (final state in [
      raw(1, 'connected', role: 'guest', group: true),
      raw(
        2,
        'connected',
        role: 'guest',
        group: true,
        owner: true,
        address: '192.168.49.1',
      ),
      raw(3, 'connected', role: 'none', group: true, address: '192.168.49.1'),
    ]) {
      final parsed = OfflineP2pState.fromMap(state);
      expect(parsed.connected, isFalse);
      expect(parsed.groupOwnerAddress, isNull);
      expect(parsed.errorCode, 'invalidConnectionState');
    }
  });

  test(
    'unsupported platform does not call native; platform errors are sanitized',
    () async {
      final native = StreamController<Object?>.broadcast();
      final unsupported = OfflineP2p.testing(
        invoke: (method, args) async => fail('Unexpected native call'),
        nativeEvents: native.stream,
        platformSupported: false,
      );
      final faulty = OfflineP2p.testing(
        invoke: (method, args) async => throw PlatformException(
          code: 'secret url http://sensitive.test',
          message: 'do not expose',
        ),
        nativeEvents: native.stream,
      );
      addTearDown(() async {
        await unsupported.dispose(disconnectSession: false);
        await faulty.dispose(disconnectSession: false);
        await native.close();
      });
      expect((await unsupported.refresh()).errorCode, 'unsupported');
      expect((await faulty.refresh()).errorCode, 'systemError');
    },
  );
  test('guest reception-stop revision leaves live playback endpoint connected', () async{
    final native=StreamController<Object?>.broadcast(sync:true);
    final p=OfflineP2p.testing(invoke:(_,__)async=>null,nativeEvents:native.stream);
    addTearDown(()async{await p.dispose(disconnectSession:false);await native.close();});
    final stream=p.states.listen((_){});
    addTearDown(stream.cancel);
    Map<String,Object?> guest(int rev,int stop)=>{...raw(rev,'connected',role:'guest',group:true,owner:false,address:'192.168.49.1'),'receiveStopRevision':stop};
    native.add(guest(2,0));expect(p.state.guestConnected,isTrue);
    native.add(guest(3,1));expect(p.state.receiveStopRevision,1);expect(p.state.guestConnected,isTrue);expect(p.state.groupOwnerAddress,'192.168.49.1');
    native.add(guest(2,0));expect(p.state.receiveStopRevision,1);
    native.add({...raw(4,'disconnecting'),'receiveStopRevision':1});expect(p.state.guestConnected,isFalse);expect(p.state.groupOwnerAddress,isNull);
  });
}
