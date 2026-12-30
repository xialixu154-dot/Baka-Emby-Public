import 'dart:async';
import 'dart:io';

import 'package:baka/app/navigation.dart';
import 'package:baka/pages/download/shared_library_detail_page.dart';
import 'package:baka/storage/shared_history.dart';
import 'package:baka/storage/shared_resume_key.dart';
import 'package:baka/instance.dart';
import 'package:baka/services/device/android_device_profile.dart';
import 'package:baka/services/device/android_profile_preferences.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:baka/services/offline_share/offline_share_diagnostics.dart';
import 'package:baka/services/offline_share/offline_control_route.dart';
import 'package:baka/services/offline_share/offline_pairing_control.dart';
import 'package:baka/services/offline_share/offline_pairing_roles.dart';
import 'package:baka/services/offline_share/offline_share_invite.dart';
import 'package:baka/services/offline_share/offline_shared_transfer.dart';
import 'package:baka/services/shared_media/shared_media_android.dart';
import 'package:baka/services/shared_media/shared_media_downloads.dart';
import 'package:baka/services/shared_media/shared_media_server.dart' as host;
import 'package:baka/sharing/shared_library_client.dart' as guest;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Explicit, nearby-only sharing. No router, external network, upload,
/// remote subscription, or full movie copy on the receiving handset.
class OfflineSharePage extends StatefulWidget {
  const OfflineSharePage({
    super.key,
    this.p2p,
    this.startScanning = false,
    this.startHosting = false,
    this.scanCodeOverride,
    this.clientFactory,
    this.controlClientFactory,
    this.downloadServiceOverride,
  });
  final OfflineP2p? p2p;
  final bool startScanning, startHosting;
  @visibleForTesting
  final Future<String?> Function()? scanCodeOverride;
  @visibleForTesting
  final guest.SharedLibraryClient Function(guest.SharedLibraryPairing)?
  clientFactory;
  @visibleForTesting
  final OfflinePairingControlClient Function(OfflineControlInvite)?
  controlClientFactory;
  @visibleForTesting
  final DownloadService? downloadServiceOverride;

  @override
  State<OfflineSharePage> createState() => _OfflineSharePageState();
}

enum _Mode { choose, host, guest }

class _OfflineSharePageState extends State<OfflineSharePage> {
  late final _p2p = widget.p2p ?? OfflineP2p.instance;
  DownloadService get _downloads => widget.downloadServiceOverride ?? downloads;
  late OfflineP2pState _state = _p2p.state;
  StreamSubscription<OfflineP2pState>? _sub;
  _Mode _mode = _Mode.choose;
  host.SharedMediaServer? _server;
  guest.SharedLibraryClient? _client;
  List<guest.SharedLibraryItem> _items = const [];
  final _sharedSearch = TextEditingController();
  final _sharedHistory = const SharedHistoryStore();
  String _sharedQuery = '';
  List<guest.SharedLibraryItem> _sharedGroup(guest.SharedLibraryItem item) => {
    if (item.group == null) item.id: item,
    if (item.group != null)
      for (final other in _items)
        if (other.group == item.group) other.id: other,
  }.values.toList();
  List<guest.SharedLibraryItem> _sharedVisible() {
    final q = _sharedQuery.trim().toLowerCase(), seen = <String>{};
    return _items
        .where(
          (i) =>
              (i.title.toLowerCase().contains(q) ||
                  i.episode.toLowerCase().contains(q) ||
                  i.filename.toLowerCase().contains(q)) &&
              seen.add(i.group == null ? 'item:${i.id}' : 'group:${i.group}'),
        )
        .toList();
  }

  guest.SharedLibraryItem? _historyItem(String identity) {
    final client = _client;
    if (client == null) return null;
    final matches = _items
        .where((i) => guest.sharedHistoryIdentity(client, i) == identity)
        .take(2)
        .toList();
    return matches.length == 1 ? matches.single : null;
  }

  SharedWatchRecord? _watchFor(guest.SharedLibraryItem item) {
    final client = _client;
    return client == null
        ? null
        : _sharedHistory.find(guest.sharedHistoryIdentity(client, item));
  }

  Future<void> _recordSharedSearch(String query) async {
    try {
      await _sharedHistory.recordSearch(query);
    } catch (_) {}
  }

