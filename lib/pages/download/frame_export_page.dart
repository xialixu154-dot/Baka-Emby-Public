import 'dart:io';

import 'package:baka/models/download_task.dart';
import 'package:baka/app/navigation.dart';
import 'package:baka/playback/domain/playback_request.dart';
import 'package:baka/widgets/anime/post_card.dart';
import 'package:baka/core/app_logger.dart';
import 'package:baka/services/download/download_manager.dart';
import 'package:baka/services/frame_export/export.dart';
import 'package:baka/services/frame_export/recipe.dart';
import 'package:baka/utils/format_utils.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _rowHeight = 104.0;

String episodeLabel(DownloadTask task) {
  final n = task.episodeNumber;
  if (n != null && n > 0) return '第 $n 集';
  final label = task.subtitle?.trim();
  if (label == null || label.isEmpty) return '视频';
  final match = RegExp(r'(?:^| · )(\d+)$').firstMatch(label);
  return match == null ? label : '第 ${match.group(1)} 集';
}

Set<String> completedSourceIds(
  List<dynamic> rows, [
  List<DownloadTask> tasks = const [],
]) {
  final result = <String>{
    for (final row in rows)
      if (row is Map && row['sourceId'] is String) row['sourceId'] as String,
  };
  for (final row in rows) {
    if (row is! Map || row['legacy'] != true) continue;
    final name = row['title'] as String? ?? '';
    final matches = tasks.where((task) {
      final full = [
        task.title,
        if (task.subtitle?.isNotEmpty ?? false) task.subtitle!,
      ].join(' · ');
      final clean = String.fromCharCodes(
        full.codeUnits.where((c) => c >= 32 && c <= 126 || c > 159),
      ).replaceAll(RegExp(r'[/\\:*?"<>|]'), '_').trim();
      // The older filename stores only 45 UTF-16 code units; do not infer
      // identity from a truncated title or from a title without an episode.
      if (clean.isEmpty ||
          clean.length > 45 ||
          (task.subtitle?.isEmpty ?? true))
        return false;
      return name.startsWith('Baka-2x-$clean · ') ||
          name.startsWith('Baka-2x-$clean-');
    }).toList();
    if (matches.length == 1) result.add(matches.single.id);
  }
  return result;
}

double? stageProgress(String text) {
  final match = RegExp(r'(\d{1,3})%').firstMatch(text);
  if (match == null) return null;
  return (int.parse(match.group(1)!) / 100).clamp(0.0, 1.0).toDouble();
}

class FrameCover extends StatelessWidget {
  const FrameCover({super.key, this.path, this.url});
  final String? path;
  final String? url;
  @override
  Widget build(BuildContext context) {
    final fallback = ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Center(child: Icon(Icons.movie_outlined)),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: 72,
        height: 56,
        child: path != null && path!.isNotEmpty
            ? Image.file(
                File(path!),
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => fallback,
              )
            : url != null && url!.isNotEmpty
            ? buildNetworkImage(url!, 72, 56, cacheWidth: 144)
            : fallback,
      ),
    );
  }
}

bool canSelectFor2x(DownloadTask task) {
  final path = task.filePath;
  return task.status == DownloadStatus.completed &&
      path != null &&
      path.isNotEmpty;
}

/// Applies one paint/erase decision to every crossed row, including fast swipes.
class FrameSelection {
  final ids = <String>{};
  int? _last;
  bool _adding = false;

  void toggle(String id) {
    if (!ids.remove(id)) ids.add(id);
  }

  void begin(List<String> order, int index) {
    _last = index;
    _adding = !ids.contains(order[index]);
    move(order, index);
  }

  void move(List<String> order, int index) {
    final last = _last;
    if (last == null || last >= order.length) return;
    final first = last < index ? last : index;
    final end = last > index ? last : index;
    for (var i = first; i <= end; i++) {
      if (_adding) {
        ids.add(order[i]);
      } else {
        ids.remove(order[i]);
      }
    }
    _last = index;
  }

  void finish() => _last = null;
}

class FrameExportPage extends StatefulWidget {
  const FrameExportPage({
    super.key,
    this.tasks,
    this.jobFactory,
    this.scanFactory,
  });
  final ValueListenable<List<DownloadTask>>? tasks;
  final Job Function(FrameMode)? jobFactory;
  final Job Function()? scanFactory;

  @override
  State<FrameExportPage> createState() => _FrameExportPageState();
}

