import 'dart:async';
import 'dart:convert';

import 'package:baka/emby/emby_client.dart';
import 'package:baka/emby/emby_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FixtureClient extends EmbyClient {
  _FixtureClient(super.server, super.device);
  @override
  Future<EmbyItem> itemDetails(EmbyAccount account, EmbyItem item) async =>
      EmbyItem({...item.raw, 'Overview': '授权影片简介', 'ProductionYear': 2024});
  @override
  Future<List<EmbySource>> sources(EmbyAccount account, EmbyItem item) async =>
      [
        for (final n in [1, 2])
          EmbySource(
            {
              'Id': 'v$n',
              'Name': '剪辑$n',
              'RunTimeTicks': 1200000000,
              'MediaStreams': [
                {
                  'Type': 'Video',
                  'Index': 0,
                  'Height': 1080,
                  'Codec': n == 1 ? 'HEVC' : 'AVC',
                },
                {'Type': 'Audio', 'Index': n, 'Language': '声音$n'},
                {
                  'Type': 'Subtitle',
                  'Index': n + 4,
                  'Language': '文本$n',
                  'IsExternal': n == 2,
                  'IsTextSubtitleStream': true,
                },
              ],
            },
            'mkv',
            null,
          ),
      ];
  static int catalogs = 0;
  static final searches = <String>[];
  static Completer<List<EmbyItem>>? delayed;
  @override
  Future<EmbyAccount> login(String username, String password) async =>
      EmbyAccount(server, 'fixture-user', username, 'fixture-token', device);

  @override
  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async {
    if (searchTerm != null) {
      searches.add(searchTerm);
      if (searchTerm == '旧结果') return delayed!.future;
      if (searchTerm == '没结果') return [];
      return [
        EmbyItem({
          'Id': 'search-1',
          'Name': '找到：$searchTerm',
          'Type': 'Series',
        }),
      ];
    }
    catalogs++;
    return [
      EmbyItem({
        'Id': 'movie-1',
        'Name': '测试电影',
        'Type': 'Movie',
        'RunTimeTicks': 1200000000,
        'UserData': {'PlaybackPositionTicks': 600000000},
      }),
    ];
  }
}

class _SeriesFixtureClient extends _FixtureClient {
  _SeriesFixtureClient(super.server, super.device);
  static int childCalls = 0;
  @override
  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async => [
    EmbyItem({'Id': 'series-1', 'Name': '测试剧集', 'Type': 'Series'}),
  ];
  @override
  Future<List<EmbyItem>> library(
    EmbyAccount account, {
    String? parent,
    int start = 0,
  }) async {
    childCalls++;
    if (parent == 'series-1')
      return [
        EmbyItem({
          'Id': 'season-1',
          'Name': '第一季',
          'Type': 'Season',
          'SeriesId': 'series-1',
          'IndexNumber': 1,
        }),
      ];
    if (parent == 'season-1')
      return [
        EmbyItem({
          'Id': 'ep-1',
          'Name': '测试第一集',
          'Type': 'Episode',
          'SeriesId': 'series-1',
          'ParentIndexNumber': 1,
          'IndexNumber': 1,
        }),
      ];
    return [];
  }
}

