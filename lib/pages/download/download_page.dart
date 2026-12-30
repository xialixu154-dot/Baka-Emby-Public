import 'package:baka/pages/download/frame_export_page.dart';
import 'package:baka/pages/download/offline_share_page.dart';
import 'package:baka/emby/emby_client.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/widgets/anime/post_card.dart';
import 'package:baka/utils/format_utils.dart';
import 'package:flutter/material.dart';

import 'package:baka/models/download_task.dart';
import 'package:baka/app/navigation.dart';
import 'package:baka/services/download/download_manager.dart';

class DownloadManagerPage extends StatefulWidget {
  final bool embedded;

  const DownloadManagerPage({super.key, this.embedded = false});

  @override
  State<DownloadManagerPage> createState() => _DownloadManagerPageState();
}

class _DownloadManagerPageState extends State<DownloadManagerPage> {
  final _service = downloads;
  bool _showFrameResults = false;
  bool _loading = true;
  bool _loadFailed = false;
  bool _selecting = false;
  bool _deletingCompleted = false;
  bool _deleting = false;
  final _selectedTasks = <String>{};

  bool _requiresIndividualApproval(DownloadTask task) =>
      (task.failure?.startsWith(downloadRestartRequiredPrefix) ?? false) ||
      (task.url.startsWith('emby://') &&
          pendingDownloadOrigin(task.failure) != null);
  void _applySelection(bool resume) {
    final chosen = _service.tasks
        .where(
          (task) =>
              _selectedTasks.contains(task.id) &&
              task.status != DownloadStatus.completed,
        )
        .toList();
    var applied = 0, skipped = 0;
    for (final task in chosen) {
      if (resume) {
        if (task.status != DownloadStatus.paused &&
            task.status != DownloadStatus.failed)
          continue;
        if (_requiresIndividualApproval(task)) {
          skipped++;
          continue;
        }
        _service.resume(task);
        applied++;
      } else if (task.status == DownloadStatus.downloading ||
          task.status == DownloadStatus.waiting) {
        _service.pause(task);
        applied++;
      }
    }
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已${resume ? '继续' : '暂停'} $applied 项' +
                (skipped > 0 ? ' · $skipped 项需单独确认' : ''),
          ),
        ),
      );
    }
  }

  void _enterCompletedDeletion() => setState(() {
    _selecting = true;
    _deletingCompleted = true;
    _selectedTasks.clear();
  });

  Future<void> _deleteCompletedSelection() async {
    if (_deleting) return;
    final chosen = _service.tasks
        .where(
          (task) =>
              task.status == DownloadStatus.completed &&
              _selectedTasks.contains(task.id),
        )
        .toSet();
    if (chosen.isEmpty) return;
    final bytes = chosen.fold<int>(
      0,
      (sum, task) => sum + task.progress.value.bytes,
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除所选下载？'),
        content: Text(
          '共 ${chosen.length} 个已下载视频，约 ${formatBytes(bytes)}。'
          '将删除本机下载文件，无法恢复。不会删除服务器影片、未完成任务或补帧成品。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(
              '确认删除',
              style: TextStyle(
                color: Theme.of(dialogContext).colorScheme.error,
              ),
            ),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _deleting) return;
    setState(() => _deleting = true);
    try {
      final result = await _service.deleteCompletedTasks(chosen);
      if (!mounted) return;
      _selectedTasks.retainAll(_service.tasks.map((t) => t.id).toSet());
      if (result.failed == 0) _exitSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已删除 ${result.deleted} 项' +
                (result.failed > 0 ? ' · ${result.failed} 项未删除，请重试' : ''),
          ),
        ),
      );
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('删除或保存记录未完成，请检查剩余任务后重试')));
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Widget _completedDeletionControls(List<DownloadTask> tasks) {
    final count = tasks.where((t) => _selectedTasks.contains(t.id)).length;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('已选 $count 项 · 仅删除已下载原片'),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: _deleting || tasks.isEmpty
                    ? null
                    : () => setState(() {
                        _selectedTasks.addAll(tasks.map((t) => t.id));
                      }),
                child: const Text('全选'),
              ),
              TextButton(
                onPressed: _deleting || count == 0
                    ? null
                    : () => setState(_selectedTasks.clear),
                child: const Text('取消全选'),
              ),
              OutlinedButton(
                onPressed: _deleting || count == 0
                    ? null
                    : _deleteCompletedSelection,
                child: Text(
                  _deleting ? '正在删除…' : '删除所选',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _enterTaskSelection() => setState(() {
    _selecting = true;
    _deletingCompleted = false;
    _selectedTasks.clear();
  });

  Future<void> _cancelIncompleteSelection({bool all = false}) async {
    if (_deleting) return;
    final chosen = _service.tasks
        .where(
          (task) =>
              task.status != DownloadStatus.completed &&
              (all || _selectedTasks.contains(task.id)),
        )
        .toSet();
    if (chosen.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('取消下载任务？'),
        content: Text(
          '将停止 ${chosen.length} 项未完成的下载并删除已下载部分，'
          '无法续传。已经下载完成的影片不会被删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('返回'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(
              '确认取消下载',
              style: TextStyle(
                color: Theme.of(dialogContext).colorScheme.error,
              ),
            ),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _deleting) return;
    setState(() => _deleting = true);
    try {
      final result = await _service.cancelIncompleteTasks(chosen);
      if (!mounted) return;
      _selectedTasks.retainAll(
        _service.tasks
            .where((t) => t.status != DownloadStatus.completed)
            .map((t) => t.id)
            .toSet(),
      );
      if (result.failed == 0) _exitSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已取消 ${result.deleted} 项下载' +
                (result.skipped > 0 ? ' · ${result.skipped} 项已完成或变化，未删除' : '') +
                (result.failed > 0 ? ' · ${result.failed} 项缓存未清理，请重试' : ''),
          ),
        ),
      );
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('部分任务取消或保存失败，请检查剩余任务')));
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Widget _selectionControls(List<DownloadTask> tasks) {
    final active = tasks
        .where((t) => t.status != DownloadStatus.completed)
        .toList();
    final count = active.where((t) => _selectedTasks.contains(t.id)).length;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('已选 $count 项 · 不删除原片'),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: _deleting || active.isEmpty
                    ? null
                    : () => setState(
                        () => _selectedTasks.addAll(active.map((t) => t.id)),
                      ),
                child: const Text('全选任务'),
              ),
              TextButton(
                onPressed: _deleting || count == 0
                    ? null
                    : () => setState(_selectedTasks.clear),
                child: const Text('清空选择'),
              ),
              OutlinedButton(
                onPressed: _deleting || count == 0
                    ? null
                    : () => _applySelection(false),
                child: const Text('暂停所选'),
              ),
              OutlinedButton(
                onPressed: _deleting || count == 0
                    ? null
                    : () => _applySelection(true),
                child: const Text('继续所选'),
              ),
              OutlinedButton(
                onPressed: _deleting || count == 0
                    ? null
                    : () => _cancelIncompleteSelection(),
                child: Text(
                  _deleting ? '正在取消…' : '取消所选下载',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void _exitSelection() => setState(() {
    _selecting = false;
    _deletingCompleted = false;
    _selectedTasks.clear();
  });

  Future<void> _load() async {
    if (mounted)
      setState(() {
        _loading = true;
        _loadFailed = false;
      });
    try {
      await _service.init();
      if (mounted) setState(() => _loading = false);
    } catch (_) {
      if (mounted)
        setState(() {
          _loading = false;
          _loadFailed = true;
        });
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !widget.embedded,
        title: Text(widget.embedded ? '下载管理' : '缓存'),
        actions: [
          if (_selecting)
            TextButton(
              onPressed: _deleting ? null : _exitSelection,
              child: const Text('完成'),
            ),
          if (!_selecting &&
              Theme.of(context).platform == TargetPlatform.android)
            IconButton(
              tooltip: '共享影片',
              icon: const Icon(Icons.wifi_tethering),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const OfflineSharePage(),
                ),
              ),
            ),
          if (!_selecting &&
              !_loading &&
              !_loadFailed &&
              Theme.of(context).platform == TargetPlatform.android)
            TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const FrameExportPage(),
                ),
              ),
              child: const Text('补帧'),
            ),
          if (!_selecting &&
              !_deleting &&
              !_loading &&
              !_loadFailed &&
              !_showFrameResults)
            PopupMenuButton<String>(
              onSelected: (val) {
                if (val == 'select_tasks') {
                  _enterTaskSelection();
                  return;
                }
                if (val == 'cancel_all') {
                  _cancelIncompleteSelection(all: true);
                  return;
                }
                if (val == 'delete_completed') {
                  _enterCompletedDeletion();
                  return;
                }
                if (val == 'pause_all') _service.pause();
                if (val == 'resume_all') _service.resume();
                if (val == 'clear_completed') {
                  _service.deleteWhere(
                    (task) => task.status == DownloadStatus.completed,
                    deleteFiles: false,
                  );
                }
              },
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'select_tasks', child: Text('选择任务')),
                PopupMenuItem(value: 'cancel_all', child: Text('全部取消下载')),
                PopupMenuItem(
                  value: 'delete_completed',
                  child: Text('批量删除已下载'),
                ),
                PopupMenuItem(value: 'pause_all', child: Text('全部暂停')),
                PopupMenuItem(value: 'resume_all', child: Text('全部继续')),
                PopupMenuItem(value: 'clear_completed', child: Text('清除已完成记录')),
              ],
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _loadFailed
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('无法读取下载记录，原文件未删除'),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: _load, child: const Text('重试')),
                ],
              ),
            )
          : Column(
              children: [
                if (_service.restoreSkippedCount > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Text(
                      '${_service.restoreSkippedCount} 条旧下载记录无法读取，已保留原数据',
                    ),
                  ),
                if (!_selecting &&
                    Theme.of(context).platform == TargetPlatform.android)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment(
                            value: false,
                            label: Text('原片'),
                            icon: Icon(Icons.download_done),
                          ),
                          ButtonSegment(
                            value: true,
                            label: Text('已补帧'),
                            icon: Icon(Icons.video_library_outlined),
                          ),
                        ],
                        selected: {_showFrameResults},
                        onSelectionChanged: (value) =>
                            setState(() => _showFrameResults = value.single),
                      ),
                    ),
                  ),
                Expanded(
                  child: _showFrameResults
                      ? ValueListenableBuilder(
                          valueListenable: _service.tasksListenable,
                          builder: (_, tasks, _) => FrameResultsPage(
                            embedded: true,
                            sourceTasks: tasks,
                          ),
                        )
                      : ValueListenableBuilder(
                          valueListenable: _service.tasksListenable,
                          builder: (context, tasks, _) =>
                              _buildTasks(context, tasks),
                        ),
                ),
              ],
            ),
    );
  }

  Widget _buildTasks(BuildContext context, List<DownloadTask> tasks) {
    final theme = Theme.of(context);
    if (_selecting) {
      final active = tasks
          .where(
            (t) => _deletingCompleted
                ? t.status == DownloadStatus.completed
                : t.status != DownloadStatus.completed,
          )
          .toList()
          .reversed
          .toList();
      return Column(
        children: [
          _deletingCompleted
              ? _completedDeletionControls(active)
              : _selectionControls(active),
          Expanded(
            child: active.isEmpty
                ? Center(
                    child: Text(_deletingCompleted ? '暂无已下载原片' : '暂无需要管理的下载任务'),
                  )
                : ListView.builder(
                    itemCount: active.length,
                    itemBuilder: (_, index) {
                      final task = active[index];
                      return CheckboxListTile(
                        key: ValueKey('select-${task.id}'),
                        title: Text(task.title),
                        subtitle: Text(
                          [
                            task.subtitle,
                            task.status.label,
                            if (_deletingCompleted)
                              formatBytes(task.progress.value.bytes),
                          ].whereType<String>().join(' · '),
                        ),
                        value: _selectedTasks.contains(task.id),
                        onChanged: _deleting
                            ? null
                            : (on) => setState(() {
                                if (on == true) {
                                  _selectedTasks.add(task.id);
                                } else {
                                  _selectedTasks.remove(task.id);
                                }
                              }),
                      );
                    },
                  ),
          ),
        ],
      );
    }
    if (tasks.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.download_done_rounded,
              size: 48,
              color: theme.disabledColor,
            ),
            const SizedBox(height: 12),
            Text(
              '暂时没有任何下载',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    final active = <DownloadTask>[];
    final activeIndex = <String, int>{};
    final completed = <_DownloadGroup>[];
    final groupIndex = <String, int>{};
    for (final task in tasks.reversed) {
      if (task.status != DownloadStatus.completed) {
        activeIndex[task.id] = active.length;
        active.add(task);
      } else {
        final index = groupIndex.putIfAbsent(task.collectionKey, () {
          completed.add(
            _DownloadGroup(task.collectionKey, task.title, task.thumbnail),
          );
          return completed.length - 1;
        });
        final group = completed[index];
        group.count++;
        group.bytes += task.progress.value.total;
      }
    }
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
          sliver: SliverMainAxisGroup(
            slivers: [
              if (active.isNotEmpty) ...[
                SliverToBoxAdapter(
                  child: Row(
                    children: [
                      Expanded(
                        child: _sectionTitle(theme, '下载中 · ${active.length}'),
                      ),
                      TextButton(
                        onPressed: _deleting ? null : _enterTaskSelection,
                        child: const Text('批量管理'),
                      ),
                      TextButton(
                        onPressed: _deleting
                            ? null
                            : () => _cancelIncompleteSelection(all: true),
                        child: Text(
                          '全部取消',
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                      ),
                    ],
                  ),
                ),
                SliverList.builder(
                  itemCount: active.length,
                  findChildIndexCallback: (key) =>
                      activeIndex[(key as ValueKey<String>).value],
                  itemBuilder: (_, i) =>
                      _TaskCard(key: ValueKey(active[i].id), task: active[i]),
                ),
              ],
              if (completed.isNotEmpty) ...[
                SliverToBoxAdapter(
                  child: Row(
                    children: [
                      Expanded(
                        child: _sectionTitle(
                          theme,
                          '已完成 · ${completed.length}',
                        ),
                      ),
                      TextButton(
                        onPressed: _enterCompletedDeletion,
                        child: const Text('批量删除'),
                      ),
                    ],
                  ),
                ),
                SliverList.builder(
                  itemCount: completed.length,
                  findChildIndexCallback: (key) =>
                      groupIndex[(key as ValueKey<String>).value],
                  itemBuilder: (_, i) => _AnimeGroupCard(
                    key: ValueKey(completed[i].key),
                    group: completed[i],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _sectionTitle(ThemeData theme, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
      child: Text(
        title,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

Widget _dismissBackground(ThemeData theme) {
  return Container(
    margin: const EdgeInsets.only(bottom: 8),
    decoration: BoxDecoration(
      color: theme.colorScheme.error,
      borderRadius: BorderRadius.circular(12),
    ),
    alignment: Alignment.centerRight,
    padding: const EdgeInsets.only(right: 24),
    child: const Icon(Icons.delete_outline_rounded, color: Colors.white),
  );
}

class _Thumbnail extends StatelessWidget {
  const _Thumbnail({this.url});

  final String? url;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fallback = ColoredBox(
      color: theme.colorScheme.onSurface.withValues(alpha: 0.06),
      child: Icon(Icons.movie_outlined, color: theme.disabledColor),
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: 96,
        height: 60,
        child: (url == null || url!.isEmpty)
            ? fallback
            : buildNetworkImage(url!, 96, 60, cacheWidth: 192),
      ),
    );
  }
}

class _TaskCard extends StatelessWidget {
  final DownloadTask task;

  const _TaskCard({required this.task, super.key});

  Future<void> _onTap(BuildContext context) async {
    final service = downloads;
    switch (task.status) {
      case DownloadStatus.downloading:
      case DownloadStatus.waiting:
        service.pause(task);
      case DownloadStatus.paused:
      case DownloadStatus.failed:
        if (task.failure?.startsWith(downloadRestartRequiredPrefix) ?? false) {
          final accepted = await showDialog<bool>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: const Text('确认重新下载？'),
              content: const Text(
                '服务器无法确认原来的部分文件可安全续传。重新下载会消耗完整影片的流量。取消可保留已有文件。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialog, true),
                  child: const Text('重新下载'),
                ),
              ],
            ),
          );
          if (accepted == true && context.mounted)
            service.restartDownload(task);
          return;
        }
        final origin = task.url.startsWith('emby://')
            ? pendingDownloadOrigin(task.failure)
            : null;
        if (origin != null) {
          final accepted = await showDialog<bool>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: const Text('允许外部下载线路？'),
              content: Text(
                'Emby 将下载重定向至 ${origin.authority}。只下载视频，不发送 Emby 登录信息。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog, false),
                  child: const Text('取消'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialog, true),
                  child: const Text('记住并下载'),
                ),
              ],
            ),
          );
          if (accepted != true || !context.mounted) return;
          bool saved = false;
          try {
            saved = await service.rememberEmbyDownloadOrigin(task, origin);
          } catch (_) {
            // Do not resume a download when trust could not be saved.
          }
          if (!context.mounted) return;
          if (!saved) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('无法确认线路，请重试或重新登录 Emby')),
            );
            return;
          }
        }
        service.resume(task);
      case DownloadStatus.completed:
        if (task.filePath != null) {
          NavigationService.toPlayback(
            context,
            PlaybackRequest.fromMap({
              'source': '_local',
              'title': task.title,
              'episodeTitle': task.subtitle,
              'localFilePath': task.filePath!,
              'danmakuPath': task.danmakuPath,
              'id': 0,
            }),
            autoMatch: false,
          );
        }
    }
  }

  Color _statusColor(ThemeData theme, DownloadStatus status) {
    return switch (status) {
      DownloadStatus.downloading => theme.colorScheme.primary,
      DownloadStatus.paused => const Color(0xFFF59E0B),
      DownloadStatus.failed => theme.colorScheme.error,
      _ => theme.colorScheme.onSurfaceVariant,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Dismissible(
      key: ValueKey('dismiss_${task.id}'),
      direction: DismissDirection.endToStart,
      onDismissed: (_) =>
          downloads.deleteWhere((item) => identical(item, task)),
      background: _dismissBackground(theme),
      child: ValueListenableBuilder<DownloadStatus>(
        valueListenable: task.statusNotifier,
        builder: (context, status, _) {
          final statusText = status.label;
          final actionIcon = switch (status) {
            DownloadStatus.waiting ||
            DownloadStatus.downloading => Icons.pause_rounded,
            DownloadStatus.paused ||
            DownloadStatus.completed => Icons.play_arrow_rounded,
            DownloadStatus.failed => Icons.refresh_rounded,
          };
          final statusColor = _statusColor(theme, status);

          return Container(
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.04),
              borderRadius: BorderRadius.circular(12),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => _onTap(context),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Row(
                  children: [
                    _Thumbnail(url: task.thumbnail),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            task.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            task.subtitle ?? '未知剧集',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          if (status == DownloadStatus.failed)
                            Text('${task.failure ?? "下载失败"} · 点击重试'),
                          if (status == DownloadStatus.completed) ...[
                            const SizedBox(height: 4),
                            Text(
                              formatBytes(task.progress.value.total),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ] else ...[
                            const SizedBox(height: 8),
                            ValueListenableBuilder<DownloadProgress>(
                              valueListenable: task.progress,
                              builder: (context, progress, _) => Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(2),
                                    child: LinearProgressIndicator(
                                      value:
                                          task.kind == DownloadTaskKind.file &&
                                              progress.total == 0 &&
                                              status ==
                                                  DownloadStatus.downloading
                                          ? null
                                          : progress.fraction,
                                      minHeight: 3,
                                      backgroundColor: theme
                                          .colorScheme
                                          .onSurface
                                          .withValues(alpha: 0.08),
                                      color: statusColor,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    progress.total > 0
                                        ? '$statusText · ${formatBytes(progress.bytes)} / ${formatBytes(progress.total)}'
                                        : task.kind == DownloadTaskKind.file
                                        ? '$statusText · ${formatBytes(progress.bytes)}'
                                        : '$statusText · ${(progress.fraction * 100).toStringAsFixed(0)}%',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: statusColor,
                                    ),
                                  ),
                                  if (status == DownloadStatus.downloading)
                                    ValueListenableBuilder<bool>(
                                      valueListenable: task.playbackWaiting,
                                      builder: (context, waiting, _) =>
                                          ValueListenableBuilder<double>(
                                            valueListenable:
                                                task.bytesPerSecond,
                                            builder: (context, speed, _) {
                                              final remaining =
                                                  progress.total -
                                                  progress.bytes;
                                              final eta =
                                                  speed > 0 && remaining > 0
                                                  ? ' · 约 ${(remaining / speed / 60).ceil()} 分钟'
                                                  : '';
                                              return Text(
                                                waiting
                                                    ? '播放优先 · 等待缓冲恢复'
                                                    : '${formatBytes(speed.round())}/s$eta',
                                                style:
                                                    theme.textTheme.bodySmall,
                                              );
                                            },
                                          ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      actionIcon,
                      size: 22,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _DownloadGroup {
  _DownloadGroup(this.key, this.title, this.thumbnail);
  final String key;
  final String title;
  final String? thumbnail;
  int count = 0;
  int bytes = 0;
}

class _AnimeGroupCard extends StatelessWidget {
  const _AnimeGroupCard({required this.group, super.key});
  final _DownloadGroup group;

  Future<bool?> _confirmDelete(BuildContext context) {
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除合集'),
        content: Text('确定要删除《${group.title}》的所有已下载剧集吗？这会清除本地文件且无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              '删除',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final title = group.title;

    return Dismissible(
      key: ValueKey('dismiss_group_${group.key}'),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) => _confirmDelete(context),
      onDismissed: (_) => downloads.deleteWhere(
        (task) =>
            task.status == DownloadStatus.completed &&
            task.collectionKey == group.key,
      ),
      background: _dismissBackground(theme),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        decoration: BoxDecoration(
          color: theme.colorScheme.onSurface.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(12),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  _AnimeGroupPage(title: title, collectionKey: group.key),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                _Thumbnail(url: group.thumbnail),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '共 ${group.count} 集 · ${formatBytes(group.bytes)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 22,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AnimeGroupPage extends StatefulWidget {
  final String title;

  final String collectionKey;
  const _AnimeGroupPage({required this.title, required this.collectionKey});

  @override
  State<_AnimeGroupPage> createState() => _AnimeGroupPageState();
}

class _AnimeGroupPageState extends State<_AnimeGroupPage> {
  final _service = downloads;
  List<DownloadTask> _tasks = [];

  @override
  void initState() {
    super.initState();
    _readTasks();
    _service.tasksListenable.addListener(_onTasksChanged);
  }

  @override
  void dispose() {
    _service.tasksListenable.removeListener(_onTasksChanged);
    super.dispose();
  }

  void _readTasks() {
    _tasks = [
      for (final task in _service.tasks.reversed)
        if (task.status == DownloadStatus.completed &&
            task.collectionKey == widget.collectionKey)
          task,
    ];
  }

  void _onTasksChanged() => setState(_readTasks);

  @override
  Widget build(BuildContext context) {
    if (_tasks.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            ModalRoute.of(context)?.isCurrent == true &&
            _tasks.isEmpty &&
            Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      });
    }
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: ListView.builder(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        itemCount: _tasks.length,
        itemBuilder: (context, i) =>
            _TaskCard(key: ValueKey(_tasks[i].id), task: _tasks[i]),
      ),
    );
  }
}
