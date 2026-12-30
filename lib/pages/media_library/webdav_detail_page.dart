import 'dart:typed_data';
import 'package:baka/storage/webdav_catalog.dart';
import 'package:flutter/material.dart';

/// A detail route consumes an already indexed, authorized snapshot. No source
/// discovery, directory scan, matching request or playback occurs on entry.
class WebDavDetailPage extends StatefulWidget {
  const WebDavDetailPage({
    super.key,
    required this.title,
    required this.episodes,
    required this.onPlay,
    required this.onDownload,
    this.resume,
    this.poster,
    this.onOriginalPoster,
    this.synopsis,
    this.synopsisFuture,
  });

  final WebDavTitle title;
  final List<WebDavEpisode> episodes;
  final WebDavEpisode? resume;
  final Future<Uint8List?>? poster;
  final Future<Uint8List?> Function()? onOriginalPoster;
  final String? synopsis;
  final Future<String?>? synopsisFuture;
  final void Function(WebDavEpisode) onPlay;
  final Future<void> Function(List<WebDavEpisode>) onDownload;

  @override
  State<WebDavDetailPage> createState() => _WebDavDetailPageState();
}

class _WebDavDetailPageState extends State<WebDavDetailPage> {
  WebDavEpisode? _selected;
  bool _queuing = false;
  bool get _series => widget.title.series;
  List<WebDavEpisode> get _entries => widget.episodes;
  WebDavEpisode? get _resume => _entries
      .where((episode) => episode.path == widget.resume?.path)
      .firstOrNull;

  @override
  void initState() {
    super.initState();
    _selected = _resume ?? _entries.firstOrNull;
  }

  String _label(WebDavEpisode entry) => !_series || entry.episode == null
      ? entry.name
      : entry.season == null
      ? '第 ${entry.episode} 集'
      : '第 ${entry.season} 季 · 第 ${entry.episode} 集';

  Future<void> _showOriginalPoster(Uint8List? thumbnail) async {
    final action = widget.onOriginalPoster;
    if (action == null) return;
    final image = action();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('影片海报'),
        content: FutureBuilder<Uint8List?>(
          future: image,
          builder: (_, snapshot) {
            final bytes = snapshot.data ?? thumbnail;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (bytes != null)
                  SizedBox(
                    height: MediaQuery.sizeOf(ctx).height * .48,
                    child: Image.memory(bytes, fit: BoxFit.contain),
                  )
                else
                  const Icon(Icons.movie_outlined, size: 64),
                if (snapshot.connectionState != ConnectionState.done)
                  const LinearProgressIndicator()
                else if (snapshot.data == null)
                  const Text('原图暂不可用，保留本地海报'),
              ],
            );
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _selectEpisode() async {
    final selected = await showModalBottomSheet<WebDavEpisode>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => _EpisodeSheet(
        title: _series ? '选集' : '版本',
        entries: _entries,
        selected: _selected,
        series: _series,
        label: _label,
      ),
    );
    if (mounted &&
        selected != null &&
        _entries.any((entry) => entry.path == selected.path)) {
      setState(() => _selected = selected);
    }
  }

  Future<void> _download(WebDavEpisode entry) => _downloadEntries([entry]);