class _FacetFixtureClient extends _FixtureClient {
  _FacetFixtureClient(super.server, super.device);
  static int calls = 0;
  @override
  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async {
    calls++;
    return [
      EmbyItem({
        'Id': 'doc',
        'Name': '测试纪录片',
        'Type': 'Series',
        'Genres': ['Documentary'],
        'ProductionLocations': ['Japan'],
        'ProductionYear': 2024,
      }),
      EmbyItem({
        'Id': 'film',
        'Name': '测试普通电影',
        'Type': 'Movie',
        'Genres': ['Drama'],
        'ProductionLocations': ['United States'],
        'ProductionYear': 1999,
      }),
    ];
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets(
    'Emby filter does not request extra pages after the catalog is exhausted',
    (tester) async {
      _FacetFixtureClient.calls = 0;
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([
          EmbyAccount(
            Uri.parse('https://fixture.test'),
            'uid',
            'name',
            'token',
            'device',
          ).toJson(),
        ]),
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmbyPage(
              inHome: true,
              clientFactory: _FacetFixtureClient.new,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('测试纪录片'), findsOneWidget);
      expect(find.text('测试普通电影'), findsOneWidget);
      await tester.tap(find.text('分类筛选'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilterChip, '纪录片'));
      await tester.tap(find.text('应用筛选'));
      await tester.pumpAndSettle();
      expect(find.text('测试纪录片'), findsOneWidget);
      expect(find.text('测试普通电影'), findsNothing);
      expect(_FacetFixtureClient.calls, 1);
    },
  );
  testWidgets(
    'series poster opens compact detail first and season/episode selection is explicit',
    (tester) async {
      _SeriesFixtureClient.childCalls = 0;
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([
          EmbyAccount(
            Uri.parse('https://fixture.test'),
            'uid',
            'name',
            'token',
            'device',
          ).toJson(),
        ]),
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmbyPage(
              inHome: true,
              clientFactory: _SeriesFixtureClient.new,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试剧集').first);
      await tester.pumpAndSettle();
      expect(find.text('授权影片简介'), findsOneWidget);
      expect(find.text('选集'), findsOneWidget);
      expect(_SeriesFixtureClient.childCalls, 0);
      await tester.tap(find.text('选集'));
      await tester.pumpAndSettle();
      expect(_SeriesFixtureClient.childCalls, 1);
      await tester.tap(find.text('第一季'));
      await tester.pumpAndSettle();
      expect(_SeriesFixtureClient.childCalls, 2);
      await tester.tap(find.textContaining('测试第一集'));
      await tester.pumpAndSettle();
      expect(find.text('下载'), findsOneWidget);
      expect(find.text('播放'), findsOneWidget);
    },
  );
  testWidgets(
    'changing version rebuilds audio and subtitle options without recording a view',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([
          EmbyAccount(
            Uri.parse('https://fixture.test'),
            'uid',
            'name',
            'token',
            'device',
          ).toJson(),
        ]),
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmbyPage(inHome: true, clientFactory: _FixtureClient.new),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(String text) async {
        final target = find.textContaining(text).last;
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap('测试电影');
      expect(find.text('恢复播放'), findsOneWidget);
      expect(find.text('剩余 1 分钟'), findsOneWidget);
      expect(find.text('下载'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('恢复播放')).dy,
        lessThan(tester.getTopLeft(find.text('版本')).dy),
      );
      expect(
        tester.getBottomLeft(find.text('剩余 1 分钟')).dy,
        lessThan(tester.getTopLeft(find.text('版本')).dy),
      );
      await tap('音轨');
      await tap('声音1');
      await tap('字幕');
      await tap('内嵌 · 文本1');
      await tap('版本');
      await tap('剪辑2');
      expect(find.text('恢复播放'), findsOneWidget);
      expect(find.textContaining('声音1'), findsNothing);
      expect(find.textContaining('文本1'), findsNothing);
      await tap('音轨');
      expect(find.textContaining('声音1'), findsNothing);
      await tap('声音2');
      await tap('字幕');
      await tap('Emby 外挂 · 文本2');
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tap('播放历史');
      expect(find.text('暂无播放历史'), findsOneWidget);
    },
  );
  testWidgets(
    'home signs in once and shows films immediately and on reopening',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      _FixtureClient.catalogs = 0;
      const screen = MaterialApp(
        home: Scaffold(
          body: EmbyPage(inHome: true, clientFactory: _FixtureClient.new),
        ),
      );
      await tester.pumpWidget(screen);
      await tester.pumpAndSettle();
      expect(find.text('导入 Emby 片库'), findsOneWidget);
      expect(_FixtureClient.catalogs, 0);
      await tester.tap(find.widgetWithText(FilledButton, '添加 Emby 服务器'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).at(0),
        'https://fixture.test',
      );
      await tester.enterText(find.byType(TextField).at(1), 'fixture');
      await tester.tap(find.widgetWithText(FilledButton, '登录'));
      await tester.pumpAndSettle();
      expect(find.text('测试电影'), findsOneWidget);
      expect(find.text('连接 Emby'), findsNothing);
      expect(_FixtureClient.catalogs, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.pumpWidget(screen);
      await tester.pumpAndSettle();
      expect(find.text('测试电影'), findsOneWidget);
      expect(find.text('导入 Emby 片库'), findsNothing);
      expect(_FixtureClient.catalogs, 2);
    },
  );

  testWidgets(
    'home server manager removes only the chosen login and persists',
    (tester) async {
      final old = EmbyAccount(
        Uri.parse('https://old.fixture.test'),
        'old',
        '旧服务器',
        'old-token',
        'device',
      );
      final keep = EmbyAccount(
        Uri.parse('https://new.fixture.test'),
        'keep',
        '新服务器',
        'keep-token',
        'device',
      );
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([old.toJson(), keep.toJson()]),
      });
      const screen = MaterialApp(
        home: Scaffold(
          body: EmbyPage(inHome: true, clientFactory: _FixtureClient.new),
        ),
      );
      await tester.pumpWidget(screen);
      await tester.pumpAndSettle();
      Future<void> manage() async {
        await tester.tap(find.byTooltip('Emby 服务器'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('管理 / 删除服务器'));
        await tester.pumpAndSettle();
        expect(find.text('管理 Emby 服务器'), findsOneWidget);
      }

      await manage();
      expect(find.byTooltip('删除此服务器'), findsNWidgets(2));
      await tester.tap(find.byTooltip('删除此服务器').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('旧服务器 · old.fixture.test'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(
        jsonDecode(
          (await const FlutterSecureStorage().read(key: 'emby.accounts.v1'))!,
        ),
        hasLength(2),
      );
      await manage();
      await tester.tap(find.byTooltip('删除此服务器').first);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      final persisted =
          jsonDecode(
                (await const FlutterSecureStorage().read(
                  key: 'emby.accounts.v1',
                ))!,
              )
              as List;
      expect(persisted, [keep.toJson()]);
      expect(find.text('测试电影'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.pumpWidget(screen);
      await tester.pumpAndSettle();
      await manage();
      expect(find.text('旧服务器'), findsNothing);
      expect(find.byTooltip('删除此服务器'), findsOneWidget);
      await tester.tap(find.byTooltip('删除此服务器'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(find.text('导入 Emby 片库'), findsOneWidget);
      expect(
        jsonDecode(
          (await const FlutterSecureStorage().read(key: 'emby.accounts.v1'))!,
        ),
        isEmpty,
      );
    },
  );

  testWidgets(
    'deleting from a separate manager updates the retained Emby home',
    (tester) async {
      final old = EmbyAccount(
        Uri.parse('https://old.fixture.test'),
        'old',
        '旧服务器',
        'old-token',
        'device',
      );
      final keep = EmbyAccount(
        Uri.parse('https://new.fixture.test'),
        'keep',
        '新服务器',
        'keep-token',
        'device',
      );
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([old.toJson(), keep.toJson()]),
      });
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          home: const Scaffold(
            body: EmbyPage(inHome: true, clientFactory: _FixtureClient.new),
          ),
        ),
      );
      await tester.pumpAndSettle();
      unawaited(
        nav.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => const EmbyPage(clientFactory: _FixtureClient.new),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(PopupMenuButton<bool>).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除服务器登录'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Emby 服务器'));
      await tester.pumpAndSettle();
      expect(find.textContaining('旧服务器'), findsNothing);
      expect(find.textContaining('新服务器'), findsOneWidget);
    },
  );

  testWidgets(
    'Emby search uses active server, ignores stale matches, reports empty',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({
        'emby.accounts.v1': jsonEncode([
          EmbyAccount(
            Uri.parse('https://fixture.test'),
            'uid',
            'fixture',
            'token',
            'device',
          ).toJson(),
        ]),
      });
      final key = GlobalKey<EmbyPageState>();
      _FixtureClient.searches.clear();
      _FixtureClient.delayed = Completer<List<EmbyItem>>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EmbyPage(
              key: key,
              inHome: true,
              clientFactory: _FixtureClient.new,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      unawaited(key.currentState!.openSearch());
      await tester.pumpAndSettle();
      final field = find.byType(TextField);
      expect(find.text('搜索 Emby 片库'), findsOneWidget);
      expect(_FixtureClient.searches, isEmpty);
      await tester.enterText(field, '旧结果');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      await tester.enterText(field, '  中文片名  ');
      await tester.tap(find.byTooltip('搜索'));
      await tester.pumpAndSettle();
      expect(find.text('找到：中文片名'), findsOneWidget);
      _FixtureClient.delayed!.complete([
        EmbyItem({'Id': 'stale', 'Name': '不该出现', 'Type': 'Movie'}),
      ]);
      await tester.pumpAndSettle();
      expect(find.text('不该出现'), findsNothing);
      await tester.enterText(field, '没结果');
      await tester.tap(find.byTooltip('搜索'));
      await tester.pumpAndSettle();
      expect(find.text('没有找到匹配的影片'), findsOneWidget);
      expect(_FixtureClient.searches, ['旧结果', '中文片名', '没结果']);
      await tester.enterText(field, '');
      await tester.pumpAndSettle();
      await tester.tap(find.text('清空'));
      await tester.pumpAndSettle();
      expect(find.text('中文片名'), findsNothing);
      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('中文片名'));
      await tester.pumpAndSettle();
      expect(_FixtureClient.searches.last, '中文片名');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('测试电影'), findsOneWidget);
    },
  );