class _FrameExportPageState extends State<FrameExportPage> {
  ValueListenable<List<DownloadTask>> get _tasks =>
      widget.tasks ?? downloads.tasksListenable;
  final _selection = FrameSelection();
  final _list = GlobalKey();
  final _scroll = ScrollController();
  final _errors = <String, String>{};
  Job? _job;
  bool _busy = false;
  bool _scanning = false;
  bool _auto = false;
  bool get _locked => _busy || _scanning;
  final _scans = <String, FrameScanResult>{};
  bool _cancel = false;
  String _status = '';
  String? _activeTitle;
  final _completed = <String>{};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _refreshCompleted();
  }

  Future<void> _refreshCompleted() async {
    try {
      final rows = await Job.channel.invokeListMethod<dynamic>('list2x') ?? [];
      if (!mounted) return;
      setState(() {
        _completed
          ..clear()
          ..addAll(completedSourceIds(rows, _tasks.value));
        _selection.ids.removeAll(_completed);
        _loading = false;
      });
    } catch (_) {
      if (mounted)
        setState(() {
          _loading = false;
          _status = '无法读取成品记录，请返回后重试';
        });
    }
  }

  FrameMode _mode = FrameMode.fast;

  @override
  void dispose() {
    _job?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _drag(List<String> order, Offset global, bool start) {
    final box = _list.currentContext?.findRenderObject();
    if (box is! RenderBox || order.isEmpty || !_scroll.hasClients) return;
    final y = box.globalToLocal(global).dy.clamp(0, box.size.height - 1);
    final i = ((y + _scroll.offset) / _rowHeight).floor().clamp(
      0,
      order.length - 1,
    );
    setState(() {
      if (start) {
        _selection.begin(order, i);
      } else {
        _selection.move(order, i);
      }
      if (_auto)
        _selection.ids.removeWhere((id) => _scans[id]?.supported == false);
    });
  }

  Future<void> _scan(List<DownloadTask> available) async {
    if (_locked || available.isEmpty) return;
    setState(() {
      _scanning = true;
      _cancel = false;
      _scans.clear();
      _errors.clear();
      _status = '扫描设备补帧能力…';
    });
    try {
      Map<dynamic, dynamic> capabilities = {};
      try {
        capabilities =
            await Job.channel.invokeMapMethod<dynamic, dynamic>(
              'anvilCapabilities48',
            ) ??
            {};
      } catch (_) {
        // No confirmed native capability on this device.
      }
      final gpu =
          const bool.fromEnvironment('BAKA_ANVIL') &&
          capabilities['gpu'] == true;
      final npu =
          const bool.fromEnvironment('BAKA_NPU') && capabilities['npu'] == true;
      Log.i(
        'FrameExport',
        '扫描设备 soc=${capabilities['soc'] ?? '未知'} GPU=$gpu NPU模型候选=$npu',
      );
      for (final task in available) {
        if (!mounted || _cancel) break;
        final job = widget.scanFactory?.call() ?? Job(mode: FrameMode.fast);
        _job = job;
        setState(() {
          _activeTitle = '${task.title} · ${episodeLabel(task)}';
          _status = '扫描片源…';
        });
        FrameScanResult result;
        try {
          result = await job.scan(task, gpu: gpu, npu: npu);
        } catch (error) {
          result = FrameScanResult(null, error is String ? error : '读取或扫描失败');
          Log.w('FrameExport', '扫描失败: ${result.reason}');
        }
        if (!mounted || _cancel) break;
        setState(() {
          _scans[task.id] = result;
          if (!result.supported) _selection.ids.remove(task.id);
        });
        _job = null;
      }
    } finally {
      _job = null;
      if (mounted)
        setState(() {
          _scanning = false;
          _activeTitle = null;
          _auto = true;
          final supported = _scans.values.where((v) => v.supported).length;
          _status = '${_cancel ? '扫描已取消 · ' : ''}适配完成 $supported 项 · 尚未实际补帧';
        });
    }
  }

  Future<void> _shareLogs() async {
    try {
      await Log.shareLogs();
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('导出日志失败，请稍后重试')));
    }
  }

  Future<void> _start(List<DownloadTask> selected) async {
    if (_locked || selected.isEmpty) return;
    setState(() {
      _busy = true;
      _cancel = false;
      _errors.clear();
      _activeTitle = null;
      _status = '准备补帧…';
    });
    var successes = 0;
    var npuSuccess = 0;
    var gpuSuccess = 0;
    var cpuSuccess = 0;
    var fallbacks = 0;
    var failures = 0;
    var skipped = 0;
    try {
      for (var i = 0; i < selected.length && !_cancel && mounted; i++) {
        final task = selected[i];
        final mode = _auto ? (_scans[task.id]?.mode ?? FrameMode.fast) : _mode;
        final job = widget.jobFactory?.call(mode) ?? Job(mode: mode);
        Log.i('FrameExport', '任务模式=${mode.name} 自动=$_auto');
        _job = job;
        if (mounted)
          setState(() {
            _activeTitle = '${task.title} · ${episodeLabel(task)}';
            _status = '检查视频…';
            _errors[task.id] = _status;
          });
        try {
          final result = await job.export(task, (value) {
            if (mounted && !_cancel)
              setState(() {
                _status = value;
                _errors[task.id] = value;
              });
          });
          if (result == FrameExportResult.alreadyHigh) {
            skipped++;
            _errors[task.id] = '原片帧率已足够，未重新编码';
          } else {
            successes++;
            _completed.add(task.id);
            if (job.completedBackend?.startsWith('NPU') ?? false) {
              npuSuccess++;
            } else if (job.completedBackend?.startsWith('GPU') ?? false) {
              gpuSuccess++;
            } else {
              cpuSuccess++;
            }
            if (job.fallbackReason != null) fallbacks++;
            _errors[task.id] =
                '完成 · ${job.completedBackend ?? 'CPU'}${job.fallbackReason != null ? ' · 回退：${job.fallbackReason}' : ''}';
          }
          if (mounted) setState(() => _selection.ids.remove(task.id));
        } catch (e) {
          if (!_cancel) {
            failures++;
            _errors[task.id] = e is String
                ? e
                : e is PlatformException
                ? e.message ?? '无法保存'
                : '无法读取视频或不支持此格式';
            Log.w(
              'FrameExport',
              '任务失败: ${_errors[task.id]} (${e.runtimeType})',
            );
          }
        } finally {
          _job = null;
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _activeTitle = null;
          _status =
              '${_cancel ? '已取消剩余任务 · ' : ''}完成 $successes（NPU $npuSuccess / GPU $gpuSuccess / CPU $cpuSuccess）· 回退 $fallbacks · 跳过 $skipped · 失败 $failures';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_locked,
    child: Scaffold(
      appBar: AppBar(
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('2× 补帧'),
            Text('实验功能（开发中）', style: TextStyle(fontSize: 11)),
          ],
        ),
        actions: [
          TextButton(onPressed: _shareLogs, child: const Text('导出日志')),
          TextButton(
            onPressed: _locked
                ? null
                : () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            FrameResultsPage(sourceTasks: _tasks.value),
                      ),
                    );
                    await _refreshCompleted();
                  },
            child: const Text('已完成'),
          ),
        ],
      ),
      body: ValueListenableBuilder(
        valueListenable: _tasks,
        builder: (context, tasks, _) {
          final available = tasks
              .where(
                (task) => canSelectFor2x(task) && !_completed.contains(task.id),
              )
              .toList();
          final order = available
              .where((task) => !_auto || _scans[task.id]?.supported != false)
              .map((task) => task.id)
              .toList();
          final selected = available
              .where(
                (task) =>
                    order.contains(task.id) && _selection.ids.contains(task.id),
              )
              .toList();
          final all = order.isNotEmpty && selected.length == order.length;
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: _locked || available.isEmpty
                            ? null
                            : () => _scan(available),
                        icon: const Icon(Icons.document_scanner_outlined),
                        label: const Text('一键扫描并适配'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_auto) const Chip(label: Text('按集自动')),
                  ],
                ),
              ),
              ListTile(
                title: Text(_auto ? '自动适配（NPU / GPU / CPU）' : '补帧模式'),
                subtitle: Text(
                  _auto
                      ? '按片源选择推荐方式，实际后端以补帧日志为准'
                      : switch (_mode) {
                          FrameMode.fast => '快速运动补偿 · 保持原分辨率',
                          FrameMode.quality => '原版算法 · 精细运动估计',
                          FrameMode.anvil => 'GPU 直补 · 保留原分辨率，无 B 帧 H.264',
                          FrameMode.anvilCompatible =>
                            'GPU 兼容 · 不合规片源先高质量整理再补帧，原片保留',
                          FrameMode.hardware => '骁龙硬件编码试验 · 插帧仍用 CPU',
                          FrameMode.npu => '骁龙 8 至尊 · 1080p NPU+GPU 试验，不支持则回退',
                        },
                ),
                trailing: DropdownButton<FrameMode>(
                  value: _auto ? null : _mode,
                  hint: const Text('自动'),
                  onChanged: _locked
                      ? null
                      : (value) {
                          if (value != null)
                            setState(() {
                              _mode = value;
                              _auto = false;
                            });
                        },
                  items: const [
                    DropdownMenuItem(value: FrameMode.fast, child: Text('快速')),
                    DropdownMenuItem(
                      value: FrameMode.quality,
                      child: Text('精细'),
                    ),
                    DropdownMenuItem(
                      value: FrameMode.hardware,
                      child: Text('硬件编码'),
                    ),
                    if (bool.fromEnvironment('BAKA_ANVIL'))
                      DropdownMenuItem(
                        value: FrameMode.anvil,
                        child: Text('ANVIL GPU'),
                      ),
                    if (bool.fromEnvironment('BAKA_ANVIL'))
                      DropdownMenuItem(
                        value: FrameMode.anvilCompatible,
                        child: Text('GPU 兼容'),
                      ),
                    if (bool.fromEnvironment('BAKA_NPU'))
                      DropdownMenuItem(
                        value: FrameMode.npu,
                        child: Text('NPU 试验'),
                      ),
                  ],
                ),
              ),
              ListTile(
                leading: Checkbox(
                  value: all,
                  onChanged: _locked || order.isEmpty
                      ? null
                      : (_) => setState(() {
                          if (all) {
                            _selection.ids.removeAll(order);
                          } else {
                            _selection.ids.addAll(order);
                          }
                        }),
                ),
                title: Text('全选 · 已选 ${selected.length} 项'),
                subtitle: const Text('长按左侧复选框，上下滑动可连续选择'),
              ),
              if (tasks.any(
                (t) =>
                    t.status == DownloadStatus.completed && !canSelectFor2x(t),
              ))
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: Text('尚未找到本地文件的缓存不能补帧。'),
                ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : available.isEmpty
                    ? const Center(child: Text('没有可补帧的已下载视频'))
                    : ListView.builder(
                        key: _list,
                        controller: _scroll,
                        itemExtent: _rowHeight,
                        itemCount: available.length,
                        itemBuilder: (_, i) {
                          final task = available[i];
                          final scan = _scans[task.id];
                          final selectable = !_auto || scan?.supported != false;
                          final label = [
                            episodeLabel(task),
                            formatBytes(task.progress.value.total),
                          ].where((e) => e?.isNotEmpty ?? false).join(' · ');
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 8,
                            ),
                            leading: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                GestureDetector(
                                  onLongPressStart: _locked || !selectable
                                      ? null
                                      : (d) => _drag(
                                          available.map((t) => t.id).toList(),
                                          d.globalPosition,
                                          true,
                                        ),
                                  onLongPressMoveUpdate: _locked || !selectable
                                      ? null
                                      : (d) => _drag(
                                          available.map((t) => t.id).toList(),
                                          d.globalPosition,
                                          false,
                                        ),
                                  onLongPressEnd: _locked || !selectable
                                      ? null
                                      : (_) => _selection.finish(),
                                  onLongPressCancel: _selection.finish,
                                  child: Checkbox(
                                    value: _selection.ids.contains(task.id),
                                    onChanged: _locked || !selectable
                                        ? null
                                        : (_) => setState(
                                            () => _selection.toggle(task.id),
                                          ),
                                  ),
                                ),
                                FrameCover(url: task.thumbnail),
                              ],
                            ),
                            title: Text(
                              task.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              [
                                label,
                                if (scan != null)
                                  '${scan.label} · ${scan.reason}',
                                ?_errors[task.id],
                              ].join(' · '),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onLongPress: _errors.containsKey(task.id)
                                ? () => showDialog<void>(
                                    context: context,
                                    builder: (context) => AlertDialog(
                                      title: Text(
                                        '${task.title} · ${episodeLabel(task)}',
                                      ),
                                      content: Text(_errors[task.id]!),
                                      actions: [
                                        TextButton(
                                          onPressed: () =>
                                              Navigator.pop(context),
                                          child: const Text('关闭'),
                                        ),
                                      ],
                                    ),
                                  )
                                : null,
                            onTap: _locked || !selectable
                                ? null
                                : () => setState(
                                    () => _selection.toggle(task.id),
                                  ),
                          );
                        },
                      ),
              ),
              SafeArea(
                top: false,
                minimum: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_locked && _activeTitle != null)
                      Text(
                        _activeTitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    if (_status.isNotEmpty) Text(_status),
                    if (_locked)
                      LinearProgressIndicator(value: stageProgress(_status)),
                    FilledButton(
                      onPressed: _locked
                          ? (_cancel
                                ? null
                                : () {
                                    setState(() {
                                      _cancel = true;
                                      _status = '正在取消…';
                                    });
                                    _job?.cancel();
                                  })
                          : (_loading || selected.isEmpty
                                ? null
                                : () => _start(selected)),
                      child: Text(
                        _scanning
                            ? '取消扫描'
                            : _busy
                            ? '取消补帧'
                            : '开始 2× 补帧',
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
}

class FrameResultsPage extends StatefulWidget {
  const FrameResultsPage({
    super.key,
    this.embedded = false,
    this.sourceTasks = const [],
  });
  final List<DownloadTask> sourceTasks;
  final bool embedded;

  @override
  State<FrameResultsPage> createState() => _FrameResultsPageState();
}

class _FrameResultsPageState extends State<FrameResultsPage> {
  late Future<List<dynamic>> _items = _load();

  Future<List<dynamic>> _load() async =>
      await Job.channel.invokeListMethod<dynamic>('list2x') ?? [];

  final _exporting = <String>{};

  Future<void> _exportGallery(String id) async {
    if (_exporting.contains(id)) return;
    setState(() => _exporting.add(id));
    String message;
    try {
      await Job.channel.invokeMethod<void>('exportGallery2x', id);
      message = '已导入相册，软件内成品保留';
    } on PlatformException catch (e) {
      message = e.message ?? '导入相册失败';
    } finally {
      if (mounted) setState(() => _exporting.remove(id));
    }
    if (mounted)
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _play(int id) async {
    try {
      await Job.channel.invokeMethod<void>('play2x', id);
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message ?? '无法打开成品')));
        setState(() => _items = _load());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final results = FutureBuilder<List<dynamic>>(
      future: _items,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) return const Center(child: Text('无法读取补帧成品'));
        final rows = snapshot.data ?? [];
        if (rows.isEmpty) return const Center(child: Text('还没有补帧成品'));
        return RefreshIndicator(
          onRefresh: () async {
            setState(() => _items = _load());
            await _items;
          },
          child: ListView.builder(
            physics: const AlwaysScrollableScrollPhysics(),
            itemCount: rows.length,
            itemBuilder: (_, i) {
              final row = rows[i] as Map;
              final raw = row['title'] as String;
              final id = row['id'];
              final private = id is String && row['path'] is String;
              final title = private
                  ? raw
                  : raw
                        .replaceFirst('Baka-2x-', '')
                        .replaceFirst(RegExp(r'-[0-9a-f]{8}.*\.mkv$'), '');
              final details = [
                if (private && (row['episode'] as String? ?? '').isNotEmpty)
                  row['episode'],
                if (private) row['fps'],
                if (private) row['backend'],
                formatBytes(row['size'] as int),
                if (!private) '旧版相册成品',
              ].where((e) => e != null && e.toString().isNotEmpty).join(' · ');
              String? thumbnail;
              if (private && row['sourceId'] is String) {
                for (final task in widget.sourceTasks) {
                  if (task.id == row['sourceId']) {
                    thumbnail = task.thumbnail;
                    break;
                  }
                }
              }
              return ListTile(
                leading: FrameCover(
                  path: row['coverPath'] as String?,
                  url: thumbnail,
                ),
                title: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(details),
                trailing: private
                    ? TextButton(
                        onPressed: _exporting.contains(id)
                            ? null
                            : () => _exportGallery(id),
                        child: Text(_exporting.contains(id) ? '导入中' : '导入相册'),
                      )
                    : const Icon(Icons.play_arrow_rounded),
                onTap: () {
                  if (private) {
                    NavigationService.toPlayback(
                      context,
                      PlaybackRequest.fromMap({
                        'source': '_local',
                        'title': raw,
                        'episodeTitle': row['episode'],
                        'localFilePath': row['path'],
                        'id': 0,
                      }),
                      autoMatch: false,
                    );
                  } else if (id is int) {
                    _play(id);
                  }
                },
              );
            },
          ),
        );
      },
    );
    final refresh = IconButton(
      tooltip: '刷新',
      onPressed: () => setState(() => _items = _load()),
      icon: const Icon(Icons.refresh),
    );
    if (widget.embedded) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                const Expanded(child: Text('已补帧成品 · 原片保留')),
                refresh,
              ],
            ),
          ),
          Expanded(child: results),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('已完成 2× 补帧'), actions: [refresh]),
      body: results,
    );
  }
}