  Future<void> _downloadEntries(List<WebDavEpisode> selected) async {
    if (_queuing || selected.isEmpty) return;
    final requested = selected.map((entry) => entry.path).toSet();
    // Re-resolve only against the authorized snapshot. Never queue an item
    // returned from another source or a stale route.
    final valid = {
      for (final entry in _entries)
        if (requested.contains(entry.path)) entry.path: entry,
    }.values.toList();
    if (valid.isEmpty || valid.length != requested.length) return;
    setState(() => _queuing = true);
    try {
      await widget.onDownload(valid);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法加入下载队列，请重试；现有下载不受影响')));
      }
    } finally {
      if (mounted) setState(() => _queuing = false);
    }
  }

  Future<void> _batchDownload() async {
    if (_queuing || !_series || _entries.length < 2) return;
    final selected = await showModalBottomSheet<List<WebDavEpisode>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _BatchEpisodeSheet(
        entries: _entries,
        label: _label,
        initialSeason: _selected?.season,
      ),
    );
    if (mounted && selected != null) await _downloadEntries(selected);
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.title.metadataTitle ?? widget.title.title;
    final selected = _selected;
    final resume = _resume;
    final theme = Theme.of(context);
    final fallback = ColoredBox(
      color: theme.colorScheme.surfaceContainerHighest,
      child: Center(
        child: Icon(_series ? Icons.tv : Icons.movie_outlined, size: 40),
      ),
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 110,
                  child: AspectRatio(
                    aspectRatio: 2 / 3,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(9),
                      child: FutureBuilder<Uint8List?>(
                        future: widget.poster,
                        builder: (_, snapshot) => GestureDetector(
                          key: const ValueKey('webdav-detail-poster'),
                          onTap: widget.onOriginalPoster == null
                              ? null
                              : () => _showOriginalPoster(snapshot.data),
                          child: snapshot.data == null
                              ? fallback
                              : Image.memory(
                                  snapshot.data!,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => fallback,
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: theme.textTheme.titleLarge),
                      const SizedBox(height: 8),
                      Text(
                        [
                          if (widget.title.year?.isNotEmpty == true)
                            widget.title.year!,
                          if (_series) '${_entries.length} 集' else '电影',
                        ].join(' · '),
                      ),
                      if (selected != null &&
                          (_series || _entries.length > 1)) ...[
                        const SizedBox(height: 12),
                        Text(
                          _label(selected),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            if (_entries.isEmpty)
              const Text('当前没有可播放的授权文件')
            else ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: selected == null
                        ? null
                        : () => widget.onPlay(selected),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('播放'),
                  ),
                  if (resume != null)
                    OutlinedButton.icon(
                      onPressed: () => widget.onPlay(resume),
                      icon: const Icon(Icons.history),
                      label: const Text('继续观看'),
                    ),
                  OutlinedButton.icon(
                    onPressed: selected == null || _queuing
                        ? null
                        : () => _download(selected),
                    icon: const Icon(Icons.download_outlined),
                    label: Text(_queuing ? '正在加入…' : '下载'),
                  ),
                  if (_series && _entries.length > 1)
                    OutlinedButton.icon(
                      onPressed: _queuing ? null : _batchDownload,
                      icon: const Icon(Icons.playlist_add),
                      label: const Text('批量下载'),
                    ),
                  if (_series || _entries.length > 1)
                    OutlinedButton.icon(
                      onPressed: _selectEpisode,
                      icon: const Icon(Icons.list_rounded),
                      label: Text(_series ? '选集' : '版本'),
                    ),
                ],
              ),
            ],
            FutureBuilder<String?>(
              future: widget.synopsisFuture,
              initialData: widget.synopsis,
              builder: (context, snapshot) {
                final synopsis = snapshot.data?.trim();
                if (synopsis == null || synopsis.isEmpty)
                  return const SizedBox.shrink();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 24),
                    Text('简介', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 8),
                    Text(synopsis),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _EpisodeSheet extends StatefulWidget {
  const _EpisodeSheet({
    required this.title,
    required this.entries,
    required this.selected,
    required this.series,
    required this.label,
  });
  final String title;
  final List<WebDavEpisode> entries;
  final WebDavEpisode? selected;
  final bool series;
  final String Function(WebDavEpisode) label;
  @override
  State<_EpisodeSheet> createState() => _EpisodeSheetState();
}

class _EpisodeSheetState extends State<_EpisodeSheet> {
  late final List<int> _seasons =
      widget.entries.map((e) => e.season ?? 1).toSet().toList()..sort();
  late int? _season = widget.selected?.season ?? _seasons.firstOrNull;

  @override
  Widget build(BuildContext context) {
    final visible = widget.series
        ? widget.entries
              .where((e) => (e.season ?? 1) == _season)
              .toList(growable: false)
        : widget.entries;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * .65,
      child: Column(
        children: [
          ListTile(
            title: Text(
              widget.title,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            trailing: IconButton(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close),
            ),
          ),
          if (widget.series && _seasons.length > 1)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: DropdownButton<int>(
                isExpanded: true,
                value: _season,
                items: [
                  for (final season in _seasons)
                    DropdownMenuItem(
                      value: season,
                      child: Text(season == 0 ? '特别篇' : '第 $season 季'),
                    ),
                ],
                onChanged: (value) => setState(() => _season = value),
              ),
            ),
          Expanded(
            child: ListView.builder(
              itemCount: visible.length,
              itemBuilder: (context, index) {
                final entry = visible[index];
                return ListTile(
                  title: Text(
                    widget.label(entry),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: entry.path == widget.selected?.path
                      ? const Icon(Icons.check)
                      : null,
                  onTap: () => Navigator.pop(context, entry),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Multi-select only existing authorized episodes. A season switch preserves
/// previous checks; all/season selection are explicit, and download starts
/// only after tapping the final queue action.
class _BatchEpisodeSheet extends StatefulWidget {
  const _BatchEpisodeSheet({
    required this.entries,
    required this.label,
    this.initialSeason,
  });
  final List<WebDavEpisode> entries;
  final String Function(WebDavEpisode) label;
  final int? initialSeason;
  @override
  State<_BatchEpisodeSheet> createState() => _BatchEpisodeSheetState();
}

class _BatchEpisodeSheetState extends State<_BatchEpisodeSheet> {
  late final entries = <String, WebDavEpisode>{
    for (final e in widget.entries) e.path: e,
  }.values.toList();
  late final seasons = entries.map((e) => e.season).toSet().toList()
    ..sort((a, b) => (a ?? 10000).compareTo(b ?? 10000));
  late int? season = seasons.contains(widget.initialSeason)
      ? widget.initialSeason
      : seasons.firstOrNull;
  final selected = <String>{};
  String _key(int? n) => n?.toString() ?? 'unknown';
  String _seasonLabel(int? n) => n == null
      ? '季数未知'
      : n == 0
      ? '特别篇'
      : '第 $n 季';
  @override
  Widget build(BuildContext context) {
    final visible = entries
        .where((e) => e.season == season)
        .toList(growable: false);
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * .78,
      child: Column(
        children: [
          ListTile(
            title: const Text('批量下载'),
            subtitle: Text('已选 ${selected.length} 集'),
            trailing: IconButton(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close),
            ),
          ),
          if (seasons.length > 1)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: DropdownButton<String>(
                key: const ValueKey('webdav-batch-season'),
                isExpanded: true,
                value: _key(season),
                items: [
                  for (final n in seasons)
                    DropdownMenuItem(
                      value: _key(n),
                      child: Text(_seasonLabel(n)),
                    ),
                ],
                onChanged: (v) {
                  if (v != null)
                    setState(
                      () => season = v == 'unknown' ? null : int.parse(v),
                    );
                },
              ),
            ),
          Wrap(
            spacing: 8,
            children: [
              if (seasons.length > 1)
                TextButton(
                  onPressed: () => setState(
                    () => selected.addAll(visible.map((e) => e.path)),
                  ),
                  child: const Text('选择本季'),
                ),
              TextButton(
                onPressed: () =>
                    setState(() => selected.addAll(entries.map((e) => e.path))),
                child: const Text('全选'),
              ),
              TextButton(
                onPressed: selected.isEmpty
                    ? null
                    : () => setState(selected.clear),
                child: const Text('清空'),
              ),
            ],
          ),
          Expanded(
            child: ListView.builder(
              itemCount: visible.length,
              itemBuilder: (_, i) {
                final entry = visible[i];
                return CheckboxListTile(
                  value: selected.contains(entry.path),
                  title: Text(widget.label(entry)),
                  onChanged: (on) => setState(() {
                    if (on == true) {
                      selected.add(entry.path);
                    } else {
                      selected.remove(entry.path);
                    }
                  }),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: selected.isEmpty
                    ? null
                    : () => Navigator.pop(
                        context,
                        entries
                            .where((e) => selected.contains(e.path))
                            .toList(),
                      ),
                child: Text('加入下载（${selected.length}）'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
