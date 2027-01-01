import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baka/app/navigation.dart';
import 'package:baka/instance.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/pages/media_library/media_facet_sheet.dart';
import 'package:baka/services/media/media_facets.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../playback/domain/external_subtitle.dart';
import 'emby_client.dart';
import 'emby_facets.dart';
import 'emby_history.dart';
import 'emby_playback.dart';
import 'emby_request_diagnostics.dart';

part 'emby_detail.dart';

final _log = <String>[];
void _record(String label) {
  if (_log.length >= 100) _log.removeAt(0);
  _log.add('${DateTime.now().toIso8601String()} $label');
}

Future<void> _copyEmbyDiagnostics(BuildContext context) async {
  final entries = EmbyRequestDiagnostics.entries;
  final report = [
    'Baka Emby ${Instances.appVersion}',
    '只记录阶段、协议、HTTP 状态、耗时、分页计数和拒绝分类；不含账号、密码、令牌、影片链接或原始响应',
    if (entries.isEmpty) '暂无本次运行的 Emby 请求记录',
    ...entries,
    ..._log,
  ].join('\n');
  await Clipboard.setData(ClipboardData(text: report));
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已复制 Emby 诊断')));
  }
}

Widget _diagnosticButton(BuildContext context) => IconButton(
  tooltip: '一键复制 Emby 诊断',
  icon: const Icon(Icons.copy_outlined),
  onPressed: () => _copyEmbyDiagnostics(context),
);

typedef EmbyClientFactory = EmbyClient Function(Uri server, String device);

class EmbyPage extends StatefulWidget {
  const EmbyPage({
    super.key,
    this.inHome = false,
    this.clientFactory = EmbyClient.new,
  });
  final bool inHome;
  final EmbyClientFactory clientFactory;
  @override
  EmbyPageState createState() => EmbyPageState();
}

class EmbyPageState extends State<EmbyPage> {
  static const _storage = FlutterSecureStorage();
  static const _key = 'emby.accounts.v1';
  // Home, media manager, and standalone settings can coexist in retained
  // routes. Notify all of them after a successful, persisted account edit.
  static final _accountUpdates = StreamController<List<EmbyAccount>>.broadcast(
    sync: true,
  );
  StreamSubscription<List<EmbyAccount>>? _accountSubscription;
  late Future<List<EmbyAccount>> _accounts = _load();
  bool _saving = false;
  EmbyAccount? _selected;
  bool _searchOpen = false;

  EmbyAccount _activeAccount(List<EmbyAccount> rows) =>
      rows.contains(_selected) ? _selected! : rows.last;

  @override
  void initState() {
    super.initState();
    _accountSubscription = _accountUpdates.stream.listen((values) {
      if (!mounted || _saving) return;
      final previous = _selected;
      setState(() {
        _accounts = Future.value(values);
        _selected = previous == null
            ? null
            : values
                  .where(
                    (a) =>
                        a.server == previous.server &&
                        a.user == previous.user &&
                        a.device == previous.device,
                  )
                  .firstOrNull;
      });
    });
  }

  @override
  void dispose() {
    _accountSubscription?.cancel();
    super.dispose();
  }

  Future<void> openSearch() async {
    if (_searchOpen || _saving) return;
    _searchOpen = true;
    try {
      var rows = await _accounts;
      if (!mounted) return;
      if (rows.isEmpty) {
        await _add(rows);
        if (!mounted) return;
        rows = await _accounts;
      }
      if (!mounted || rows.isEmpty) return;
      await NavigationService.push<void>(
        context,
        _Library(
          _activeAccount(rows),
          searchMode: true,
          clientFactory: widget.clientFactory,
        ),
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法打开搜索，请重新连接 Emby。')));
      }
    } finally {
      _searchOpen = false;
    }
  }

  Future<List<EmbyAccount>> _load() async {
    final value = await _storage.read(key: _key);
    return value == null
        ? []
        : (jsonDecode(value) as List)
              .whereType<Map>()
              .map(EmbyAccount.fromJson)
              .toList();
  }

