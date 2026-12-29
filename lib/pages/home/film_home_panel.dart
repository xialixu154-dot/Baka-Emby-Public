import 'dart:convert';

import 'package:baka/app/navigation.dart';
import 'package:baka/pages/download/offline_share_page.dart';
import 'package:baka/emby/emby_page.dart';
import 'package:baka/pages/media_library/media_library_page.dart';
import 'package:baka/pages/media_library/storage_config_page.dart';
import 'package:baka/pages/media_library/webdav_catalog_page.dart';
import 'package:baka/storage/storage_config.dart';
import 'package:baka/storage/storage_provider.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';

const embyFilmSource = -1;

/// Existing WebDAV sources automatically become the first film wall. Explicit
/// source selection remains respected even when a source is added or edited.
int resolveFilmSource(Iterable<int> available, int? selected) {
  final keys = available.toList();
  if (selected == embyFilmSource) return embyFilmSource;
  if (selected != null && keys.contains(selected)) return selected;
  return keys.isEmpty ? embyFilmSource : keys.last;
}

class FilmHomePanel extends StatefulWidget {
  const FilmHomePanel({super.key});
  @override
  FilmHomePanelState createState() => FilmHomePanelState();
}

class FilmHomePanelState extends State<FilmHomePanel> {
  late Future<Box<dynamic>> _storage = openStorageConfigs();
  final _embyKey = GlobalKey<EmbyPageState>();
  GlobalKey<WebDavCatalogPageState> _webdavKey = GlobalKey();
  String? _mountedFingerprint;
  int? _selected;
  bool _restoredSelection = false;
  static const _selectionKey = 'filmSelectedSource';
  int _active = embyFilmSource;
  int? _lastWebDav;
  bool _embyVisited = false;

  void openSearch() {
    if (_active == embyFilmSource) {
      _embyKey.currentState?.openSearch();
    } else {
      _webdavKey.currentState?.openSearch();
    }
  }

  Future<void> _addWebDav(Box<dynamic> box) async {
    final config = await NavigationService.push<StorageConfig>(
      context,
      const StorageConfigPage(),
    );
    if (config == null) return;
    final key = await box.add(config.toJson());
    if (mounted) setState(() => _selected = key);
    try {
      await box.put(_selectionKey, key);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Box<dynamic>>(
    future: _storage,
    builder: (context, snapshot) {
      final box = snapshot.data;
      if (snapshot.hasError)
        return Center(
          child: TextButton(
            onPressed: () => setState(() => _storage = openStorageConfigs()),
            child: const Text('读取影视源失败，点击重试'),
          ),
        );
      if (box == null) return const Center(child: CircularProgressIndicator());
      return ValueListenableBuilder<Box<dynamic>>(
        valueListenable: box.listenable(),
        builder: (context, box, _) {
          final configs = <int, StorageConfig>{};
          for (final key in box.keys.whereType<int>()) {
            try {
              final c = StorageConfig.fromJson(box.get(key) as Map);
              if (c.type == StorageProviderType.webdav) configs[key] = c;
            } catch (_) {}
          }
          if (!_restoredSelection) {
            _restoredSelection = true;
            final saved = box.get(_selectionKey);
            if (saved is int) _selected = saved;
          }
          _active = resolveFilmSource(configs.keys, _selected);
          if (_active == embyFilmSource) {
            _embyVisited = true;
          } else {
            _lastWebDav = _active;
          }
          if (!configs.containsKey(_lastWebDav)) _lastWebDav = null;
          final last = _lastWebDav;
          final config = last == null ? null : configs[last];
          final fingerprint = config == null
              ? null
              : sha256
                    .convert(utf8.encode(jsonEncode(config.toJson())))
                    .toString();
          if (_mountedFingerprint != fingerprint) {
            _mountedFingerprint = fingerprint;
            _webdavKey = GlobalKey<WebDavCatalogPageState>();
          }
          final compact = _active != embyFilmSource;
          return Column(
            children: [
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: compact ? 0 : 4,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.video_library_outlined, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: DropdownButton<int>(
                        isExpanded: true,
                        isDense: compact,
                        value: _active,
                        underline: const SizedBox.shrink(),
                        items: [
                          for (final e in configs.entries)
                            DropdownMenuItem(
                              value: e.key,
                              child: Text(
                                e.value.name.toLowerCase().contains('webdav')
                                    ? e.value.name
                                    : '${e.value.name} · WebDAV',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          const DropdownMenuItem(
                            value: embyFilmSource,
                            child: Text('Emby'),
                          ),
                        ],
                        onChanged: (v) async {
                          if (v == null) return;
                          setState(() => _selected = v);
                          try {
                            await box.put(_selectionKey, v);
                          } catch (_) {}
                        },
                      ),
                    ),
                    IconButton(
                      tooltip: '添加 WebDAV',
                      iconSize: compact ? 21 : 24,
                      padding: compact
                          ? EdgeInsets.zero
                          : const EdgeInsets.all(8),
                      constraints: compact
                          ? const BoxConstraints.tightFor(width: 44, height: 44)
                          : null,
                      icon: const Icon(Icons.add_circle_outline),
                      onPressed: () => _addWebDav(box),
                    ),
                    PopupMenuButton<int>(
                      tooltip: '扫码共享影片',
                      icon: Icon(Icons.qr_code_scanner, size: compact ? 21 : 24),
                      padding: EdgeInsets.zero,
                      onSelected: (choice) => NavigationService.push<void>(
                        context,
                        OfflineSharePage(startScanning: choice == 0, startHosting: choice == 1),
                      ),
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 0, child: Text('扫描对方共享码')),
                        PopupMenuItem(value: 1, child: Text('显示我的共享码')),
                      ],
                    ),
                    IconButton(
                      tooltip: '管理媒体源',
                      iconSize: compact ? 21 : 24,
                      padding: compact
                          ? EdgeInsets.zero
                          : const EdgeInsets.all(8),
                      constraints: compact
                          ? const BoxConstraints.tightFor(width: 44, height: 44)
                          : null,
                      icon: const Icon(Icons.settings_outlined),
                      onPressed: () => NavigationService.push<void>(
                        context,
                        const MediaLibraryPage(),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: IndexedStack(
                  index: _active == embyFilmSource ? 0 : 1,
                  sizing: StackFit.expand,
                  children: [
                    if (_embyVisited)
                      TickerMode(
                        enabled: _active == embyFilmSource,
                        child: EmbyPage(key: _embyKey, inHome: true),
                      )
                    else
                      const SizedBox(),
                    if (config != null)
                      TickerMode(
                        enabled: _active != embyFilmSource,
                        child: WebDavCatalogPage(
                          key: _webdavKey,
                          config: config,
                          inHome: true,
                        ),
                      )
                    else
                      const SizedBox(),
                  ],
                ),
              ),
            ],
          );
        },
      );
    },
  );
}
