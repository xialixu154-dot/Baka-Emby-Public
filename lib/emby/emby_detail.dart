part of 'emby_page.dart';

String _track(Map track) => [
  track['DisplayTitle'] ??
      track['Title'] ??
      track['Language'] ??
      track['Codec'] ??
      '轨道',
  '#${track['Index']}',
].join(' · ');
String _subtitle(Map track) =>
    '${track['IsExternal'] == true ? 'Emby 外挂' : '内嵌'} · ${_track(track)}';

class _Detail extends StatefulWidget {
  const _Detail(this.item, this.sources, this.initial, this.library);
  final EmbyItem item;
  final List<EmbySource> sources;
  final EmbySource initial;
  final _LibraryState library;
  @override
  State<_Detail> createState() => _DetailState();
}

class _DetailState extends State<_Detail> {
  late EmbySelection choice = EmbySelection(widget.initial);
  EmbySource get source => choice.source;
  EmbyItem get item => widget.item;
  bool busy = false;
  late final Future<EmbyItem> _metadata = _readMetadata();
  Future<EmbyItem> _readMetadata() async {
    if (item.overview != null && item.productionYear != null) return item;
    try {
      final detail = await widget.library._client.itemDetails(
        widget.library.widget.account,
        item,
      );
      widget.library._acceptOpenedMetadata(item, detail);
      return detail;
    } catch (_) {
      return item;
    }
  }

  Future<void> _download() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final added = await downloads.enqueueEmby(
        widget.library.widget.account,
        item,
      );
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(added ? '已加入下载列表' : '下载列表已有此影片')),
        );
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法加入下载列表，请重试')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  int get resume => widget.library.history.resumeFor(item, source);
  String version(EmbySource s) =>
      widget.sources.where((v) => v.label == s.label).length > 1
      ? '${s.label} · ${s.id}'
      : s.label;
  Future<void> play({bool restart = false}) async {
    if (busy) return;
    setState(() => busy = true);
    await widget.library._play(
      item,
      choice,
      restart
          ? 0
          : resumePosition(item, source, widget.library.history.get(item.id)),
      allowCrossResume: !restart,
      explicitResume: !restart && resume > 0,
    );
    if (mounted) setState(() => busy = false);
  }

  Future<int?> pick(
    String title,
    List<String> options,
    String current,
  ) => showModalBottomSheet<int>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            title: Text(title, style: Theme.of(context).textTheme.titleLarge),
          ),
          for (var i = 0; i < options.length; i++)
            ListTile(
              title: Text(options[i]),
              trailing: options[i] == current ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(sheet, i),
            ),
        ],
      ),
    ),
  );

  Future<void> subtitles(String current) async {
    final tracks = source
        .tracks('Subtitle')
        .where(
          (t) => t['IsExternal'] != true || t['IsTextSubtitleStream'] == true,
        )
        .toList();
    final index = await pick('字幕', [
      '自动',
      '关闭',
      '手机外挂',
      ...tracks.map(_subtitle),
    ], current);
    if (index == null || !mounted) return;
    ({String name, List<int> bytes})? phone;
    if (index == 2) {
      try {
        final result = await FilePicker.pickFiles(
          withReadStream: true,
          withData: false,
        );
        if (result == null || !mounted) return;
        final file = result.files.single;
        final bytes = await ExternalSubtitle.readPicked(
          file.name,
          file.size,
          file.readStream ?? File(file.path!).openRead(),
        );
        phone = (name: file.name, bytes: bytes);
      } catch (_) {
        widget.library._notice('无法读取字幕，请选择 8 MB 以内的 SRT、ASS、SSA 或 VTT 文件。');
        return;
      }
    }
    if (mounted) {
      setState(() {
        choice.off = index == 1;
        choice.phone = phone;
        choice.subtitle = index >= 3 ? tracks[index - 3] : null;
      });
    }
  }

  Widget row(String name, String value, [VoidCallback? tap]) => ListTile(
    title: Text(name),
    subtitle: Text(value),
    trailing: tap == null ? null : const Icon(Icons.expand_more),
    onTap: busy ? null : tap,
  );
  @override
  Widget build(BuildContext context) {
    final audio = source.internal('Audio');
    final sound = choice.audio == null ? '自动' : _track(choice.audio!);
    final sub = choice.off
        ? '关闭'
        : choice.phone != null
        ? '手机外挂 · ${choice.phone!.name}'
        : choice.subtitle == null
        ? '自动'
        : _subtitle(choice.subtitle!);
    final length = source.duration > 0 ? source.duration : item.duration;
    final position = resume;
    return Scaffold(
      appBar: AppBar(
        title: Text(item.label),
        actions: [
          PopupMenuButton<int>(
            tooltip: '更多',
            enabled: !busy,
            onSelected: (_) => play(restart: true),
            itemBuilder: (_) => [
              const PopupMenuItem(value: 0, child: Text('从头播放')),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                widget.library.cover(item),
                const SizedBox(width: 12),
                Expanded(
                  child: FutureBuilder<EmbyItem>(
                    future: _metadata,
                    initialData: item,
                    builder: (_, snapshot) {
                      final info = snapshot.data ?? item;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.title,
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          if (info.productionYear != null)
                            Text(info.productionYear!),
                          if (info.overview != null) ...[
                            const SizedBox(height: 8),
                            Text(
                              info.overview!,
                              maxLines: 8,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: busy ? null : () => play(),
                    icon: const Icon(Icons.play_arrow),
                    label: Text(position > 0 ? '恢复播放' : '播放'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: busy ? null : _download,
                    icon: const Icon(Icons.download_outlined),
                    label: const Text('下载'),
                  ),
                ),
              ],
            ),
            if (position > 0 && length > position) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: position / length),
              Text(
                '剩余 ${((length - position) / 60000).ceil()} 分钟',
                textAlign: TextAlign.end,
              ),
            ],
            row('版本', version(source), () async {
              final i = await pick(
                '版本',
                widget.sources.map(version).toList(),
                version(source),
              );
              if (mounted && i != null && widget.sources[i] != source) {
                setState(() => choice = EmbySelection(widget.sources[i]));
              }
            }),
            row('视频规格', source.specs),
            row('音轨', sound, () async {
              final i = await pick('音轨', ['自动', ...audio.map(_track)], sound);
              if (mounted && i != null) {
                setState(() => choice.audio = i == 0 ? null : audio[i - 1]);
              }
            }),
            row('字幕', sub, () => subtitles(sub)),
          ],
        ),
      ),
    );
  }
}