  Future<void> _save(List<EmbyAccount> values, {EmbyAccount? selected}) async {
    setState(() => _saving = true);
    try {
      await _storage.write(
        key: _key,
        value: jsonEncode(values.map((a) => a.toJson()).toList()),
      );
      if (mounted) {
        setState(() {
          _accounts = Future.value(values);
          _selected = selected;
        });
      }
      _accountUpdates.add(List.unmodifiable(values));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('系统未能保存 Emby 会话。')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _add(List<EmbyAccount> old, [EmbyAccount? previous]) async {
    final result = await showDialog<EmbyAccount>(
      context: context,
      builder: (_) => _Login(previous, widget.clientFactory),
    );
    if (result == null || !mounted) return;
    await _save([
      ...old.where(
        (a) =>
            a != previous &&
            (a.server != result.server || a.user != result.user),
      ),
      result,
    ], selected: result);
  }

  Future<void> _removeAccount(EmbyAccount target) async {
    if (_saving) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这台 Emby 服务器？'),
        content: Text(
          '${target.name} · ${target.server.authority}\n只移除本机保存的登录，不删除已下载影片或观看历史。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _saving) return;
    final latest = await _accounts;
    if (!mounted || _saving || !latest.contains(target)) return;
    final active = _activeAccount(latest);
    final remaining = latest.where((a) => a != target).toList();
    await _save(
      remaining,
      selected: identical(active, target) ? remaining.lastOrNull : active,
    );
  }

  Future<void> _manageServers(List<EmbyAccount> rows) async {
    if (_saving) return;
    final active = _activeAccount(rows);
    final target = await showDialog<EmbyAccount>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('管理 Emby 服务器'),
        content: SizedBox(
          width: double.maxFinite,
          height: (rows.length * 80.0).clamp(80.0, 320.0).toDouble(),
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final account in rows)
                ListTile(
                  title: Text(account.name),
                  subtitle: Text(account.server.authority),
                  leading: Icon(
                    identical(active, account)
                        ? Icons.check_circle_outline
                        : Icons.dns_outlined,
                  ),
                  trailing: IconButton(
                    tooltip: '删除此服务器',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => Navigator.pop(ctx, account),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (target != null && mounted) await _removeAccount(target);
  }

  Widget _home(
    BuildContext context,
    AsyncSnapshot<List<EmbyAccount>> snapshot,
  ) {
    final rows = snapshot.data;
    if (snapshot.hasError) {
      return Center(
        child: OutlinedButton(
          onPressed: () => setState(() => _accounts = _load()),
          child: const Text('读取失败，重试'),
        ),
      );
    }
    if (rows == null) return const Center(child: CircularProgressIndicator());
    if (rows.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.movie_outlined, size: 40),
              const SizedBox(height: 12),
              Text('导入 Emby 片库', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 8),
              const Text('连接一次，以后在这里直接看片。', textAlign: TextAlign.center),
              const SizedBox(height: 20),
              FilledButton.icon(
                onPressed: _saving ? null : () => _add(rows),
                icon: const Icon(Icons.add),
                label: const Text('添加 Emby 服务器'),
              ),
              TextButton.icon(
                onPressed: () => _copyEmbyDiagnostics(context),
                icon: const Icon(Icons.copy_outlined),
                label: const Text('一键复制 Emby 诊断'),
              ),
            ],
          ),
        ),
      );
    }
    final row = _activeAccount(rows);
    return _Library(
      row,
      key: ObjectKey(row),
      clientFactory: widget.clientFactory,
      inHome: true,
      onRelogin: () => _add(rows, row),
      toolbar: Wrap(
        spacing: 4,
        children: [
          _diagnosticButton(context),
          IconButton(
            tooltip: '片库分类',
            icon: const Icon(Icons.video_library_outlined),
            onPressed: () => NavigationService.push<void>(
              context,
              _Library(row, clientFactory: widget.clientFactory),
            ),
          ),
          PopupMenuButton<int>(
            tooltip: 'Emby 服务器',
            icon: const Icon(Icons.dns_outlined),
            enabled: !_saving,
            onSelected: (value) {
              if (value == -1) {
                _add(rows);
              } else if (value == -2) {
                _add(rows, row);
              } else if (value == -3) {
                _manageServers(rows);
              } else {
                final account = rows[value];
                _save([
                  ...rows.where((row) => row != account),
                  account,
                ], selected: account);
              }
            },
            itemBuilder: (_) => [
              for (var i = 0; i < rows.length; i++)
                CheckedPopupMenuItem(
                  value: i,
                  checked: identical(row, rows[i]),
                  child: Text('${rows[i].name} · ${rows[i].server.authority}'),
                ),
              const PopupMenuDivider(),
              const PopupMenuItem(value: -1, child: Text('添加服务器')),
              const PopupMenuItem(value: -2, child: Text('重新登录')),
              const PopupMenuItem(value: -3, child: Text('管理 / 删除服务器')),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<EmbyAccount>>(
    future: _accounts,
    builder: (context, snapshot) {
      if (widget.inHome) return _home(context, snapshot);
      final rows = snapshot.data;
      return Scaffold(
        appBar: AppBar(
          title: const Text('Emby'),
          actions: [
            _diagnosticButton(context),
            IconButton(
              tooltip: '添加 Emby 服务器',
              icon: const Icon(Icons.add),
              onPressed: rows == null || _saving ? null : () => _add(rows),
            ),
          ],
        ),
        body: snapshot.hasError
            ? Center(
                child: OutlinedButton(
                  onPressed: () => setState(() => _accounts = _load()),
                  child: const Text('读取失败，重试'),
                ),
              )
            : rows == null
            ? const Center(child: CircularProgressIndicator())
            : rows.isEmpty
            ? Center(
                child: FilledButton(
                  onPressed: _saving ? null : () => _add(rows),
                  child: const Text('添加 Emby 服务器'),
                ),
              )
            : ListView.builder(
                itemCount: rows.length,
                itemBuilder: (_, i) {
                  final row = rows[i];
                  return ListTile(
                    leading: const Icon(Icons.dns_outlined),
                    title: Text(row.server.authority),
                    subtitle: Text(row.name),
                    onTap: () => NavigationService.push<void>(
                      context,
                      _Library(row, clientFactory: widget.clientFactory),
                    ),
                    trailing: PopupMenuButton<bool>(
                      enabled: !_saving,
                      onSelected: (relogin) async {
                        if (relogin) {
                          await _add(rows, row);
                          return;
                        }
                        await _removeAccount(row);
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: true, child: Text('重新登录')),
                        PopupMenuItem(value: false, child: Text('删除服务器登录')),
                      ],
                    ),
                  );
                },
              ),
      );
    },
  );
}

class _Login extends StatefulWidget {
  const _Login(this.previous, this.clientFactory);
  final EmbyAccount? previous;
  final EmbyClientFactory clientFactory;
  @override
  State<_Login> createState() => _LoginState();
}

class _LoginState extends State<_Login> {
  late final _server = TextEditingController(
    text: widget.previous?.server.toString(),
  );
  late final _name = TextEditingController(text: widget.previous?.name);
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;
  @override
  void dispose() {
    _server.dispose();
    _name.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    EmbyClient? client;
    try {
      if (_name.text.trim().isEmpty) throw const EmbyError('请输入用户名。');
      client = widget.clientFactory(
        EmbyClient.parseServer(_server.text),
        widget.previous?.device ?? nonce(),
      );
      final account = await client.login(_name.text.trim(), _password.text);
      _record('登录成功');
      if (mounted) Navigator.pop(context, account);
    } on EmbyError catch (e) {
      _record('登录失败');
      if (mounted) setState(() => _error = e.message);
    } finally {
      client?.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('连接 Emby'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          enabled: !_busy,
          controller: _server,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'HTTPS 服务器地址',
            hintText: 'https://example.com:443',
          ),
        ),
        TextField(
          enabled: !_busy,
          controller: _name,
          autocorrect: false,
          decoration: const InputDecoration(labelText: '用户名'),
        ),
        TextField(
          enabled: !_busy,
          controller: _password,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: const InputDecoration(labelText: '密码'),
          onSubmitted: (_) => _submit(),
        ),
        if (_error case final error?)
          Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(_busy ? '连接中…' : '登录'),
      ),
    ],
  );
}

class _Library extends StatefulWidget {
  const _Library(
    this.account, {
    super.key,
    this.parent,
    this.inHome = false,
    this.searchMode = false,
    this.toolbar,
    this.onRelogin,
    this.clientFactory = EmbyClient.new,
  });
  final EmbyAccount account;
  final EmbyItem? parent;
  final bool inHome;
  final bool searchMode;
  final Widget? toolbar;
  final Future<void> Function()? onRelogin;
  final EmbyClientFactory clientFactory;
  @override
  State<_Library> createState() => _LibraryState();
}

class _LibraryState extends State<_Library> {
  late final _client = widget.clientFactory(
    widget.account.server,
    widget.account.device,
  );
  late EmbyHistory history;
  bool ready = false;
  late final _storageReady = SharedPreferences.getInstance().then((prefs) {
    history = EmbyHistory(prefs, widget.account);
    if (mounted) setState(() => ready = true);
  });
  final _items = <EmbyItem>[];
  bool _loading = false,
      _more = false,
      _opening = false,
      _seriesRouteOpen = false;
  String? _error;
  int? _errorStatus;
  String? _searchTerm;
  int _generation = 0;
  int _nextStart = 0;
  final _query = TextEditingController();
  final _catalogScroll = ScrollController();
  Timer? _autoPageTimer;
  bool _pagingCheckScheduled = false;
  String _kind = 'all';
  MediaFacetFilter _facets = const MediaFacetFilter();
  bool get _canFilter => widget.inHome || widget.searchMode;
  bool get _filterActive => _canFilter && (_kind != 'all' || _facets.active);
  List<EmbyItem> get _visibleItems => !_filterActive
      ? _items
      : _items
            .where(
              (row) =>
                  (_kind == 'all' || row.type == _kind) &&
                  (!_facets.active || _facets.matches(embyFacets(row.raw))),
            )
            .toList(growable: false);

  Future<void> _selectFacets() async {
    final all = _items.map((row) => embyFacets(row.raw)).toList();
    final countries = {for (final f in all) ...f.countryCodes}.toList()..sort();
    final genres = {for (final f in all) ...f.genres}.toList()..sort();
    final decades = {
      for (final f in all)
        if (f.decade != null) f.decade!,
    }.toList()..sort((a, b) => b.compareTo(a));
    final selected = await showModalBottomSheet<MediaFacetFilter>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => MediaFacetSheet(
        initial: _facets,
        countries: countries,
        genres: genres,
        decades: decades,
      ),
    );
    if (mounted && selected != null) {
      if (_catalogScroll.hasClients) _catalogScroll.jumpTo(0);
      setState(() => _facets = selected);
    }
  }

  Widget _filterBar(int count) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12),
    child: Row(
      children: [
        DropdownButton<String>(
          value: _kind,
          isDense: true,
          items: const [
            DropdownMenuItem(value: 'all', child: Text('全部')),
            DropdownMenuItem(value: 'Movie', child: Text('电影')),
            DropdownMenuItem(value: 'Series', child: Text('剧集')),
          ],
          onChanged: (value) {
            if (value != null) _setKind(value);
          },
        ),
        const SizedBox(width: 6),
        TextButton.icon(
          onPressed: _selectFacets,
          icon: const Icon(Icons.tune, size: 18),
          label: Text(_facets.active ? '筛选中' : '分类筛选'),
        ),
        Expanded(
          child: Text(
            _filterActive
                ? '$count/${_items.length} 已加载'
                : '${_items.length} 已加载',
            textAlign: TextAlign.end,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
  );

  void _setKind(String next, {bool clearFacets = false}) {
    if (next == _kind) {
      if (clearFacets) setState(() => _facets = const MediaFacetFilter());
      return;
    }
    _autoPageTimer?.cancel();
    _autoPageTimer = null;
    if (_catalogScroll.hasClients) _catalogScroll.jumpTo(0);
    setState(() {
      _kind = next;
      if (clearFacets) _facets = const MediaFacetFilter();
      _items.clear();
      _nextStart = 0;
      _more = false;
    });
    _load(replace: true);
  }

  @override
  void initState() {
    super.initState();
    _catalogScroll.addListener(_schedulePagingCheck);
    _storageReady.catchError((Object _) {
      _notice('本机历史读取失败，请重试。');
    });
    if (!widget.searchMode) _load();
  }

  @override
  void dispose() {
    _autoPageTimer?.cancel();
    _catalogScroll.removeListener(_schedulePagingCheck);
    _catalogScroll.dispose();
    _query.dispose();
    _client.close();
    super.dispose();
  }

  void _submit(String value) {
    final term = value.trim();
    if (term.isEmpty) return;
    if (ready) history.submit(term);
    _autoPageTimer?.cancel();
    _autoPageTimer = null;
    if (_catalogScroll.hasClients) _catalogScroll.jumpTo(0);
    FocusScope.of(context).unfocus();
    setState(() {
      _items.clear();
      _more = false;
      _nextStart = 0;
      _searchTerm = term;
    });
    _load(replace: true);
  }

  Future<void> _load({bool more = false, bool replace = false}) async {
    if ((_loading && !replace) ||
        (more && !_more) ||
        (widget.searchMode && _searchTerm == null)) {
      return;
    }
    _autoPageTimer?.cancel();
    _autoPageTimer = null;
    final generation = ++_generation;
    _record('分页开始 offset=${more ? _nextStart : 0} auto=$more');
    setState(() {
      _loading = true;
      _error = null;
      _errorStatus = null;
    });
    try {
      final start = more ? _nextStart : 0;
      final items = widget.inHome || widget.searchMode
          ? await _client.homeCatalog(
              widget.account,
              start: start,
              searchTerm: _searchTerm,
              itemType: _kind == 'all' ? null : _kind,
            )
          : await _client.library(
              widget.account,
              parent: widget.parent?.id,
              start: start,
            );
      if (mounted && generation == _generation) {
        setState(() {
          if (!more) _items.clear();
          final seen = _items.map((item) => item.id).toSet();
          final fresh = items.where((item) => seen.add(item.id)).toList();
          _items.addAll(
            fresh.map(
              (item) => EmbyHistory.withSeriesParent(item, widget.parent),
            ),
          );
          _nextStart = start + items.length;
          if (widget.parent?.type == 'Season' ||
              widget.parent?.type == 'Series') {
            _items.sort(EmbyItem.compare);
          }
          _more =
              (widget.inHome || widget.searchMode || widget.parent != null) &&
              items.length == 50 &&
              fresh.isNotEmpty;
          _record(
            '分页完成 offset=$_nextStart rows=${items.length} total=${_items.length} more=$_more',
          );
        });
      }
    } on EmbyError catch (e) {
      _record('${widget.searchMode ? '搜索' : '片库'}失败');
      if (mounted && generation == _generation) {
        setState(() {
          _error = e.message;
          _errorStatus = e.statusCode;
          if (e.statusCode == 401 || e.statusCode == 403) {
            _items.clear();
            _more = false;
            _nextStart = 0;
            _client.clearPosters();
          }
        });
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  void _acceptOpenedMetadata(EmbyItem opened, EmbyItem detail) {
    if (!mounted || opened.id != detail.id || opened.type != detail.type)
      return;
    final index = _items.indexWhere(
      (item) => item.id == opened.id && item.type == opened.type,
    );
    if (index < 0 || !identical(_items[index], opened)) return;
    final keys = [
      'Genres',
      'ProductionLocations',
      'ProductionYear',
      'Overview',
    ];
    final fields = <String, Object?>{
      for (final key in keys)
        if (detail.raw[key] != null) key: detail.raw[key],
    };
    if (fields.isEmpty) return;
    setState(() => _items[index] = EmbyItem({..._items[index].raw, ...fields}));
  }

  void _notice(String info) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(info)));
    }
  }

  Future<bool> _approveVideoOrigin(Uri origin) async {
    if (!mounted) return false;
    return history.authorize(
      origin,
      () => showDialog<RouteConsent>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('连接外部视频线路？'),
          content: Text(
            'Emby 将这部片重定向到 ${origin.authority}。只向该地址请求视频，不发送 Emby 登录信息。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialog, RouteConsent.once),
              child: const Text('仅本次'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, RouteConsent.remember),
              child: const Text('记住此线路'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _open(
    EmbyItem item, {
    bool? direct,
    EmbyItem? series,
    bool explicitResume = false,
  }) async {
    if (_opening) return;
    if (item.folder) {
      if (item.type == 'Series') {
        if (_seriesRouteOpen) return;
        _seriesRouteOpen = true;
        try {
          await NavigationService.push<void>(
            context,
            _SeriesDetail(item, this),
          );
        } finally {
          _seriesRouteOpen = false;
        }
        return;
      }
      await NavigationService.push<void>(
        context,
        _Library(
          widget.account,
          parent: item,
          clientFactory: widget.clientFactory,
        ),
      );
      return;
    }
    setState(() => _opening = true);
    try {
      await _storageReady;
      final sources = await _client.sources(widget.account, item);
      if (!mounted) return;
      final saved = history.get(item.id);
      final source =
          sources.where((s) => s.id == saved?['source']).firstOrNull ??
          sources.first;
      if (direct ?? (item.type == 'Episode')) {
        await _play(
          item,
          EmbySelection(source),
          resumePosition(item, source, saved),
          series: series,
          explicitResume: explicitResume,
        );
      } else {
        await NavigationService.push<void>(
          context,
          _Detail(item, sources, source, this),
        );
      }
    } on EmbyError catch (e) {
      _notice(e.message);
    } catch (_) {
      _notice('读取影片信息失败。');
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _play(
    EmbyItem item,
    EmbySelection choice,
    int position, {
    bool allowCrossResume = true,
    bool explicitResume = false,
    EmbyItem? series,
  }) async {
    // Use an actual parent identity from the authorized catalog, not title matching.
    final seriesId = item.raw['SeriesId'];
    final seriesName = item.raw['SeriesName'];
    final parent =
        series ??
        (item.type == 'Episode' && seriesId is String && seriesId.isNotEmpty
            ? EmbyItem({
                'Id': seriesId,
                'Name': seriesName is String ? seriesName : item.title,
                'Type': 'Series',
              })
            : null);
    final account = widget.account;
    var current = (
      item: item,
      choice: choice,
      position: position,
      explicitResume: explicitResume,
    );
    var crossResume = allowCrossResume;
    while (mounted && identical(account, widget.account)) {
      final next = await _playOne(
        current.item,
        current.choice,
        current.position,
        allowCrossResume: crossResume,
        series: parent,
        explicitResume: current.explicitResume,
      );
      if (next == null) break;
      current = next;
      crossResume = true;
    }
  }

  Future<
    ({EmbyItem item, EmbySelection choice, int position, bool explicitResume})?
  >
  _playOne(
    EmbyItem item,
    EmbySelection choice,
    int position, {
    required bool allowCrossResume,
    required bool explicitResume,
    required EmbyItem? series,
  }) async {
    final account = widget.account;
    ({EmbyItem item, EmbySelection choice, int position, bool explicitResume})?
    next;
    Future<bool> pick(BuildContext playerContext) async {
      if (series == null || !mounted || !identical(account, widget.account))
        return false;
      var selectedExplicitResume = false;
      final selected = await showModalBottomSheet<EmbyItem>(
        context: playerContext,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _EmbyEpisodeSheet(
          series,
          this,
          currentId: item.id,
          onExplicitResume: () => selectedExplicitResume = true,
        ),
      );
      if (!playerContext.mounted ||
          !mounted ||
          !identical(account, widget.account) ||
          selected == null ||
          selected.id == item.id ||
          selected.type != 'Episode')
        return false;
      try {
        final sources = await _client.sources(account, selected);
        if (!playerContext.mounted ||
            !mounted ||
            !identical(account, widget.account) ||
            ModalRoute.of(playerContext)?.isCurrent != true)
          return false;
        final saved = history.get(selected.id);
        final source =
            sources.where((s) => s.id == saved?['source']).firstOrNull ??
            sources.first;
        next = (
          item: selected,
          choice: EmbySelection(source),
          position: resumePosition(selected, source, saved),
          explicitResume: selectedExplicitResume,
        );
        return true;
      } on EmbyError catch (e) {
        if (playerContext.mounted) _notice(e.message);
      } catch (_) {
        if (playerContext.mounted) _notice('无法读取所选剧集的播放线路，请重试。');
      }
      return false;
    }

    EmbyStream? stream;
    int? response;
    try {
      final playback = _client.directSource(
        widget.account,
        item,
        choice.source,
      );
      if (!mounted || !identical(account, widget.account)) return null;
      stream = await EmbyStream.open(
        playback.url,
        _client.headers(widget.account),
        (code) {
          if (response != code) {
            _record(code == 0 ? '原画请求中断' : '原画请求失败 HTTP $code');
          }
          response = code;
        },
        approveExternalOrigin: _approveVideoOrigin,
      );
      if (!mounted || !identical(account, widget.account)) return null;
      _record('已获得原画直放地址');
      await NavigationService.toPlayback(
        context,
        PlaybackRequest(
          source: '_local',
          externalSubtitles: playback.subtitles,
          metadata: {
            'title': item.title,
            'episodeTitle': item.title,
            'localFilePath': stream.url.toString(),
            'id': 0,
            'embyDirect': true,
            if (series != null && item.type == 'Episode')
              'directEpisodePicker': pick,
            'embyPlayback': EmbyPlayback(
              widget.account,
              item,
              choice,
              history,
              Duration(milliseconds: position),
              _record,
              explicitResume: explicitResume,
              crossResume: allowCrossResume
                  ? history.crossResumeFor(item, choice.source)
                  : null,
            ),
          },
        ),
        autoMatch: false,
      );
      if (response case final code?) {
        _notice(switch (code) {
          0 => '视频线路请求中断。',
          310 => '视频线路跳转循环或地址无效。',
          311 => '已阻止不安全的视频线路跳转。',
          312 => '未允许连接外部视频线路。',
          _ => '视频请求失败（HTTP $code）。',
        });
      }
    } on EmbyError catch (e) {
      _record('直放准备失败');
      _notice(e.message);
    } catch (_) {
      _record('播放器启动失败');
      _notice('无法打开播放器。');
    } finally {
      await stream?.close();
    }
    return next;
  }

  @override
  Widget build(BuildContext context) {
    final refresh = IconButton(
      tooltip: '刷新',
      icon: const Icon(Icons.refresh),
      onPressed: _loading || _opening ? null : () => _load(),
    );
    if (widget.searchMode) {
      return Scaffold(
        appBar: AppBar(
          title: TextField(
            controller: _query,
            autofocus: true,
            textInputAction: TextInputAction.search,
            maxLength: 150,
            onChanged: (_) => setState(() {}),
            onSubmitted: _submit,
            decoration: const InputDecoration(
              hintText: '搜索 Emby 片库',
              counterText: '',
              border: InputBorder.none,
            ),
          ),
          actions: [
            IconButton(
              tooltip: '搜索',
              icon: const Icon(Icons.search),
              onPressed: () => _submit(_query.text),
            ),
          ],
        ),
        body: _query.text.trim().isEmpty && ready ? searches() : _content(),
      );
    }
    if (widget.inHome) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.account.server.authority,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (widget.toolbar != null) widget.toolbar!,
                refresh,
              ],
            ),
          ),
          Row(
            children: [
              TextButton.icon(
                onPressed: ready ? () => manage(false) : null,
                icon: const Icon(Icons.history),
                label: const Text('播放历史'),
              ),
              const Spacer(),
              TextButton.icon(
                onPressed: ready ? () => manage(true) : null,
                icon: const Icon(Icons.settings_outlined),
                label: const Text('线路设置'),
              ),
            ],
          ),
          Expanded(child: _content()),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.parent?.title ?? 'Emby 片库'),
        actions: [refresh],
      ),
      body: _content(),
    );
  }

  Widget cover(EmbyItem item) => Center(
    child: SizedBox(
      width: 112,
      height: 166,
      child: _Poster(
        key: ValueKey((item.id, item.raw['ImageTags']?['Primary'])),
        item: item,
        load: () => _client.poster(widget.account, item),
        open: null,
      ),
    ),
  );

  Widget searches() {
    final terms = history.terms;
    if (terms.isEmpty) return const Center(child: Text('输入电影或剧集名称'));
    return ListView(
      children: [
        ListTile(
          title: const Text('最近搜索'),
          trailing: TextButton(
            onPressed: () {
              history.saveTerms([]);
              setState(() {});
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: const Text('已清空搜索历史'),
                  action: SnackBarAction(
                    label: '撤销',
                    onPressed: () {
                      history.saveTerms([...history.terms, ...terms]);
                      if (mounted) setState(() {});
                    },
                  ),
                ),
              );
            },
            child: const Text('清空'),
          ),
        ),
        for (final term in terms)
          ListTile(
            title: Text(term),
            onTap: () {
              _query.text = term;
              _submit(term);
            },
            trailing: IconButton(
              tooltip: '删除',
              onPressed: () {
                history.saveTerms(terms.where((t) => t != term));
                setState(() {});
              },
              icon: const Icon(Icons.close),
            ),
          ),
      ],
    );
  }

  Future<void> manage(bool routes) => NavigationService.push<void>(
    context,
    StatefulBuilder(
      builder: (page, refresh) {
        final entries = routes ? history.approved : history.recent;
        return Scaffold(
          appBar: AppBar(title: Text(routes ? '线路设置' : '播放历史')),
          body: entries.isEmpty
              ? Center(child: Text(routes ? '尚未记住外部线路' : '暂无播放历史'))
              : ListView.builder(
                  itemCount: entries.length,
                  itemBuilder: (_, i) {
                    final key = entries[i];
                    if (routes) {
                      return ListTile(
                        title: Text(key),
                        trailing: TextButton(
                          onPressed: () {
                            history.revoke(key);
                            refresh(() {});
                          },
                          child: const Text('撤销'),
                        ),
                      );
                    }
                    final saved = history.get(key);
                    if (saved == null) return const SizedBox.shrink();
                    final item = EmbyItem(saved);
                    final done = saved['done'] == true;
                    final int length = saved['duration'],
                        position = saved['position'];
                    return ListTile(
                      title: Text(
                        [
                          saved['SeriesName'],
                          if (item.season != null) '第 ${item.season} 季',
                          item.label,
                        ].whereType<String>().join(' · '),
                      ),
                      subtitle: Text(
                        done
                            ? '已看完'
                            : length > 0
                            ? '${(position * 100 / length).floor()}%'
                            : '已播放 ${position ~/ 1000} 秒',
                      ),
                      onTap: () async {
                        await _open(item, direct: !done, explicitResume: !done);
                        if (page.mounted) refresh(() {});
                      },
                      trailing: IconButton(
                        tooltip: '删除历史',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () {
                          history.hide(key);
                          refresh(() {});
                        },
                      ),
                    );
                  },
                ),
        );
      },
    ),
  );

  Widget episodes() {
    final resume = ready ? history.resumeEpisode(_items) : null;
    return ListView.builder(
      controller: _catalogScroll,
      itemCount: _items.length + (_more ? 1 : 0) + (resume == null ? 0 : 1),
      itemBuilder: (_, i) {
        if (resume != null) {
          if (i == 0)
            return ListTile(
              leading: const Icon(Icons.play_circle_outline),
              title: Text('继续观看 · ${resume.label}'),
              onTap: _opening
                  ? null
                  : () => _open(resume, direct: true, explicitResume: true),
            );
          i--;
        }
        if (i == _items.length) {
          return _pagingFooter();
        }
        final item = _items[i];
        return ListTile(
          title: Text.rich(
            TextSpan(
              children: [
                if (item.episode != null)
                  TextSpan(
                    text: '第 ${item.episode} 集 · ',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                TextSpan(text: item.title),
              ],
            ),
          ),
          onTap: _opening ? null : () => _open(item),
          trailing: item.folder
              ? null
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '版本与轨道',
                      onPressed: _opening
                          ? null
                          : () => _open(item, direct: false),
                      icon: const Icon(Icons.tune),
                    ),
                    IconButton(
                      tooltip: '下载',
                      onPressed: () async {
                        final added = await downloads.enqueueEmby(
                          widget.account,
                          item,
                        );
                        _notice(added ? '已加入下载列表' : '下载列表已有此影片');
                      },
                      icon: const Icon(Icons.download_rounded),
                    ),
                  ],
                ),
        );
      },
    );
  }

  bool get _canAutoPage =>
      mounted &&
      _more &&
      !_loading &&
      !_opening &&
      _error == null &&
      (!widget.searchMode ||
          (_searchTerm != null && _query.text.trim() == _searchTerm)) &&
      TickerMode.of(context) &&
      (ModalRoute.of(context)?.isCurrent ?? true);

  // A sparse filtered grid may never produce a scroll notification.
  bool get _nearEnd {
    if (!_catalogScroll.hasClients) return _visibleItems.isEmpty;
    final position = _catalogScroll.position;
    return position.hasContentDimensions && position.extentAfter < 400;
  }

  void _schedulePagingCheck() {
    if (_pagingCheckScheduled) return;
    _pagingCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pagingCheckScheduled = false;
      if (mounted) _considerAutoPage();
    });
  }

  void _considerAutoPage() {
    if (!_canAutoPage || !_nearEnd || _autoPageTimer != null) return;
    final generation = _generation;
    // Pace sparse-filter requests; never have multiple automatic pages in flight.
    _autoPageTimer = Timer(const Duration(milliseconds: 200), () {
      _autoPageTimer = null;
      if (mounted && generation == _generation && _canAutoPage && _nearEnd) {
        _load(more: true);
      }
    });
  }

  Widget _pagingFooter() => Center(
    child: _loading
        ? const SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : Text(_error == null ? '自动续页' : '加载失败，请重试'),
  );

  bool _onCatalogScroll(ScrollNotification notification) {
    if (notification.depth == 0 &&
        notification.metrics.axis == Axis.vertical &&
        notification is ScrollUpdateNotification &&
        notification.metrics.extentAfter < 400) {
      _schedulePagingCheck();
    }
    return false;
  }

  Widget _continueWatching() {
    final entries = <Map>[];
    for (final id in history.recent) {
      final saved = history.get(id);
      if (saved == null ||
          saved['done'] == true ||
          (saved['position'] as int? ?? 0) <= 0)
        continue;
      entries.add(saved);
      if (entries.length >= 8) break;
    }
    if (entries.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Text('继续观看', style: Theme.of(context).textTheme.titleMedium),
        ),
        SizedBox(
          height: 152,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: entries.length,
            separatorBuilder: (_, _) => const SizedBox(width: 8),
            itemBuilder: (_, i) {
              final saved = entries[i];
              final item = EmbyItem(saved);
              final length = saved['duration'] as int? ?? 0;
              final position = saved['position'] as int? ?? 0;
              return SizedBox(
                width: 104,
                child: Column(
                  children: [
                    Expanded(
                      child: _Poster(
                        key: ValueKey('resume-${item.id}'),
                        item: item,
                        load: () => _client.poster(widget.account, item),
                        open: _opening
                            ? null
                            : () => _open(
                                item,
                                direct: true,
                                explicitResume: true,
                              ),
                      ),
                    ),
                    if (length > 0)
                      LinearProgressIndicator(
                        value: (position / length).clamp(0.0, 1.0).toDouble(),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _content() {
    final visible = _visibleItems;
    _schedulePagingCheck();
    return Column(
      children: [
        if (_canFilter && (_items.isNotEmpty || _filterActive))
          _filterBar(visible.length),
        if (widget.parent case final parent?
            when parent.type == 'Season' || parent.type == 'Series')
          cover(parent),
        if (widget.inHome &&
            !_filterActive &&
            ready &&
            _error == null &&
            _items.isNotEmpty)
          _continueWatching(),
        if (_opening || (_loading && _items.isNotEmpty))
          const LinearProgressIndicator(),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Column(
              children: [
                Text(
                  _errorStatus == null ? error : 'HTTP $_errorStatus · $error',
                  textAlign: TextAlign.center,
                ),
                if (_errorStatus == 403)
                  const Text(
                    '服务器拒绝了请求，不能仅凭此判断账号被封。',
                    textAlign: TextAlign.center,
                  ),
                Wrap(
                  alignment: WrapAlignment.center,
                  children: [
                    TextButton(
                      onPressed: () => _load(),
                      child: const Text('重试'),
                    ),
                    if (widget.onRelogin != null &&
                        (_errorStatus == 401 || _errorStatus == 403))
                      TextButton(
                        onPressed: () {
                          widget.onRelogin!();
                        },
                        child: const Text('重新登录'),
                      ),
                    TextButton(
                      onPressed: () => _copyEmbyDiagnostics(context),
                      child: const Text('复制诊断'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onCatalogScroll,
            child: _items.isEmpty
                ? Center(
                    child: _loading
                        ? const CircularProgressIndicator()
                        : Text(
                            widget.searchMode
                                ? (_error != null
                                      ? '无法搜索片库'
                                      : _searchTerm == null
                                      ? '输入电影或剧集名称'
                                      : '没有找到匹配的影片')
                                : (_error != null
                                      ? '无法载入片库'
                                      : _filterActive
                                      ? '没有符合条件的影片'
                                      : '这个片库没有媒体'),
                          ),
                  )
                : _filterActive && visible.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_more && _error == null) ...[
                          const CircularProgressIndicator(),
                          const SizedBox(height: 12),
                          const Text('正在继续查找符合条件的影片'),
                        ] else
                          const Text('已加载的影片中暂无匹配项'),
                        TextButton(
                          onPressed: () => _setKind('all', clearFacets: true),
                          child: const Text('重置筛选'),
                        ),
                      ],
                    ),
                  )
                : _items.any((i) => i.type == 'Episode')
                ? episodes()
                : GridView.builder(
                    controller: _catalogScroll,
                    padding: const EdgeInsets.all(12),
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 148,
                          childAspectRatio: .62,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                        ),
                    itemCount: visible.length + (_more ? 1 : 0),
                    itemBuilder: (_, i) {
                      if (i == visible.length) {
                        return _pagingFooter();
                      }
                      final row = visible[i];
                      return Stack(
                        fit: StackFit.expand,
                        children: [
                          _Poster(
                            key: ValueKey((
                              row.id,
                              row.raw['ImageTags']?['Primary'],
                            )),
                            item: row,
                            load: () => _client.poster(widget.account, row),
                            open: _opening ? null : () => _open(row),
                          ),
                          if (!row.folder)
                            Positioned(
                              top: 0,
                              right: 0,
                              child: IconButton.filledTonal(
                                tooltip: '下载',
                                icon: const Icon(Icons.download_rounded),
                                onPressed: () async {
                                  final added = await downloads.enqueueEmby(
                                    widget.account,
                                    row,
                                  );
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          added ? '已加入下载列表' : '下载列表已有此影片',
                                        ),
                                      ),
                                    );
                                  }
                                },
                              ),
                            ),
                        ],
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }
}

class _Poster extends StatefulWidget {
  const _Poster({
    required this.item,
    required this.load,
    required this.open,
    super.key,
  });
  final EmbyItem item;
  final Future<List<int>> Function() load;
  final VoidCallback? open;
  @override
  State<_Poster> createState() => _PosterState();
}

class _PosterState extends State<_Poster> {
  late final Future<Uint8List>? _image = widget.item.image
      ? widget.load().then(Uint8List.fromList)
      : null;
  @override
  Widget build(BuildContext context) => Card(
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: widget.open,
      child: Column(
        children: [
          Expanded(
            child: FutureBuilder<Uint8List>(
              future: _image,
              builder: (_, snapshot) {
                final fallback = Center(
                  child: Icon(
                    widget.item.folder
                        ? Icons.folder_outlined
                        : Icons.movie_outlined,
                  ),
                );
                final image = snapshot.data;
                return image == null || image.isEmpty
                    ? fallback
                    : Image.memory(
                        image,
                        width: double.infinity,
                        fit: BoxFit.cover,
                        cacheWidth: 300,
                        errorBuilder: (_, _, _) => fallback,
                      );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(6),
            child: Text(
              widget.item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    ),
  );
}
