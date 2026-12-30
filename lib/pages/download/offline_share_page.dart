import 'dart:async';
import 'dart:io';

import 'package:baka/app/navigation.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:baka/services/offline_share/offline_p2p.dart';
import 'package:baka/services/offline_share/offline_share_invite.dart';
import 'package:baka/services/offline_share/offline_shared_transfer.dart';
import 'package:baka/services/shared_media/shared_media_android.dart';
import 'package:baka/services/shared_media/shared_media_downloads.dart';
import 'package:baka/services/shared_media/shared_media_server.dart' as host;
import 'package:baka/sharing/shared_library_client.dart' as guest;
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Explicit, nearby-only sharing. No router, external network, upload,
/// remote subscription, or full movie copy on the receiving handset.
class OfflineSharePage extends StatefulWidget {
  const OfflineSharePage({super.key,this.p2p,this.startScanning=false,this.startHosting=false,
    this.scanCodeOverride,this.clientFactory,this.downloadServiceOverride});
  final OfflineP2p? p2p;
  final bool startScanning,startHosting;
  @visibleForTesting final Future<String?> Function()? scanCodeOverride;
  @visibleForTesting final guest.SharedLibraryClient Function(guest.SharedLibraryPairing)? clientFactory;
  @visibleForTesting final DownloadService? downloadServiceOverride;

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
  String? _error;
  bool _busy = false, _starting = false, _playing = false, _leaving = false;
  int _generation = 0;
  int _shareCount = 0;
  OfflineShareInvite? _invite;
  bool _autoAttempted=false,_authenticating=false;
  SharedTransferControl? _transfer;
  String? _transferId;
  int _received=0,_transferSize=0;
  String? _transferStatus;
  final _receivedItems=<String>{};