/// A series opens a compact details page, then explicitly requests the
/// authorized seasons/episodes when the viewer wants to choose.
class _SeriesDetail extends StatefulWidget {
  const _SeriesDetail(this.item, this.library);
  final EmbyItem item;
  final _LibraryState library;
  @override
  State<_SeriesDetail> createState() => _SeriesDetailState();
}

class _SeriesDetailState extends State<_SeriesDetail> {
  EmbyItem? selected;
  bool busy = false;
  late final Future<EmbyItem> metadata = _metadata();
  Future<EmbyItem> _metadata() async {
    if (widget.item.overview != null && widget.item.productionYear != null)
      return widget.item;
    try {
      final detail = await widget.library._client.itemDetails(
        widget.library.widget.account,
        widget.item,
      );
      widget.library._acceptOpenedMetadata(widget.item, detail);
      return detail;
    } catch (_) {
      return widget.item;
    }
  }

  Future<void> choose() async {
    final item = await showModalBottomSheet<EmbyItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _EmbyEpisodeSheet(widget.item, widget.library),
    );
    if (mounted && item != null) setState(() => selected = item);
  }

  Future<void> batchDownload() async {
    if (busy || !widget.library.mounted) return;
    final account = widget.library.widget.account;
    final selected = await showModalBottomSheet<List<EmbyItem>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) =>
          _EmbyEpisodeSheet(widget.item, widget.library, batch: true),
    );
    if (!mounted ||
        !widget.library.mounted ||
        !identical(account, widget.library.widget.account) ||
        selected == null ||
        selected.isEmpty)
      return;
    setState(() => busy = true);
    try {
      final added = await downloads.enqueueEmbyBatch(account, selected);
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('已加入 $added 集，已有任务未重复添加')));
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('加入下载列表时发生错误，已有任务未删除')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> play() async {
    final item = selected;
    if (item == null || busy) return;
    setState(() => busy = true);
    try {
      final saved = widget.library.history.get(item.id);
      await widget.library._open(
        item,
        direct: true,
        series: widget.item,
        explicitResume:
            saved != null &&
            saved['done'] != true &&
            (saved['position'] is int && (saved['position'] as int) > 0),
      );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> download() async {
    final item = selected;
    if (item == null || busy) return;
    setState(() => busy = true);
    try {
      final added = await downloads.enqueueEmby(
        widget.library.widget.account,
        item,
      );
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(added ? '已加入下载列表' : '下载列表已有此影片')),
        );
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法加入下载列表，请重试')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final resume = selected == null || !widget.library.ready
        ? null
        : widget.library.history.get(selected!.id);
    final canResume =
        resume != null &&
        resume['done'] != true &&
        (resume['position'] is int && (resume['position'] as int) > 0);
    return Scaffold(
      appBar: AppBar(title: Text(widget.item.title)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                widget.library.cover(widget.item),
                const SizedBox(width: 12),
                Expanded(
                  child: FutureBuilder<EmbyItem>(
                    future: metadata,
                    initialData: widget.item,
                    builder: (context, snapshot) {
                      final info = snapshot.data ?? widget.item;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.item.title,
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          Text(
                            [
                              if (info.productionYear != null)
                                info.productionYear!,
                              '剧集',
                            ].join(' · '),
                          ),
                          if (info.overview != null) ...[
                            const SizedBox(height: 8),
                            Text(info.overview!),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            if (selected != null) Text(selected!.label),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: busy ? null : choose,
                  icon: const Icon(Icons.list),
                  label: const Text('选集'),
                ),
                OutlinedButton.icon(
                  onPressed: busy ? null : batchDownload,
                  icon: const Icon(Icons.playlist_add),
                  label: const Text('批量下载'),
                ),
                if (selected != null) ...[
                  OutlinedButton.icon(
                    onPressed: busy ? null : play,
                    icon: const Icon(Icons.play_arrow),
                    label: Text(canResume ? '继续观看' : '播放'),
                  ),
                  OutlinedButton.icon(
                    onPressed: busy ? null : download,
                    icon: const Icon(Icons.download_outlined),
                    label: const Text('下载'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _EmbyEpisodeSheet extends StatefulWidget {
  const _EmbyEpisodeSheet(
    this.series,
    this.library, {
    this.batch = false,
    this.currentId,
    this.onExplicitResume,
  });
  final bool batch;
  final String? currentId;
  final VoidCallback? onExplicitResume;
  final EmbyItem series;
  final _LibraryState library;
  @override
  State<_EmbyEpisodeSheet> createState() => _EmbyEpisodeSheetState();
}

class _EmbyEpisodeSheetState extends State<_EmbyEpisodeSheet> {
  late EmbyItem _parent = widget.series;
  final _items = <EmbyItem>[];
  final _checked = <String, EmbyItem>{};
  bool busy = false, more = false;
  final _scroll = ScrollController();
  Timer? _pageTimer;
  bool _checkScheduled = false;
  int _generation = 0, _offset = 0;
  String? error;
  @override
  void initState() {
    super.initState();
    _scroll.addListener(_schedulePageCheck);
    _load();
  }

  @override
  void dispose() {
    _pageTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  bool get _canPage =>
      mounted &&
      more &&
      !busy &&
      error == null &&
      TickerMode.of(context) &&
      (ModalRoute.of(context)?.isCurrent ?? true);
  bool get _nearEnd =>
      _scroll.hasClients &&
      _scroll.position.hasContentDimensions &&
      _scroll.position.extentAfter < 350;

  void _schedulePageCheck() {
    if (_checkScheduled) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkScheduled = false;
      if (!_canPage || !_nearEnd || _pageTimer != null) return;
      final generation = _generation;
      _pageTimer = Timer(const Duration(milliseconds: 150), () {
        _pageTimer = null;
        if (mounted && generation == _generation && _canPage && _nearEnd) {
          _load(append: true);
        }
      });
    });
  }

  Future<void> _load({bool append = false}) async {
    if (busy && append) return;
    _pageTimer?.cancel();
    _pageTimer = null;
    final generation = ++_generation;
    final start = append ? _offset : 0;
    setState(() {
      busy = true;
      error = null;
      if (!append) {
        _items.clear();
        _offset = 0;
        more = false;
      }
    });
    try {
      final rows = await widget.library._client.library(
        widget.library.widget.account,
        parent: _parent.id,
        start: start,
      );
      if (!mounted || generation != _generation) return;
      final children = rows
          .where(
            (i) =>
                i.id.isNotEmpty && const {'Season', 'Episode'}.contains(i.type),
          )
          .where(
            (i) =>
                i.raw['SeriesId'] == null ||
                i.raw['SeriesId'] == widget.series.id,
          )
          .map((i) => EmbyHistory.withSeriesParent(i, _parent))
          .toList();
      final seen = _items.map((i) => i.id).toSet();
      final additions = children.where((i) => seen.add(i.id)).toList();
      setState(() {
        _items.addAll(additions);
        _items.sort(EmbyItem.compare);
        _offset = start + rows.length;
        more = rows.length == 50 && additions.isNotEmpty;
      });
    } on EmbyError catch (e) {
      if (mounted && generation == _generation)
        setState(() {
          error = e.message;
          if (e.statusCode == 401 || e.statusCode == 403) {
            _checked.clear();
            _items.clear();
            more = false;
            _offset = 0;
          }
        });
    } catch (_) {
      if (mounted && generation == _generation)
        setState(() => error = '无法读取剧集，请重试');
    } finally {
      if (mounted && generation == _generation) setState(() => busy = false);
    }
  }

  void _switch(EmbyItem next) {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _parent = next);
    _load();
  }

  @override
  Widget build(BuildContext context) {
    _schedulePageCheck();
    final resume = !widget.batch && widget.library.ready
        ? widget.library.history.resumeEpisode(_items)
        : null;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * .7,
      child: Column(
        children: [
          ListTile(
            leading: _parent.id == widget.series.id
                ? null
                : IconButton(
                    icon: const Icon(Icons.arrow_back),
                    onPressed: () => _switch(widget.series),
                  ),
            title: Text(
              _parent.id == widget.series.id ? '选择季 / 集' : _parent.title,
            ),
          ),
          if (widget.batch)
            Column(
              children: [
                Text('已选 ${_checked.length} 集 · 仅已加载条目'),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed:
                          busy ||
                              error != null ||
                              !_items.any((i) => i.type == 'Episode')
                          ? null
                          : () => setState(() {
                              for (final item in _items) {
                                if (item.type == 'Episode')
                                  _checked[item.id] = item;
                              }
                            }),
                      child: const Text('全选已加载'),
                    ),
                    TextButton(
                      onPressed: _checked.isEmpty
                          ? null
                          : () => setState(_checked.clear),
                      child: const Text('清空'),
                    ),
                  ],
                ),
              ],
            ),
          if (resume != null)
            ListTile(
              title: Text('继续观看 · ${resume.label}'),
              leading: const Icon(Icons.history),
              onTap: () {
                widget.onExplicitResume?.call();
                Navigator.pop(context, resume);
              },
            ),
          if (error != null)
            ListTile(
              title: Text(error!),
              trailing: TextButton(
                onPressed: busy
                    ? null
                    : () => _load(append: _offset > 0 && more),
                child: const Text('重试'),
              ),
            ),
          if (busy && _items.isEmpty) const LinearProgressIndicator(),
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              itemCount: _items.length + (more && error == null ? 1 : 0),
              itemBuilder: (ctx, i) {
                if (i == _items.length)
                  return Padding(
                    padding: const EdgeInsets.all(12),
                    child: Center(
                      child: busy
                          ? const SizedBox.square(
                              dimension: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('自动续页'),
                    ),
                  );
                final item = _items[i];
                if (widget.batch && item.type == 'Episode') {
                  return CheckboxListTile(
                    title: Text(item.label),
                    value: _checked.containsKey(item.id),
                    onChanged: busy || error != null
                        ? null
                        : (on) => setState(() {
                            if (on == true) {
                              _checked[item.id] = item;
                            } else {
                              _checked.remove(item.id);
                            }
                          }),
                  );
                }
                return ListTile(
                  title: Text(item.label),
                  trailing: item.folder
                      ? const Icon(Icons.chevron_right)
                      : item.id == widget.currentId
                      ? const Icon(Icons.check)
                      : null,
                  selected: item.id == widget.currentId,
                  onTap: busy
                      ? null
                      : () => item.type == 'Season'
                            ? _switch(item)
                            : Navigator.pop(context, item),
                );
              },
            ),
          ),
          if (_items.isEmpty && !busy && error == null)
            const Padding(padding: EdgeInsets.all(8), child: Text('暂无可用剧集')),
          if (widget.batch)
            Padding(
              padding: const EdgeInsets.all(12),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: busy || error != null || _checked.isEmpty
                      ? null
                      : () => Navigator.pop(context, _checked.values.toList()),
                  child: Text('加入下载（${_checked.length}）'),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
