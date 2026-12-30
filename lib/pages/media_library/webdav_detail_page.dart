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
    this.synopsis,
    this.synopsisFuture,
  });

  final WebDavTitle title;
  final List<WebDavEpisode> episodes;
  final WebDavEpisode? resume;
  final Future<Uint8List?>? poster;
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
      : '第 ${entry.season ?? 1} 季 · 第 ${entry.episode} 集';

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

  Future<void> _download(WebDavEpisode entry) async {
    if (_queuing || !_entries.any((e) => e.path == entry.path)) return;
    setState(() => _queuing = true);
    try {
      await widget.onDownload([entry]);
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
                        builder: (_, snapshot) => snapshot.data == null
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