  testWidgets('catalog loads all pages without scrolling', (tester) async {
    FlutterSecureStorage.setMockInitialValues({
      'emby.accounts.v1': jsonEncode([
        EmbyAccount(
          Uri.parse('https://fixture.test'),
          'uid',
          'fixture',
          'token',
          'device',
        ).toJson(),
      ]),
    });
    _PagedClient.offsets.clear();
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: EmbyPage(inHome: true, clientFactory: _PagedClient.new),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(_PagedClient.offsets, [0, 50]);
    expect(find.text('53 已加载'), findsOneWidget);
    // Scrolling only reveals results, it must not cause another request.
    await tester.scrollUntilVisible(
      find.text('电影 51'),
      400,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 40,
    );
    await tester.pumpAndSettle();
    expect(_PagedClient.offsets, [0, 50]);
    expect(find.text('电影 51'), findsOneWidget);
  });

  testWidgets('search results auto-load every page without touching results', (
    tester,
  ) async {
    _setupPagedAccount();
    _PagedClient.offsets.clear();
    final key = GlobalKey<EmbyPageState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EmbyPage(
            key: key,
            inHome: true,
            clientFactory: _PagedClient.new,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _advancePages(tester);
    expect(_PagedClient.offsets, [0, 50]);
    _PagedClient.offsets.clear();
    unawaited(key.currentState!.openSearch());
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '测试');
    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    await _advancePages(tester);
    expect(_PagedClient.offsets, [0, 50]);
    expect(find.text('53 已加载'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(_PagedClient.offsets, [0, 50]);
  });

  testWidgets(
    'entire catalog loads at rest and advanced filter finds later items',
    (tester) async {
      _SparsePagedClient.calls.clear();
      _SparsePagedClient.fail = false;
      _setupPagedAccount();
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmbyPage(inHome: true, clientFactory: _SparsePagedClient.new),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _advancePages(tester);
      expect(_SparsePagedClient.calls, [(null, 0), (null, 50), (null, 100)]);
      await tester.tap(find.text('分类筛选'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilterChip, '纪录片'));
      await tester.tap(find.text('应用筛选'));
      await tester.pumpAndSettle();
      expect(_SparsePagedClient.calls, [(null, 0), (null, 50), (null, 100)]);
      expect(find.text('后面的纪录片'), findsOneWidget);
      expect(find.text('加载更多'), findsNothing);
      expect(find.text('正在继续查找符合条件的影片'), findsNothing);
    },
  );

  testWidgets('movie and series changes request a new server-scoped cursor', (
    tester,
  ) async {
    _SparsePagedClient.calls.clear();
    _SparsePagedClient.fail = false;
    _setupPagedAccount();
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: EmbyPage(inHome: true, clientFactory: _SparsePagedClient.new),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _advancePages(tester);
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('剧集').last);
    await tester.pumpAndSettle();
    await _advancePages(tester);
    expect(_SparsePagedClient.calls, [
      (null, 0),
      (null, 50),
      (null, 100),
      ('Series', 0),
      ('Series', 50),
    ]);
    expect(find.text('53/53 已加载'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('剧集 51'),
      500,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 40,
    );
    await tester.pumpAndSettle();
    expect(_SparsePagedClient.calls, [
      (null, 0),
      (null, 50),
      (null, 100),
      ('Series', 0),
      ('Series', 50),
    ]);
    expect(find.text('剧集 51'), findsOneWidget);
  });

  testWidgets(
    'automatic pagination stops on a failed page and retry restarts cursor',
    (tester) async {
      _SparsePagedClient.calls.clear();
      _SparsePagedClient.fail = true;
      _setupPagedAccount();
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmbyPage(inHome: true, clientFactory: _SparsePagedClient.new),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _advancePages(tester);
      expect(_SparsePagedClient.calls, [(null, 0), (null, 50)]);
      expect(find.text('重试'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(_SparsePagedClient.calls.length, 2);
      _SparsePagedClient.fail = false;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      await _advancePages(tester);
      expect(_SparsePagedClient.calls, [
        (null, 0),
        (null, 50),
        (null, 0),
        (null, 50),
        (null, 100),
      ]);
      expect(find.text('101 已加载'), findsOneWidget);
    },
  );

  testWidgets(
    'automatic paging pauses while the retained film source is hidden',
    (tester) async {
      _SparsePagedClient.calls.clear();
      _SparsePagedClient.fail = false;
      _SparsePagedClient.gate = Completer<void>();
      _setupPagedAccount();
      final visible = ValueNotifier(true);
      addTearDown(visible.dispose);
      addTearDown(() => _SparsePagedClient.gate = null);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: visible,
              child: const EmbyPage(
                inHome: true,
                clientFactory: _SparsePagedClient.new,
              ),
              builder: (_, on, child) => TickerMode(enabled: on, child: child!),
            ),
          ),
        ),
      );
      await tester.pump();
      for (var i = 0; i < 12 && _SparsePagedClient.calls.length < 2; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(_SparsePagedClient.calls, [(null, 0), (null, 50)]);
      visible.value = false;
      await tester.pump();
      _SparsePagedClient.gate!.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(_SparsePagedClient.calls.length, 2);
      visible.value = true;
      await tester.pump();
      await _advancePages(tester);
      expect(_SparsePagedClient.calls, [(null, 0), (null, 50), (null, 100)]);
      expect(find.text('101 已加载'), findsOneWidget);
    },
  );

  testWidgets('Emby login requires HTTPS', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: EmbyPage()));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '添加 Emby 服务器'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'http://example.test');
    await tester.enterText(find.byType(TextField).at(1), 'fixture');
    await tester.tap(find.widgetWithText(FilledButton, '登录'));
    await tester.pumpAndSettle();
    expect(find.text('请输入不带账号、密码和参数的 HTTPS 服务器地址。'), findsOneWidget);
  });
  testWidgets('one-tap home report is available on a failed catalog', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({
      'emby.accounts.v1': jsonEncode([
        EmbyAccount(
          Uri.parse('https://fixture.test'),
          'private-user',
          'private-name',
          'private-token',
          'private-device',
        ).toJson(),
      ]),
    });
    final copies = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData')
        copies.add(call.arguments['text'] as String);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: EmbyPage(inHome: true, clientFactory: _RefusedClient.new),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 403'), findsOneWidget);
    expect(find.text('重新登录'), findsOneWidget);
    await tester.tap(find.byTooltip('一键复制 Emby 诊断'));
    await tester.pumpAndSettle();
    expect(copies, hasLength(1));
    expect(copies.single, contains('Baka Emby'));
    expect(copies.single, isNot(contains('private-token')));
    expect(copies.single, isNot(contains('private-user')));
  });
}