  @override
  void initState() {
    super.initState();
    _sub = _p2p.states.listen(_stateChanged);
    unawaited(_refresh());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if(!mounted)return;
      if(widget.startScanning)unawaited(_scanPair());
      else if(widget.startHosting)unawaited(_begin(_Mode.host));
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
    final stopReception=next.receiveStopRevision>_state.receiveStopRevision;
    setState((){
      _state=next;
      if(stopReception && _transfer!=null){
        _transfer!.pause();
        _transferStatus='通知栏已暂停接收，影片仍可播放';
      }
    });
    if (next.phase == OfflineP2pPhase.connected &&
        next.groupFormed &&
        next.groupOwnerAddress != null) {
      if (_mode == _Mode.host &&
          next.isGroupOwner &&
          _server == null &&
          !_starting &&
          _error == null) {
        unawaited(_startServer());
      }
    } else if ((_server != null || _client != null || _authenticating || _starting) &&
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
  void _advanceInvite(){
    final invite=_invite;
    if(!mounted||_leaving||_mode!=_Mode.guest||invite==null||_busy||_authenticating||_client!=null)return;
    if(_state.guestConnected){unawaited(_authenticate(invite));return;}
    if(!_autoAttempted&&_state.phase==OfflineP2pPhase.discovering){
      final peer=invite.selectPeer(_state);
      if(peer!=null){_autoAttempted=true;unawaited(_connect(peer));}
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
      if(mode==_Mode.guest)_autoAttempted=false;
    });
    try {
      if (mode == _Mode.host) {
        await _downloads.init();
        final candidates = downloadShareCandidates(
          _downloads.tasks,
          isTaskStillOwned: (t) => _downloads.tasks.contains(t),
        );
        if (candidates.isEmpty) {
          if (mounted)
            setState(() {
              _error = '没有可共享的完整影片，请先完成下载';
              _mode = _Mode.choose;
            });
          return;
        }
        _shareCount = candidates.length;
      }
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
          : await _p2p.discoverPeers(pairingNonce:_invite?.nonce);
      _stateChanged(next);
    } catch (_) {
      if (mounted) setState(() => _error = '无法建立手机直连，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
      _advanceInvite();
    }
  }

  Future<void> _startServer() async {
    if (_starting || _server != null || _leaving) return;
    final addr = _state.groupOwnerAddress;
    if (addr == null || !_state.groupFormed || !_state.isGroupOwner) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    final generation = ++_generation;
    bool current() => mounted &&
        !_leaving &&
        generation == _generation &&
        _mode == _Mode.host &&
        _state.groupFormed &&
        _state.isGroupOwner &&
        _state.groupOwnerAddress == addr;
    var stage = host.SharedMediaStartStage.identity;
    host.SharedMediaServer? pending;
    host.SharedMediaTlsIdentity? identity;
    try {
      identity = await AndroidSharedMediaTlsIdentity.generate();
      stage = host.SharedMediaStartStage.storage;
      final root = await getApplicationDocumentsDirectory();
      if (!current()) return;
      final candidates = downloadShareCandidates(
        _downloads.tasks,
        isTaskStillOwned: (t) => _downloads.tasks.contains(t),
      );
      stage = host.SharedMediaStartStage.address;
      final address = InternetAddress.tryParse(addr);
      if (address == null) {
        throw const host.SharedMediaStartException(host.SharedMediaStartStage.address);
      }
      pending = await host.SharedMediaServer.start(
        host: address,
        identity: identity,
        root: root,
        candidates: candidates,
        isCurrent: current,
      );
      if (!current()) {
        await pending.stop();
        return;
      }
      setState(() {
        _server = pending;
        _shareCount = pending!.itemCount;
        _error = null;
      });
      unawaited(_p2p.advertisePairing(pending.pairing.fingerprint.substring(0,32)));
    } catch (error) {
      await pending?.stop();
      if (current()) {
        final failure = error is host.SharedMediaStartException
            ? error
            : host.SharedMediaStartException(stage);
        setState(() => _error = failure.message);
      }
    } finally {
      identity?.discard();
      if (mounted) setState(() => _starting = false);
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
    if(_busy||_leaving||_mode==_Mode.host)return;
    final pairingCode=await (widget.scanCodeOverride?.call() ??
      Navigator.of(context).push<String>(MaterialPageRoute(builder:(_)=>const _ShareCodeScanner())));
    if(pairingCode==null||!mounted||_leaving)return;
    try{
      final invite=OfflineShareInvite.parse(pairingCode);
      setState((){_invite=invite;_autoAttempted=false;_mode=_Mode.guest;_error=null;});
      if(_state.guestConnected)_advanceInvite();else await _begin(_Mode.guest);
    }catch(_){if(mounted)setState(()=>_error='无效共享配对码，请重新扫码');}
  }

  Future<void> _authenticate(OfflineShareInvite invite) async{
    if(_busy||_authenticating||_leaving||_client!=null)return;
    if(!invite.acceptsConnectedGroup(_state)){
      setState(()=>_authenticating=true);
      setState(()=>_error='已连接的手机与扫码信息不一致，请重新选择设备');
      _autoAttempted=true;
      try{await _p2p.disconnect();}finally{if(mounted)setState(()=>_authenticating=false);}
      return;
    }
    final generation=++_generation;
    setState((){_authenticating=true;_error=null;});
    guest.SharedLibraryClient? next;
    try{
      next=widget.clientFactory?.call(invite.pairing)??guest.SharedLibraryClient(invite.pairing);
      final list=await next.list();
      if(!mounted||_leaving||generation!=_generation||!identical(_invite,invite)||!invite.acceptsConnectedGroup(_state)){
        await next.close();return;
      }
      await _client?.close();
      setState((){_client=next;_items=list;});
    }catch(_){
      await next?.close();
      if(mounted&&!_leaving&&generation==_generation){
        setState(()=>_error='共享身份验证失败，请确认手机并重新扫码');
        _autoAttempted=true;await _p2p.disconnect();
      }
    }finally{if(mounted)setState(()=>_authenticating=false);}
  }

  Future<void> _play(guest.SharedLibraryItem item) async {
    final client = _client;
    if (client == null || _playing || _leaving) return;
    setState(() => _playing = true);
    guest.SharedLibraryPlayback? lease;
    try {
      lease = await client.open(item);
      if (mounted && !_leaving) {
        await NavigationService.toPlayback(
          context,
          lease.request,
          autoMatch: false,
        );
      }
    } catch (_) {
      if (mounted) setState(() => _error = '无法读取影片，请确认共享手机仍在线');
    } finally {
      await lease?.close();
      if (mounted) setState(() => _playing = false);
    }
  }

  String _sizeLabel(int bytes) {
    if(bytes>=1024*1024*1024)return '${(bytes/(1024*1024*1024)).toStringAsFixed(2)} GB';
    return '${(bytes/(1024*1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _receive(guest.SharedLibraryItem item) async{
    final client=_client;
    if(client==null||_transfer!=null||_playing||_leaving||!_state.guestConnected)return;
    final control=SharedTransferControl();
    setState((){_transfer=control;_transferId=item.id;_received=0;_transferSize=item.size;_transferStatus='准备接收';_error=null;});
    try{
      await _downloads.init();
      final directory=await _downloads.sharedImportDirectory();
      if(!mounted||_leaving||control.cancelled||!identical(_client,client)||!_state.guestConnected)throw const SharedTransferPaused();
      if(!_state.notificationPermissionGranted){
        try{_stateChanged(await _p2p.requestNotificationPermission());}catch(_){}
      }
      if(!mounted||_leaving||control.cancelled||!identical(_client,client))throw const SharedTransferPaused();
      await const OfflineSharedTransfer().receive(
        client:client,item:item,directory:directory,availableBytes:()=>_p2p.availableBytes(directory.path),
        control:control,
        beginForeground:()async{
          if(!mounted||_leaving||!_state.guestConnected||control.cancelled)throw const SharedTransferPaused();
          _stateChanged(await _p2p.beginReceive());
        },
        endForeground:()async{_stateChanged(await _p2p.endReceive());},
        onWaiting:(reason){
          if(!mounted||_leaving||!identical(_transfer,control)||_transferStatus==reason)return;
          setState(()=>_transferStatus=reason);
        },
        onProgress:(received,total){
          if(!mounted||_leaving||!identical(_transfer,control))return;
          setState((){_received=received;_transferSize=total;_transferStatus='接收中';});
        },
        adopt:(path,stableId)=>_downloads.importVerifiedSharedFile(path:path,stableId:stableId,title:item.title,episode:item.episode,season:item.season),
      );
      if(mounted&&!_leaving)setState((){_receivedItems.add(item.id);_transferStatus='已接收，可在缓存中离线观看';});
    }on SharedTransferPaused{
      if(mounted&&!_leaving)setState(()=>_transferStatus='已暂停，重连同一共享可继续');
    }on guest.SharedLibraryException catch(error){
      if(mounted&&!_leaving)setState(()=>_transferStatus=error.message);
    }catch(_){
      if(mounted&&!_leaving)setState(()=>_transferStatus='接收中断，已校验的部分保留');
    }finally{
      if(mounted&&identical(_transfer,control))setState(()=>_transfer=null);
    }
  }

  Future<void> _closeTransport() async {
    _transfer?.pause();
    final server = _server, client = _client;
    _server = null;
    _client = null;
    _items = const [];
    try {
      await server?.stop();
    } catch (_) {}
    try {
      await client?.close();
    } catch (_) {}
  }

  Future<void> _stop() async {
    if (_busy) return;
    ++_generation;
    _invite=null;
    _autoAttempted=false;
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
          _busy = false;
          _error = null;
        });
    }
  }