  Future<void> _showSharedDetail(guest.SharedLibraryItem item) async {
    if (_client == null || _playing || _leaving) return;
    if (_sharedQuery.trim().isNotEmpty)
      unawaited(_recordSharedSearch(_sharedQuery));
    final current = _client;
    final entries = _sharedGroup(item);
    entries.sort((a, b) {
      final season = (a.season ?? 0).compareTo(b.season ?? 0);
      if (season != 0) return season;
      final n = RegExp(r'第\s*(\d+)\s*集');
      final x = int.tryParse(n.firstMatch(a.episode)?.group(1) ?? '');
      final y = int.tryParse(n.firstMatch(b.episode)?.group(1) ?? '');
      if (x != null && y != null && x != y) return x.compareTo(y);
      return a.episode.compareTo(b.episode);
    });
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SharedLibraryDetailPage(
          initial: item,
          entries: entries,
          watchFor: _watchFor,
          canReceive: (entry) =>
              identical(_client, current) &&
              !_leaving &&
              _transfer == null &&
              !_receivedItems.contains(entry.id),
          onPlay: (entry, startOver) async {
            if (identical(_client, current) && !_leaving) {
              await _play(entry, startOver: startOver);
            } else if (mounted) {
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(const SnackBar(content: Text('共享已断开，请重新配对')));
            }
          },
          onReceive: (entry) async {
            if (identical(_client, current) && !_leaving) await _receive(entry);
          },
        ),
      ),
    );
  }

  Future<void> _showSharedHistory({required bool watching}) async {
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => StatefulBuilder(
        builder: (context, refresh) {
          final watch = _sharedHistory.watches,
              search = _sharedHistory.searches;
          return SizedBox(
            height: MediaQuery.sizeOf(context).height * .65,
            child: Column(
              children: [
                ListTile(
                  title: Text(watching ? '共享观看历史' : '共享搜索历史'),
                  trailing: TextButton(
                    onPressed: () async {
                      if (watching) {
                        await _sharedHistory.clearWatches();
                      } else {
                        await _sharedHistory.clearSearches();
                      }
                      if (context.mounted) refresh(() {});
                    },
                    child: const Text('清空'),
                  ),
                ),
                Expanded(
                  child: watching
                      ? ListView.builder(
                          itemCount: watch.length,
                          itemBuilder: (ctx, i) {
                            final row = watch[i],
                                available = _historyItem(row.identity) != null;
                            return ListTile(
                              title: Text(row.title),
                              subtitle: Text(
                                [
                                  if (row.episode.isNotEmpty) row.episode,
                                  if (row.positionMs > 0)
                                    '已看 ${row.positionMs ~/ 60000} 分钟',
                                  if (!available) '当前共享源不可用 · 仅历史记录',
                                ].join(' · '),
                              ),
                              onTap: available
                                  ? () => Navigator.pop(context, row.identity)
                                  : null,
                              trailing: IconButton(
                                icon: const Icon(Icons.close),
                                tooltip: '删除历史',
                                onPressed: () async {
                                  await _sharedHistory.removeWatch(
                                    row.identity,
                                  );
                                  if (context.mounted) refresh(() {});
                                },
                              ),
                            );
                          },
                        )
                      : ListView.builder(
                          itemCount: search.length,
                          itemBuilder: (ctx, i) {
                            final term = search[i];
                            return ListTile(
                              title: Text(term),
                              onTap: () => Navigator.pop(context, term),
                              trailing: IconButton(
                                icon: const Icon(Icons.close),
                                tooltip: '删除历史',
                                onPressed: () async {
                                  await _sharedHistory.removeSearch(term);
                                  if (context.mounted) refresh(() {});
                                },
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          );
        },
      ),
    );
    if (!mounted || selected == null) return;
    if (watching) {
      final item = _historyItem(selected);
      if (item != null) await _showSharedDetail(item);
    } else {
      _sharedSearch.text = selected;
      setState(() => _sharedQuery = selected);
      await _recordSharedSearch(selected);
    }
  }

  final _diagnostics = OfflineShareDiagnostics();
  Future<void> _copySharingDiagnostics() async {
    try {
      await Clipboard.setData(
        ClipboardData(
          text: 'Baka ${Instances.appVersion}\n' + _diagnostics.report(),
        ),
      );
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('共享诊断已复制')));
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法复制共享诊断，请重试')));
    }
  }

  String? _error;
  bool _busy = false, _starting = false, _playing = false, _leaving = false;
  int _generation = 0;
  int _shareCount = 0;
  OfflineShareInvite? _invite;
  OfflineControlRoute? _controlRoute;
  OfflinePairingControlServer? _controlServer;
  OfflinePairingControlClient? _controlClient;
  Map<String, dynamic>? _roleStatus;
  Timer? _roleTimer;
  Stopwatch? _providerAddressWait;
  bool _roleBusy = false, _mediaAttempted = false, _stopping = false;
  bool get _modern => _mode == _Mode.host || _controlRoute != null;
  bool get _canProvide =>
      _controlServer?.roles.canProvide == true ||
      _controlClient?.canProvide == true;
  bool get _canReceive =>
      _controlServer?.roles.canReceive == true ||
      _controlClient?.canReceive == true;
  bool _autoAttempted = false, _authenticating = false;
  SharedTransferControl? _transfer;
  String? _transferId;
  int _received = 0, _transferSize = 0;
  String? _transferStatus;
  final _receivedItems = <String>{};

  @override
  void initState() {
    super.initState();
    _diagnostics.state(_state);
    _sub = _p2p.states.listen(_stateChanged);
    unawaited(_refresh());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.startScanning)
        unawaited(_scanPair());
      else if (widget.startHosting)
        unawaited(_begin(_Mode.host));
    });
  }

  Future<void> _refresh() async {
    try {
      _stateChanged(await _p2p.refresh());
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取直连状态，请确认 Wi-Fi 已开启');
    }
  }

  void _stateChanged(OfflineP2pState next) {
    if (!mounted || _leaving) return;
    _diagnostics.state(next);
    final stopReception = next.receiveStopRevision > _state.receiveStopRevision;
    setState(() {
      _state = next;
      if (stopReception && _transfer != null) {
        _transfer!.pause();
        _transferStatus = '通知栏已暂停接收，影片仍可播放';
      }
    });
    if (next.phase == OfflineP2pPhase.connected &&
        next.groupFormed &&
        next.groupOwnerAddress != null) {
      if (_mode == _Mode.host &&
          next.isGroupOwner &&
          _controlServer == null &&
          !_stopping &&
          !_starting &&
          _error == null) {
        unawaited(_startControl());
      }
    } else if ((_server != null ||
            _client != null ||
            _controlServer != null ||
            _controlClient != null ||
            _authenticating ||
            _starting) &&
        (!next.groupFormed ||
            next.phase == OfflineP2pPhase.disconnecting ||
            next.phase == OfflineP2pPhase.idle ||
            next.phase == OfflineP2pPhase.error ||
            (_mode == _Mode.host && next.role != OfflineP2pRole.host))) {
      ++_generation;
      unawaited(_closeTransport());
      setState(() => _error = '手机直连已断开，可重新连接');
    }
    _advanceInvite();
  }

  void _advanceInvite() {
    final route = _controlRoute;
    if (route != null) {
      if (!mounted ||
          _leaving ||
          _mode != _Mode.guest ||
          _busy ||
          _authenticating ||
          _controlClient != null ||
          _error != null)
        return;
      if (_state.guestConnected) {
        unawaited(_joinControl(route));
      } else if (!_autoAttempted &&
          _state.phase == OfflineP2pPhase.discovering) {
        final peer = route.selectPeer(_state);
        if (peer != null) {
          _autoAttempted = true;
          unawaited(_connect(peer));
        }
      }
      return;
    }
    final invite = _invite;
    if (!mounted ||
        _leaving ||
        _mode != _Mode.guest ||
        invite == null ||
        _busy ||
        _authenticating ||
        _client != null)
      return;
    if (_state.guestConnected) {
      unawaited(_authenticate(invite));
      return;
    }
    if (!_autoAttempted && _state.phase == OfflineP2pPhase.discovering) {
      final peer = invite.selectPeer(_state);
      if (peer != null) {
        _autoAttempted = true;
        unawaited(_connect(peer));
      }
    }
  }

  Future<bool> _permission() async {
    final s = await _p2p.refresh();
    if (!mounted || _leaving) return false;
    _stateChanged(s);
    if (!s.supported) {
      setState(() => _error = '这台设备不支持 Wi-Fi 直连');
      return false;
    }
    if (!s.wifiEnabled) {
      setState(() => _error = '请开启 Wi-Fi 功能，不必连接路由器');
      return false;
    }
    final permitted = s.permissionGranted ? s : await _p2p.requestPermissions();
    if (!mounted || _leaving) return false;
    _stateChanged(permitted);
    if (!permitted.permissionGranted) {
      setState(() => _error = '请允许附近设备权限，才能找到另一台手机');
      return false;
    }
    return true;
  }

  Future<void> _begin(_Mode mode) async {
    if (_busy || _leaving) return;
    setState(() {
      _busy = true;
      _error = null;
      _mode = mode;
      if (mode == _Mode.guest) _autoAttempted = false;
    });
    try {
      // Displaying a pairing QR does not mean this device must provide
      // files. Either paired device can choose the provider role later.
      if (!await _permission() || !mounted || _leaving) return;
      if (mode == _Mode.host && !_state.notificationPermissionGranted) {
        // Host may run with screen off only while the user explicitly shares.
        // A denied notification permission doesn't block an in-app session.
        try {
          _stateChanged(await _p2p.requestNotificationPermission());
        } catch (_) {}
      }
      if (!mounted || _leaving) return;
      final next = mode == _Mode.host
          ? await _p2p.createGroup()
          : await _p2p.discoverPeers(
              pairingNonce: _controlRoute?.nonce ?? _invite?.nonce,
            );
      _stateChanged(next);
    } catch (_) {
      if (mounted) setState(() => _error = '无法建立手机直连，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
      _advanceInvite();
    }
  }

  Future<void> _startControl() async {
    if (_starting || _controlServer != null || _leaving) return;
    final addr = _state.groupOwnerAddress;
    if (addr == null || !_state.hostReady) return;
    _diagnostics.event(ShareDiagnosticEvent.controlStart);
    setState(() {
      _starting = true;
      _error = null;
    });
    final generation = ++_generation;
    bool current() =>
        mounted &&
        !_leaving &&
        generation == _generation &&
        _mode == _Mode.host &&
        _state.hostReady &&
        _state.groupOwnerAddress == addr;
    host.SharedMediaTlsIdentity? identity;
    OfflinePairingControlServer? server;
    var stage = host.SharedMediaStartStage.identity;
    try {
      identity = await AndroidSharedMediaTlsIdentity.generate();
      if (!current()) return;
      _diagnostics.event(
        ShareDiagnosticEvent.identityReady,
        identityBackend: identity.backend,
      );
      stage = host.SharedMediaStartStage.address;
      final address = InternetAddress.tryParse(addr);
      if (address == null) throw const OfflinePairingException();
      server = await OfflinePairingControlServer.start(
        groupOwnerAddress: address,
        identity: identity,
        isCurrent: current,
      );
      if (!current()) {
        await server.stop();
        return;
      }
      setState(() => _controlServer = server);
      _diagnostics.event(ShareDiagnosticEvent.controlReady);
      unawaited(
        _p2p.advertisePairing(server.invite.fingerprint.substring(0, 32)),
      );
      _startRolePolling();
    } catch (error) {
      await server?.stop();
      if (current()) {
        final failure = error is host.SharedMediaStartException
            ? error
            : host.SharedMediaStartException(stage);
        _diagnostics.event(
          ShareDiagnosticEvent.controlFailure,
          stage: failure.stage,
          identityPrimary: failure is host.SharedMediaIdentityException
              ? failure.primary
              : null,
          identityFallback: failure is host.SharedMediaIdentityException
              ? failure.fallback
              : null,
        );
        setState(() => _error = failure.message);
      }
    } finally {
      identity?.discard();
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _joinControl(OfflineControlRoute route) async {
    if (_authenticating || _controlClient != null || _leaving) return;
    _diagnostics.event(ShareDiagnosticEvent.joinStart);
    if (!route.acceptsConnectedGroup(_state)) {
      _diagnostics.event(
        ShareDiagnosticEvent.joinFailure,
        fault: guest.SharedLibraryFault.identity,
      );
      setState(() => _error = '已连接的手机与扫码信息不一致，请重新配对');
      _autoAttempted = true;
      await _p2p.disconnect();
      return;
    }
    final generation = ++_generation;
    setState(() {
      _authenticating = true;
      _error = null;
    });
    final client =
        widget.controlClientFactory?.call(route.invite) ??
        OfflinePairingControlClient(route.invite);
    try {
      final status = await client.call('join');
      if (!mounted ||
          _leaving ||
          generation != _generation ||
          !identical(route, _controlRoute) ||
          !route.acceptsConnectedGroup(_state)) {
        client.close();
        return;
      }
      setState(() {
        _controlClient = client;
        _roleStatus = status;
      });
      _diagnostics.event(ShareDiagnosticEvent.joinReady);
      _startRolePolling();
    } catch (_) {
      client.close();
      if (mounted && !_leaving && generation == _generation) {
        _diagnostics.event(ShareDiagnosticEvent.joinFailure);
        setState(() => _error = '安全配对失败，请重新扫码');
        await _p2p.disconnect();
      }
    } finally {
      if (mounted) setState(() => _authenticating = false);
    }
  }

  void _startRolePolling() {
    _roleTimer?.cancel();
    _roleTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      // Fast during confirmation, slower once media is usable.
      if ((_server != null || _client != null) && timer.tick % 5 != 0) return;
      if (!_leaving && mounted) unawaited(_roleAction());
    });
  }

  Future<void> _roleAction({
    OfflineMediaRole? choice,
    bool confirm = false,
  }) async {
    if (_roleBusy || _leaving || !mounted || !_state.connected) return;
    final owner = _controlServer, scanner = _controlClient;
    if (owner == null && scanner == null) return;
    if (owner != null &&
        !owner.paired &&
        !{
          OfflineRolePhase.cancelled,
          OfflineRolePhase.expired,
        }.contains(owner.roles.phase))
      return;
    final generation = _generation;
    setState(() => _roleBusy = true);
    try {
      if (owner != null) {
        if (choice != null) owner.chooseLocal(choice);
        // Confirm exactly the role revision rendered to the user, never a
        // new unseen choice arriving between the button render and tap.
        final shownRevision = _roleStatus?['revision'];
        if (confirm && shownRevision is int) owner.confirmLocal(shownRevision);
        final status = <String, dynamic>{
          ...owner.roles.status(),
          'code': owner.confirmationCode,
        };
        if (mounted && generation == _generation)
          setState(() => _roleStatus = status);
      } else if (scanner != null) {
        final revision = _roleStatus?['revision'];
        final status = choice != null && revision is int
            ? await scanner.call('choose', revision: revision, role: choice)
            : confirm && revision is int
            ? await scanner.call('confirm', revision: revision)
            : await scanner.call('status');
        if (!mounted || _leaving || generation != _generation) return;
        setState(() => _roleStatus = status);
      }
      if (!mounted || _leaving || generation != _generation) return;
      if (const {'cancelled', 'expired'}.contains(_roleStatus?['state'])) {
        throw const OfflinePairingException();
      }
      if (_canProvide && !_mediaAttempted) {
        // On the scanning phone, group info can arrive before its P2P
        // interface receives an IPv4 address. Do not fail permanently on
        // the first null snapshot; the native bridge refreshes periodically.
        if (!_state.isGroupOwner && _state.localAddress == null) {
          _providerAddressWait ??= Stopwatch()..start();
          if (_providerAddressWait!.elapsed < const Duration(seconds: 12))
            return;
          _mediaAttempted = true;
          _diagnostics.event(
            ShareDiagnosticEvent.mediaFailure,
            stage: host.SharedMediaStartStage.address,
          );
          if (mounted) setState(() => _error = '直连地址尚未就绪，请停止后重新配对');
          return;
        }
        _providerAddressWait = null;
        _mediaAttempted = true;
        await _startConfirmedMedia(generation);
      } else if (_canReceive && _client == null && !_mediaAttempted) {
        final descriptor =
            owner?.remoteMedia ??
            (scanner != null && _roleStatus != null
                ? scanner.receivedMedia(_roleStatus!)
                : null);
        if (descriptor != null) {
          _mediaAttempted = true;
          await _openConfirmedMedia(descriptor, generation);
        }
      }
    } catch (_) {
      if (mounted && !_leaving && generation == _generation) {
        ++_generation;
        await _closeTransport();
        await _p2p.disconnect();
        if (mounted) setState(() => _error = '安全配对已中断，请停止后重新连接');
      }
    } finally {
      if (mounted && generation == _generation)
        setState(() => _roleBusy = false);
    }
  }

  Future<void> _startConfirmedMedia(int generation) async {
    final addressText = _state.isGroupOwner
        ? _state.groupOwnerAddress
        : _state.localAddress;
    bool current() =>
        mounted &&
        !_leaving &&
        generation == _generation &&
        _state.connected &&
        _canProvide &&
        addressText ==
            (_state.isGroupOwner
                ? _state.groupOwnerAddress
                : _state.localAddress);
    host.SharedMediaTlsIdentity? identity;
    host.SharedMediaServer? pending;
    var stage = host.SharedMediaStartStage.storage;
    try {
      if (!current()) return;
      _diagnostics.event(ShareDiagnosticEvent.mediaStart);
      await _downloads.init();
      final root = await getApplicationDocumentsDirectory();
      final candidates = downloadShareCandidates(
        _downloads.tasks,
        isTaskStillOwned: (t) => _downloads.tasks.contains(t),
      );
      if (!current()) return;
      stage = host.SharedMediaStartStage.address;
      final address = addressText == null
          ? null
          : InternetAddress.tryParse(addressText);
      if (address == null)
        throw const host.SharedMediaStartException(
          host.SharedMediaStartStage.address,
        );
      if (!_state.isGroupOwner) {
        _stateChanged(await _p2p.beginProvide());
        if (!current()) return;
      }
      stage = host.SharedMediaStartStage.identity;
      identity = await AndroidSharedMediaTlsIdentity.generate();
      if (!current()) return;
      _diagnostics.event(
        ShareDiagnosticEvent.identityReady,
        identityBackend: identity.backend,
      );
      final resumeKey = await SharedResumeKey.load();
      if (!current()) return;
      pending = await host.SharedMediaServer.start(
        host: address,
        identity: identity,
        root: root,
        candidates: candidates,
        resumeKey: resumeKey,
        isCurrent: current,
      );
      if (!current()) {
        await pending.stop();
        return;
      }
      final owner = _controlServer, scanner = _controlClient;
      if (owner != null) {
        if (!owner.publishLocalMedia(pending.pairing))
          throw const OfflinePairingException();
      } else if (scanner != null) {
        final status = await scanner.call(
          'media',
          revision: _roleStatus?['revision'] as int,
          descriptor: pending.pairing,
        );
        if (status['state'] != 'ready' ||
            status['mediaAccepted'] != true ||
            !scanner.canProvide)
          throw const OfflinePairingException();
      } else {
        throw const OfflinePairingException();
      }
      if (!current()) {
        await pending.stop();
        return;
      }
      setState(() {
        _server = pending;
        _shareCount = pending!.itemCount;
        _error = null;
      });
      _diagnostics.event(ShareDiagnosticEvent.mediaReady, count: _shareCount);
    } catch (error) {
      await pending?.stop();
      if (current()) {
        if (!_state.isGroupOwner) await _p2p.endProvide();
        final failure = error is host.SharedMediaStartException
            ? error
            : host.SharedMediaStartException(stage);
        _diagnostics.event(
          ShareDiagnosticEvent.mediaFailure,
          stage: failure.stage,
          identityPrimary: failure is host.SharedMediaIdentityException
              ? failure.primary
              : null,
          identityFallback: failure is host.SharedMediaIdentityException
              ? failure.fallback
              : null,
        );
        if (mounted && generation == _generation)
          setState(() => _error = failure.message);
      }
    } finally {
      identity?.discard();
    }
  }

  Future<void> _openConfirmedMedia(
    host.SharedMediaPairing descriptor,
    int generation,
  ) async {
    guest.SharedLibraryClient? next;
    _diagnostics.event(ShareDiagnosticEvent.libraryStart);
    try {
      final pairing = guest.SharedLibraryPairing.fromJson(descriptor.toJson());
      next =
          widget.clientFactory?.call(pairing) ??
          guest.SharedLibraryClient(pairing);
      final list = await next.list();
      if (!mounted ||
          _leaving ||
          generation != _generation ||
          !_canReceive ||
          !_state.connected) {
        await next.close();
        return;
      }
      setState(() {
        _client = next;
        _items = list;
      });
      _diagnostics.event(ShareDiagnosticEvent.libraryReady, count: list.length);
    } catch (error) {
      _diagnostics.event(
        ShareDiagnosticEvent.libraryFailure,
        fault: error is guest.SharedLibraryException ? error.fault : null,
      );
      await next?.close();
      if (mounted && generation == _generation)
        setState(() => _error = '无法读取对方片库，请重新连接');
    }
  }

  Future<void> _connect(OfflineP2pPeer peer) async {
    if (_busy || _leaving || _state.phase == OfflineP2pPhase.connecting) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      _stateChanged(await _p2p.connect(peer.address));
    } catch (_) {
      if (mounted) setState(() => _error = '连接失败，请确认对方已经开启共享');
    } finally {
      if (mounted) setState(() => _busy = false);
      _advanceInvite();
    }
  }

  Future<void> _scanPair() async {
    if (_busy || _leaving || _mode == _Mode.host) return;
    final pairingCode =
        await (widget.scanCodeOverride?.call() ??
            Navigator.of(context).push<String>(
              MaterialPageRoute(builder: (_) => const _ShareCodeScanner()),
            ));
    if (pairingCode == null || !mounted || _leaving) return;
    try {
      OfflineControlRoute? route;
      OfflineShareInvite? invite;
      try {
        route = OfflineControlRoute.parse(pairingCode);
      } catch (_) {
        invite = OfflineShareInvite.parse(pairingCode);
      }
      setState(() {
        _controlRoute = route;
        _invite = invite;
        _autoAttempted = false;
        _mode = _Mode.guest;
        _error = null;
      });
      _diagnostics.event(ShareDiagnosticEvent.scanAccepted);
      if (_state.guestConnected)
        _advanceInvite();
      else
        await _begin(_Mode.guest);
    } catch (_) {
      _diagnostics.event(ShareDiagnosticEvent.scanRejected);
      if (mounted) setState(() => _error = '无效共享配对码，请重新扫码');
    }
  }

  Future<void> _authenticate(OfflineShareInvite invite) async {
    if (_busy || _authenticating || _leaving || _client != null) return;
    if (!invite.acceptsConnectedGroup(_state)) {
      setState(() => _authenticating = true);
      setState(() => _error = '已连接的手机与扫码信息不一致，请重新选择设备');
      _autoAttempted = true;
      try {
        await _p2p.disconnect();
      } finally {
        if (mounted) setState(() => _authenticating = false);
      }
      return;
    }
    final generation = ++_generation;
    setState(() {
      _authenticating = true;
      _error = null;
    });
    guest.SharedLibraryClient? next;
    _diagnostics.event(ShareDiagnosticEvent.libraryStart);
    try {
      next =
          widget.clientFactory?.call(invite.pairing) ??
          guest.SharedLibraryClient(invite.pairing);
      final list = await next.list();
      if (!mounted ||
          _leaving ||
          generation != _generation ||
          !identical(_invite, invite) ||
          !invite.acceptsConnectedGroup(_state)) {
        await next.close();
        return;
      }
      await _client?.close();
      setState(() {
        _client = next;
        _items = list;
      });
      _diagnostics.event(ShareDiagnosticEvent.libraryReady, count: list.length);
    } catch (error) {
      _diagnostics.event(
        ShareDiagnosticEvent.libraryFailure,
        fault: error is guest.SharedLibraryException ? error.fault : null,
      );
      await next?.close();
      if (mounted && !_leaving && generation == _generation) {
        setState(() => _error = '共享身份验证失败，请确认手机并重新扫码');
        _autoAttempted = true;
        await _p2p.disconnect();
      }
    } finally {
      if (mounted) setState(() => _authenticating = false);
    }
  }

  Future<void> _play(
    guest.SharedLibraryItem item, {
    bool startOver = false,
  }) async {
    final client = _client;
    if (client == null || _playing || _leaving) return;
    setState(() => _playing = true);
    guest.SharedLibraryPlayback? lease;
    try {
      lease = await client.open(item);
      _diagnostics.event(ShareDiagnosticEvent.playbackLeaseOpened);
      if (mounted && !_leaving) {
        await NavigationService.toPlayback(
          context,
          startOver
              ? lease.request.copyWith(
                  metadataUpdates: const {'sharedStartOver': true},
                )
              : lease.request,
          autoMatch: false,
        );
      }
    } catch (error) {
      _diagnostics.event(
        ShareDiagnosticEvent.playbackFailure,
        fault: error is guest.SharedLibraryException ? error.fault : null,
      );
      if (mounted) {
        setState(() => _error = '无法读取影片，请确认共享手机仍在线');
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法读取影片，请确认共享手机仍在线')));
      }
    } finally {
      await lease?.close();
      if (lease != null)
        _diagnostics.event(ShareDiagnosticEvent.playbackLeaseClosed);
      if (mounted) setState(() => _playing = false);
    }
  }

  String _sizeLabel(int bytes) {
    if (bytes >= 1024 * 1024 * 1024)
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _receive(guest.SharedLibraryItem item) async {
    final client = _client;
    if (client == null ||
        _transfer != null ||
        _playing ||
        _leaving ||
        !_state.connected)
      return;
    final control = SharedTransferControl();
    _diagnostics.event(
      ShareDiagnosticEvent.receiveStart,
      totalBytes: item.size,
    );
    setState(() {
      _transfer = control;
      _transferId = item.id;
      _received = 0;
      _transferSize = item.size;
      _transferStatus = '准备接收';
      _error = null;
    });
    try {
      await _downloads.init();
      final directory = await _downloads.sharedImportDirectory();
      if (!mounted ||
          _leaving ||
          control.cancelled ||
          !identical(_client, client) ||
          !_state.connected)
        throw const SharedTransferPaused();
      if (!_state.notificationPermissionGranted) {
        try {
          _stateChanged(await _p2p.requestNotificationPermission());
        } catch (_) {}
      }
      if (!mounted ||
          _leaving ||
          control.cancelled ||
          !identical(_client, client))
        throw const SharedTransferPaused();
      await const OfflineSharedTransfer().receive(
        client: client,
        item: item,
        directory: directory,
        availableBytes: () => _p2p.availableBytes(directory.path),
        control: control,
        beginForeground: () async {
          if (!mounted || _leaving || !_state.connected || control.cancelled)
            throw const SharedTransferPaused();
          _stateChanged(await _p2p.beginReceive());
        },
        endForeground: () async {
          _stateChanged(await _p2p.endReceive());
        },
        onWaiting: (reason) {
          if (!mounted ||
              _leaving ||
              !identical(_transfer, control) ||
              _transferStatus == reason)
            return;
          setState(() => _transferStatus = reason);
        },
        onProgress: (received, total) {
          if (!mounted || _leaving || !identical(_transfer, control)) return;
          setState(() {
            _received = received;
            _transferSize = total;
            _transferStatus = '接收中';
          });
        },
        adopt: (path, stableId) => _downloads.importVerifiedSharedFile(
          path: path,
          stableId: stableId,
          title: item.title,
          episode: item.episode,
          season: item.season,
          groupIdentity: guest.sharedImportGroupIdentity(client, item),
        ),
      );
      _diagnostics.event(
        ShareDiagnosticEvent.receiveComplete,
        receivedBytes: _received,
        totalBytes: _transferSize,
      );
      if (mounted && !_leaving)
        setState(() {
          _receivedItems.add(item.id);
          _transferStatus = '已接收，可在缓存中离线观看';
        });
    } on SharedTransferPaused {
      _diagnostics.event(
        ShareDiagnosticEvent.receivePaused,
        receivedBytes: _received,
        totalBytes: _transferSize,
      );
      if (mounted && !_leaving)
        setState(() => _transferStatus = '已暂停，重连同一共享可继续');
    } on guest.SharedLibraryException catch (error) {
      _diagnostics.event(
        ShareDiagnosticEvent.receiveFailure,
        fault: error.fault,
        receivedBytes: _received,
        totalBytes: _transferSize,
      );
      if (mounted && !_leaving) setState(() => _transferStatus = error.message);
    } catch (_) {
      _diagnostics.event(
        ShareDiagnosticEvent.receiveFailure,
        receivedBytes: _received,
        totalBytes: _transferSize,
      );
      if (mounted && !_leaving)
        setState(() => _transferStatus = '接收中断，已校验的部分保留');
    } finally {
      if (mounted && identical(_transfer, control))
        setState(() => _transfer = null);
    }
  }

  Future<void> _closeTransport() async {
    if (_server != null ||
        _client != null ||
        _controlServer != null ||
        _controlClient != null ||
        _transfer != null)
      _diagnostics.event(ShareDiagnosticEvent.transportClosing);
    _transfer?.pause();
    _roleTimer?.cancel();
    _roleTimer = null;
    final controlServer = _controlServer, controlClient = _controlClient;
    _controlServer = null;
    _controlClient = null;
    _roleStatus = null;
    _mediaAttempted = false;
    _providerAddressWait = null;
    _roleBusy = false;
    controlClient?.close();
    final server = _server, client = _client;
    _server = null;
    _client = null;
    _items = const [];
    _sharedQuery = '';
    if (!_leaving) _sharedSearch.clear();
    try {
      await server?.stop();
    } catch (_) {}
    try {
      await controlServer?.stop();
    } catch (_) {}
    try {
      await client?.close();
    } catch (_) {}
  }

  Future<void> _stop() async {
    if (_busy) return;
    ++_generation;
    _stopping = true;
    _invite = null;
    _controlRoute = null;
    _autoAttempted = false;
    _transfer?.pause();
    _receivedItems.clear();
    setState(() => _busy = true);
    try {
      await _closeTransport();
      await _p2p.disconnect();
    } catch (_) {
      // Token and HTTP service are revoked even if native group removal fails.
    } finally {
      if (mounted)
        setState(() {
          _mode = _Mode.choose;
          _stopping = false;
          _busy = false;
          _error = null;
        });
    }
  }

  @override
  void dispose() {
    _leaving = true;
    _sharedSearch.dispose();
    ++_generation;
    unawaited(_sub?.cancel() ?? Future.value());
    unawaited(() async {
      await _closeTransport();
      if (_mode != _Mode.choose) {
        try {
          await _p2p.disconnect();
        } catch (_) {}
      }
    }());
    super.dispose();
  }

  Future<void> _clearIncomplete() async {
    if (_busy || _transfer != null || _leaving) return;
    const transfer = OfflineSharedTransfer();
    setState(() => _busy = true);
    try {
      final dir = await _downloads.sharedImportDirectory();
      final summary = await transfer.incompleteSummary(dir);
      if (!mounted || _leaving) return;
      if (summary.count == 0) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('没有未完成接收')));
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('清理未完成接收？'),
          content: Text(
            '${summary.count} 个未完成文件，共 ${_sizeLabel(summary.bytes)}。仅删除尚未接收完的临时文件，不影响已缓存影片。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清理'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted || _leaving) return;
      final count = await transfer.clearIncomplete(dir);
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已清理 $count 个未完成文件')));
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('清理暂不可用，请暂停接收或重试')));
    } finally {
      if (mounted && _mode == _Mode.choose) setState(() => _busy = false);
    }
  }

  Widget _modeButtons() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      FilledButton.icon(
        onPressed: _busy ? null : () => _begin(_Mode.host),
        icon: const Icon(Icons.wifi_tethering),
        label: const Text('显示我的共享二维码'),
      ),
      const SizedBox(height: 12),
      OutlinedButton.icon(
        onPressed: _busy ? null : _scanPair,
        icon: const Icon(Icons.qr_code_scanner),
        label: const Text('扫描对方共享二维码'),
      ),
      TextButton(
        onPressed: _busy ? null : () => _begin(_Mode.guest),
        child: const Text('手动连接附近设备'),
      ),
      TextButton(
        onPressed: _busy ? null : _clearIncomplete,
        child: const Text('清理未完成接收'),
      ),
      const SizedBox(height: 14),
      const Text('两台手机直接配对，无需路由器或移动网络。影片存放在共享手机，观看手机只读取播放数据。'),
    ],
  );

  Widget _hostBody() {
    final control = _controlServer;
    if (control == null)
      return Column(
        children: [
          Text(
            _error == null && _state.errorCode == null ? '正在准备安全配对' : '配对尚未启动',
          ),
          if (!_busy && !_starting)
            OutlinedButton(
              onPressed: () =>
                  _state.hostReady ? _startControl() : _begin(_Mode.host),
              child: const Text('重试'),
            ),
        ],
      );
    if (control.paired) return _roleBody();
    return Column(
      children: [
        const Text('请另一台手机扫描此二维码'),
        const SizedBox(height: 16),
        QrImageView(
          data: OfflineControlRoute.encode(
            control.invite,
            _state.groupOwnerDeviceAddress,
          ),
          size: 230,
          backgroundColor: Colors.white,
        ),
        const SizedBox(height: 8),
        const Text('扫码后双方确认连接和影片方向。无需互联网，也不要求本机已有下载。'),
      ],
    );
  }

  String get _backgroundHint {
    if (!Platform.isAndroid) return '';
    final selected = AndroidProfilePreferences(Instances.sp).selection.selected;
    return (selected ?? AndroidProfile.generic).backgroundGuidance;
  }

  Widget _roleBody() {
    if (_client != null) return _guestBody();
    if (_server != null)
      return Column(
        children: [
          const Text('正在提供影片'),
          Text('$_shareCount 个已下载影片'),
          Text(_state.foregroundActive ? '后台共享服务已开启' : '请保持共享页面开启'),
          if (!_state.foregroundActive && _backgroundHint.isNotEmpty)
            Text(_backgroundHint, style: Theme.of(context).textTheme.bodySmall),
        ],
      );
    final status = _roleStatus;
    if (status == null) return const Text('正在验证对方设备');
    final local = status[_mode == _Mode.host ? 'local' : 'remote'];
    final remote = status[_mode == _Mode.host ? 'remote' : 'local'];
    final confirmed =
        status[_mode == _Mode.host ? 'localConfirmed' : 'remoteConfirmed'] ==
        true;
    final phase = status['state'];
    if (phase == 'ready')
      return Text(_error != null ? '影片服务尚未准备好' : '双方已确认，正在准备影片');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('请核对两台手机显示的配对码'),
        Text(
          status['code']?.toString() ?? '',
          style: Theme.of(context).textTheme.headlineMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 12),
        const Text('选择本机用途'),
        for (final role in OfflineMediaRole.values)
          ChoiceChip(
            label: Text(
              role == OfflineMediaRole.provide ? '提供 / 发送影片' : '观看 / 接收影片',
            ),
            selected: local == role.name,
            onSelected: _roleBusy ? null : (_) => _roleAction(choice: role),
          ),
        Text(
          '对方：${remote == "provide"
              ? "提供影片"
              : remote == "receive"
              ? "观看 / 接收影片"
              : "尚未选择"}',
        ),
        if (phase == 'conflict') const Text('双方用途相同，请其中一台修改'),
        FilledButton(
          onPressed: !_roleBusy && phase == 'confirming' && !confirmed
              ? () => _roleAction(confirm: true)
              : null,
          child: Text(confirmed ? '本机已确认，等待对方' : '确认连接'),
        ),
      ],
    );
  }

  Widget _guestBody() {
    if (_modern && _controlClient != null && _client == null)
      return _roleBody();
    if (_client != null) {
      final visible = _sharedVisible();
      final groupCounts = <String, int>{};
      for (final entry in _items) {
        if (entry.group != null)
          groupCounts.update(entry.group!, (n) => n + 1, ifAbsent: () => 1);
      }
      int groupCount(guest.SharedLibraryItem item) =>
          groupCounts[item.group] ?? 1;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('已配对 · ${_items.length} 个影片'),
          const SizedBox(height: 12),
          TextField(
            controller: _sharedSearch,
            decoration: InputDecoration(
              hintText: '搜索共享影片',
              isDense: true,
              prefixIcon: IconButton(
                icon: const Icon(Icons.history),
                tooltip: '共享搜索历史',
                onPressed: () => _showSharedHistory(watching: false),
              ),
              suffixIcon: IconButton(
                icon: const Icon(Icons.watch_later_outlined),
                tooltip: '共享观看历史',
                onPressed: () => _showSharedHistory(watching: true),
              ),
            ),
            textInputAction: TextInputAction.search,
            onChanged: (v) => setState(() => _sharedQuery = v),
            onSubmitted: (v) => _recordSharedSearch(v),
          ),
          const Text('点影片进入详情，选择播放或传到本机。接收时也能观看，播放优先。'),
          if (_transferId != null && _transferStatus != null) ...[
            const SizedBox(height: 12),
            Text(
              '$_transferStatus · ${_sizeLabel(_received)} / ${_sizeLabel(_transferSize)}',
            ),
            LinearProgressIndicator(
              value: _transferSize > 0
                  ? (_received / _transferSize).clamp(0.0, 1.0)
                  : 0,
            ),
            if (_transfer != null) ...[
              Text(
                _state.foregroundActive
                    ? '后台接收服务已开启。划掉应用或强行停止会中断，已校验部分保留。'
                    : '后台服务未确认开启，请先保持页面打开',
              ),
              if (!_state.foregroundActive && _backgroundHint.isNotEmpty)
                Text(
                  _backgroundHint,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              TextButton(
                onPressed: _transfer!.cancelled
                    ? null
                    : () => setState(() {
                        _transfer!.pause();
                        _transferStatus = '正在暂停';
                      }),
                child: const Text('暂停接收'),
              ),
            ],
          ],
          if (_items.isEmpty) const Text('对方没有可共享的影片'),
          if (_items.isNotEmpty && visible.isEmpty) const Text('没有匹配影片'),
          for (final item in visible)
            ListTile(
              leading: const Icon(Icons.movie_outlined),
              title: Text(item.title),
              subtitle: groupCount(item) > 1
                  ? Text('${groupCount(item)} 集')
                  : item.episode.isEmpty
                  ? null
                  : Text(item.episode),
              trailing: IconButton(
                tooltip:
                    groupCount(item) == 1 && _receivedItems.contains(item.id)
                    ? '已接收到缓存'
                    : '接收完整原文件',
                icon: Icon(
                  groupCount(item) == 1 && _receivedItems.contains(item.id)
                      ? Icons.download_done
                      : Icons.download_outlined,
                ),
                onPressed:
                    (groupCount(item) == 1 &&
                            _receivedItems.contains(item.id)) ||
                        _transfer != null ||
                        _playing
                    ? null
                    : () => groupCount(item) > 1
                          ? _showSharedDetail(item)
                          : _receive(item),
              ),
              onTap: _playing ? null : () => _showSharedDetail(item),
            ),
        ],
      );
    }
    if (_authenticating)
      return const Column(
        children: [
          CircularProgressIndicator(),
          SizedBox(height: 12),
          Text('正在验证共享手机并读取片库'),
        ],
      );
    if (_state.groupFormed && !_state.isGroupOwner) {
      return FilledButton.icon(
        icon: const Icon(Icons.qr_code_scanner),
        label: const Text('扫描对方的共享二维码'),
        onPressed: _busy ? null : _scanPair,
      );
    }
    if (_state.phase == OfflineP2pPhase.connecting) {
      return const Column(
        children: [
          CircularProgressIndicator(),
          SizedBox(height: 12),
          Text('正在连接，请根据系统提示确认配对'),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _invite == null && _controlRoute == null
              ? '选择附近已开启共享的手机'
              : '已扫码，正在自动寻找共享手机。如系统隐藏设备标识，可从附近列表手动选择。',
        ),
        const SizedBox(height: 8),
        for (final peer in _state.peers)
          ListTile(
            leading: const Icon(Icons.smartphone),
            title: Text(peer.name.isEmpty ? '附近设备' : peer.name),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : () => _connect(peer),
          ),
        if (_state.peers.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('暂未发现设备'),
          ),
        OutlinedButton.icon(
          icon: const Icon(Icons.qr_code_scanner),
          label: const Text('重新扫描共享码'),
          onPressed: _busy ? null : _scanPair,
        ),
        OutlinedButton.icon(
          icon: const Icon(Icons.refresh),
          label: const Text('重新搜索附近设备'),
          onPressed: _busy ? null : () => _begin(_Mode.guest),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final error = offlineP2pErrorMessage(_state.errorCode) ?? _error;
    return Scaffold(
      appBar: AppBar(
        title: const Text('共享影片'),
        actions: [
          IconButton(
            tooltip: '复制共享诊断',
            icon: const Icon(Icons.copy_outlined),
            onPressed: _copySharingDiagnostics,
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            if (_busy || _starting || _authenticating)
              const LinearProgressIndicator(),
            if (error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            switch (_mode) {
              _Mode.choose => _modeButtons(),
              _Mode.host => _hostBody(),
              _Mode.guest => _guestBody(),
            },
            if (_mode != _Mode.choose) ...[
              const SizedBox(height: 20),
              OutlinedButton(
                onPressed: _busy ? null : _stop,
                child: Text(_mode == _Mode.host ? '停止共享' : '断开连接'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ShareCodeScanner extends StatefulWidget {
  const _ShareCodeScanner();
  @override
  State<_ShareCodeScanner> createState() => _ShareCodeScannerState();
}

class _ShareCodeScannerState extends State<_ShareCodeScanner> {
  final _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
  );
  bool _done = false;
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _detected(BarcodeCapture capture) async {
    if (_done || !mounted) return;
    final value = capture.barcodes.firstOrNull?.rawValue;
    if (value == null || value.length > 4096) return;
    try {
      try {
        OfflineControlRoute.parse(value);
      } catch (_) {
        OfflineShareInvite.parse(value);
      }
    } catch (_) {
      return;
    }
    _done = true;
    try {
      await _controller.stop();
    } catch (_) {}
    if (mounted) Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('扫描共享配对码')),
    body: MobileScanner(controller: _controller, onDetect: _detected),
  );
}
