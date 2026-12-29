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
            widget.library.cover(item),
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
            FilledButton.icon(
              onPressed: busy ? null : () => play(),
              icon: const Icon(Icons.play_arrow),
              label: Text(position > 0 ? '恢复播放' : '播放'),
            ),
            if (position > 0 && length > position) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: position / length),
              Text(
                '剩余 ${((length - position) / 60000).ceil()} 分钟',
                textAlign: TextAlign.end,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