  @override
  void dispose() {
    _leaving = true;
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
    if(_busy||_transfer!=null||_leaving)return;
    const transfer=OfflineSharedTransfer();
    setState(()=>_busy=true);
    try{
      final dir=await _downloads.sharedImportDirectory();
      final summary=await transfer.incompleteSummary(dir);
      if(!mounted||_leaving)return;
      if(summary.count==0){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('没有未完成接收')));return;}
      final confirmed=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
        title:const Text('清理未完成接收？'),
        content:Text('${summary.count} 个未完成文件，共 ${_sizeLabel(summary.bytes)}。仅删除尚未接收完的临时文件，不影响已缓存影片。'),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('取消')),TextButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('清理'))],
      ));
      if(confirmed!=true||!mounted||_leaving)return;
      final count=await transfer.clearIncomplete(dir);
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('已清理 $count 个未完成文件')));
    }catch(_){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('清理暂不可用，请暂停接收或重试')));
    }finally{if(mounted&&_mode==_Mode.choose)setState(()=>_busy=false);}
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
      TextButton(onPressed:_busy?null:()=>_begin(_Mode.guest),child:const Text('手动连接附近设备')),
      TextButton(onPressed:_busy?null:_clearIncomplete,child:const Text('清理未完成接收')),
      const SizedBox(height: 14),
      const Text('两台手机直接配对，无需路由器或移动网络。影片存放在共享手机，观看手机只读取播放数据。'),
    ],
  );

  Widget _hostBody() {
    final server = _server;
    if (server == null)
      return Column(
        children: [
          Text(_error == null ? '正在准备共享' : '共享尚未启动'),
          const SizedBox(height: 12),
          if (!_busy && !_starting)
            OutlinedButton(
              onPressed: () =>
                  _state.groupFormed ? _startServer() : _begin(_Mode.host),
              child: const Text('重试'),
            ),
        ],
      );
    return Column(
      children: [
        const Text('共享已开启'),
        Text('$_shareCount 个已下载影片 · 已连接 ${_state.clientCount} 台设备'),
        const SizedBox(height: 20),
        // No clipboard, network API or logging of the secret pairing code.
        QrImageView(
          data: OfflineShareInvite.encode(server.pairing.toJson(), _state.groupOwnerDeviceAddress),
          size: 230,
          backgroundColor: Colors.white,
        ),
        const SizedBox(height: 10),
        const Text('另一台手机打开巴卡 → 影视右上角扫码 → 扫描此码。首次直连可能需要系统确认。'),
        const SizedBox(height: 8),
        Text(
          _state.foregroundActive
              ? '后台共享服务已开启，息屏时保持运行。划掉应用或强行停止会断开共享。'
              : '当前请保持共享页面开启。结束后点击下方停止共享。',
        ),
      ],
    );
  }

  Widget _guestBody() {
    if (_client != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('已配对 · ${_items.length} 个影片'),
          const SizedBox(height: 12),
          const Text('点影片直接播放；点下载箭头可接收完整原文件。接收时也能观看，播放优先。'),
          if(_transferId!=null&&_transferStatus!=null)...[
            const SizedBox(height:12),
            Text('$_transferStatus · ${_sizeLabel(_received)} / ${_sizeLabel(_transferSize)}'),
            LinearProgressIndicator(value:_transferSize>0?(_received/_transferSize).clamp(0.0,1.0):0),
            if(_transfer!=null)...[
              Text(_state.foregroundActive?'后台接收服务已开启。划掉应用或强行停止会中断，已校验部分保留。':'后台服务未确认开启，请先保持页面打开'),
              TextButton(onPressed:_transfer!.cancelled?null:()=>setState((){_transfer!.pause();_transferStatus='正在暂停';}),child:const Text('暂停接收')),
            ],
          ],
          if (_items.isEmpty) const Text('对方没有可共享的影片'),
          for (final item in _items)
            ListTile(
              leading: const Icon(Icons.movie_outlined),
              title: Text(item.title),
              subtitle: item.episode.isEmpty ? null : Text(item.episode),
              trailing: IconButton(
                tooltip:_receivedItems.contains(item.id)?'已接收到缓存':'接收完整原文件',
                icon:Icon(_receivedItems.contains(item.id)?Icons.download_done:Icons.download_outlined),
                onPressed:_receivedItems.contains(item.id)||_transfer!=null||_playing?null:()=>_receive(item),
              ),
              onTap: _playing ? null : () => _play(item),
            ),
        ],
      );
    }
    if(_authenticating)return const Column(children:[CircularProgressIndicator(),SizedBox(height:12),Text('正在验证共享手机并读取片库')]);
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
        Text(_invite==null?'选择附近已开启共享的手机':'已扫码，正在自动寻找共享手机。如系统隐藏设备标识，可从附近列表手动选择。'),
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
        OutlinedButton.icon(icon:const Icon(Icons.qr_code_scanner),label:const Text('重新扫描共享码'),onPressed:_busy?null:_scanPair),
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
    final error = _error ?? (_state.errorCode != null ? '手机直连暂时不可用，请重试' : null);
    return Scaffold(
      appBar: AppBar(title: const Text('共享影片')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            if (_busy || _starting || _authenticating) const LinearProgressIndicator(),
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
      OfflineShareInvite.parse(value);
    } catch (_) {
      return;
    }
    _done = true;
    try{await _controller.stop();}catch(_){}
    if (mounted) Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('扫描共享配对码')),
    body: MobileScanner(controller: _controller, onDetect: _detected),
  );
}
