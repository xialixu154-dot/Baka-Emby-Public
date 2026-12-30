import 'dart:async';
import 'package:baka/sharing/shared_library_client.dart';
import 'package:baka/storage/shared_history.dart';
import 'package:flutter/material.dart';

class SharedLibraryDetailPage extends StatefulWidget {
  const SharedLibraryDetailPage({
    super.key,
    required this.initial,
    required this.entries,
    required this.watchFor,
    required this.onPlay,
    required this.onReceive,
    this.canReceive,
  });
  final SharedLibraryItem initial;
  final List<SharedLibraryItem> entries;
  final SharedWatchRecord? Function(SharedLibraryItem) watchFor;
  final Future<void> Function(SharedLibraryItem, bool startOver) onPlay;
  final Future<void> Function(SharedLibraryItem) onReceive;
  final bool Function(SharedLibraryItem)? canReceive;
  @override
  State<SharedLibraryDetailPage> createState() =>
      _SharedLibraryDetailPageState();
}

class _SharedLibraryDetailPageState extends State<SharedLibraryDetailPage> {
  late SharedLibraryItem _selected = widget.initial;
  bool _busy = false;
  String _size(int bytes) => bytes >= 1024 * 1024 * 1024
      ? '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB'
      : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  String _label(SharedLibraryItem i) => [
    if (i.season != null) '第 ${i.season} 季',
    i.episode.isEmpty ? i.filename : i.episode,
  ].join(' · ');
  Future<void> _choose() async {
    final seasons = widget.entries.map((item) => item.season).toSet().toList()
      ..sort((a, b) => (a ?? 10000).compareTo(b ?? 10000));
    String seasonKey(int? season) => season?.toString() ?? 'unknown';
    String seasonLabel(int? season) => season == null ? '季数未知' : '第 $season 季';
    var selectedSeason = _selected.season;
    final selected = await showModalBottomSheet<SharedLibraryItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => StatefulBuilder(
        builder: (sheet, refresh) {
          final visible = seasons.length <= 1
              ? widget.entries
              : widget.entries
                    .where((i) => i.season == selectedSeason)
                    .toList();
          return SizedBox(
            height: MediaQuery.sizeOf(sheet).height * .62,
            child: Column(
              children: [
                const ListTile(title: Text('选择已共享剧集')),
                if (seasons.length > 1)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        const Text('季'),
                        const SizedBox(width: 12),
                        Expanded(
                          child: DropdownButton<String>(
                            key: const ValueKey('shared-season-select'),
                            value: seasonKey(selectedSeason),
                            isExpanded: true,
                            items: [
                              for (final season in seasons)
                                DropdownMenuItem(
                                  value: seasonKey(season),
                                  child: Text(seasonLabel(season)),
                                ),
                            ],
                            onChanged: (key) {
                              if (key != null)
                                refresh(
                                  () => selectedSeason = key == 'unknown'
                                      ? null
                                      : int.parse(key),
                                );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  child: ListView.builder(
                    itemCount: visible.length,
                    itemBuilder: (ctx, i) {
                      final item = visible[i];
                      return ListTile(
                        title: Text(_label(item)),
                        subtitle: Text(_size(item.size)),
                        trailing: item.id == _selected.id
                            ? const Icon(Icons.check)
                            : null,
                        onTap: () => Navigator.pop(ctx, item),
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
    if (mounted && selected != null) setState(() => _selected = selected);
  }

  Future<void> _play(bool startOver) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onPlay(_selected, startOver);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.watchFor(_selected);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.initial.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              widget.initial.title,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 12),
            Text(_label(_selected)),
            Text(_size(_selected.size)),
            const SizedBox(height: 12),
            const Text('离线共享 · 原文件，无需互联网'),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : () => _play(true),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('播放'),
                ),
                if (row != null &&
                    row.positionMs > 0 &&
                    row.durationMs - row.positionMs > 10000)
                  OutlinedButton.icon(
                    onPressed: _busy ? null : () => _play(false),
                    icon: const Icon(Icons.history),
                    label: const Text('继续观看'),
                  ),
                OutlinedButton.icon(
                  onPressed:
                      _busy || widget.canReceive?.call(_selected) == false
                      ? null
                      : () {
                          final selected = _selected;
                          Navigator.pop(context);
                          unawaited(widget.onReceive(selected));
                        },
                  icon: const Icon(Icons.download_outlined),
                  label: const Text('传到本机'),
                ),
                if (widget.entries.length > 1)
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _choose,
                    icon: const Icon(Icons.list),
                    label: const Text('选集'),
                  ),
              ],
            ),
            if (row != null && row.positionMs > 0) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(
                value: (row.positionMs / row.durationMs)
                    .clamp(0.0, 1.0)
                    .toDouble(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