class _RefusedClient extends EmbyClient {
  _RefusedClient(super.server, super.device);
  @override
  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async {
    throw const EmbyError('服务器未授权此操作。', statusCode: 403);
  }
}

class _PagedClient extends EmbyClient {
  _PagedClient(super.server, super.device);
  static final offsets = <int>[];
  @override
  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async {
    offsets.add(start);
    return [
      for (var i = start; i < (start == 0 ? 50 : 53); i++)
        EmbyItem({'Id': 'movie-$i', 'Name': '电影 ${i + 1}', 'Type': 'Movie'}),
    ];
  }
}

Future<void> _advancePages(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
  await tester.pumpAndSettle();
}

void _setupPagedAccount() {
  FlutterSecureStorage.setMockInitialValues({
    'emby.accounts.v1': jsonEncode([
      EmbyAccount(
        Uri.parse('https://fixture.test'),
        'uid',
        'fixture',
        'token',
        'device',
      ).toJson(),
    ]),
  });
}

class _SparsePagedClient extends _FixtureClient {
  _SparsePagedClient(super.server, super.device);
  static final calls = <(String?, int)>[];
  static bool fail = false;
  static Completer<void>? gate;
  @override
  Future<List<EmbyItem>> homeCatalog(
    EmbyAccount account, {
    int start = 0,
    String? searchTerm,
    String? itemType,
  }) async {
    calls.add((itemType, start));
    if (fail && start > 0) throw const EmbyError('测试分页失败');
    if (start == 50 && gate != null) await gate!.future;
    if (itemType == 'Series') {
      return [
        for (var i = start; i < (start == 0 ? 50 : 53); i++)
          EmbyItem({
            'Id': 'series-$i',
            'Name': '剧集 ${i + 1}',
            'Type': 'Series',
          }),
      ];
    }
    if (start == 100)
      return [
        EmbyItem({
          'Id': 'doc',
          'Name': '后面的纪录片',
          'Type': 'Movie',
          'Genres': ['Documentary'],
        }),
      ];
    return [
      for (var i = start; i < start + 50; i++)
        EmbyItem({
          'Id': 'movie-$i',
          'Name': '普通电影 $i',
          'Type': 'Movie',
          'Genres': ['Drama'],
        }),
    ];
  }
}
