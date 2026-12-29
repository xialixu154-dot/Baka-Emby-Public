import 'package:flutter/foundation.dart';

enum SubtitleSource {
  embedded('视频内嵌'),
  emby('Emby 外挂'),
  phone('手机外挂');

  const SubtitleSource(this.label);
  final String label;
}

typedef SubtitleRef = ({SubtitleSource source, int? index});

// Do not include the raw codec string or track title in copied diagnostics.
enum SubtitleCodec {
  srt('SRT / SubRip'),
  ass('ASS'),
  ssa('SSA'),
  vtt('WebVTT'),
  tx3g('mov_text'),
  pgs('PGS / hdmv_pgs_subtitle', bitmap: true),
  dvd('VobSub / dvd_subtitle', bitmap: true),
  dvb('dvb_subtitle', bitmap: true),
  xsub('XSUB', bitmap: true),
  unknown('未知');

  const SubtitleCodec(this.label, {this.bitmap = false});
  final String label;
  final bool bitmap;

  static SubtitleCodec parse(String value) => switch (value.toLowerCase()) {
    'subrip' || 'srt' => srt,
    'ass' => ass,
    'ssa' => ssa,
    'webvtt' || 'vtt' => vtt,
    'mov_text' || 'tx3g' => tx3g,
    'hdmv_pgs_subtitle' || 'pgssub' || 'pgs' => pgs,
    'dvd_subtitle' || 'dvdsub' => dvd,
    'dvb_subtitle' || 'dvbsub' => dvb,
    'xsub' => xsub,
    _ => unknown,
  };
}

enum SubtitleOutput { native, direct, flutter, fallback }

enum SubtitleStep {
  loading('加载中'),
  mounting('挂载中'),
  selecting('选轨中'),
  loadFailed('加载失败'),
  mountFailed('挂载失败'),
  selectFailed('选轨失败'),
  selected('已选轨');

  const SubtitleStep(this.label);
  final String label;
}

enum SyncPhase {
  startup('开播'),
  continuous('连续播放'),
  afterSeek('拖动后'),
  otherSeek('自动或远程跳转后');

  const SyncPhase(this.label);
  final String label;
}

typedef _Reading = ({int positionMs, double? diffMs, int delayMs});

// Sample only moving media, never from a widget build or on every video frame.
// The next advancing position after a seek starts a new observation window.
class SyncSampler {
  final _readings = <SyncPhase, List<_Reading>>{};
  SyncPhase _phase = SyncPhase.startup;
  int? _lastMs;
  int? _seekTargetMs;
  int _misses = 0;
  int _epoch = 0;
  bool _pending = false;
  bool _seeking = false;

  void reset() {
    _readings.clear();
    _phase = SyncPhase.startup;
    _lastMs = null;
    _seekTargetMs = null;
    _seeking = _pending = false;
    _epoch++;
  }

  int startSeek() {
    _seeking = true;
    _pending = false;
    return ++_epoch;
  }

  void endSeek(
    int epoch, {
    required bool succeeded,
    required int targetMs,
    bool manual = true,
  }) {
    if (_epoch != epoch) return;
    _seeking = false;
    if (!succeeded) return;
    _seekTargetMs = targetMs;
    _misses = 0;
    _phase = manual ? SyncPhase.afterSeek : SyncPhase.otherSeek;
    _lastMs = null;
  }

  bool due(int positionMs) =>
      !_seeking &&
      !_pending &&
      positionMs > 0 &&
      (_lastMs == null || positionMs - _lastMs! >= 5000);

  Future<void> sample(
    int positionMs,
    int delayMs,
    Future<String?> Function() read,
  ) async {
    if (!due(positionMs)) return;
    // mpv can return seeking=no with the old time-pos. If a keyframe seek
    // misses the window entirely, resume continuous measurements without
    // labelling unrelated frames as the first post-seek sample.
    final target = _seekTargetMs;
    if (target != null && (positionMs - target).abs() > 1500) {
      if (++_misses >= 8) {
        _seekTargetMs = null;
        _phase = SyncPhase.continuous;
      }
      return;
    }
    final epoch = _epoch;
    _pending = true;
    double? value;
    try {
      final raw = await read();
      if (epoch != _epoch) return;
      if (raw == null) {
        // A native seek is still pending. Try on the next position update.
        _pending = false;
        return;
      }
      final seconds = double.tryParse(raw);
      if (seconds != null && (seconds * 1000).isFinite) value = seconds * 1000;
    } catch (_) {
      // A missing property carries no timing information. Do not invent zero.
    }
    if (epoch != _epoch) return;
    _pending = false;
    _seekTargetMs = null;
    _lastMs = positionMs;
    final list = _readings.putIfAbsent(_phase, () => []);
    list.add((positionMs: positionMs, diffMs: value, delayMs: delayMs));
    if (list.length > 8) list.removeAt(0);
    _phase = SyncPhase.continuous;
  }

  String describe() {
    final out = StringBuffer('mpv avsync · 引擎上报值，非实测声画延迟\n');
    for (final phase in SyncPhase.values) {
      final samples = _readings[phase] ?? const <_Reading>[];
      if (phase == SyncPhase.otherSeek && samples.isEmpty) continue;
      out.write('${phase.label} ');
      if (samples.isEmpty) out.write('暂无采样');
      out.writeln(
        samples
            .map((s) {
              final diff = s.diffMs?.toStringAsFixed(2);
              return '${(s.positionMs / 1000).toStringAsFixed(2)}s '
                  '${diff == null ? "引擎未报告" : "$diff ms"}（校准 ${s.delayMs} ms）';
            })
            .join('，'),
      );
    }
    return out.toString().trimRight();
  }
}

// Allow-list only. File names, stream titles, account objects, URLs, subtitle
// text, exceptions, and the raw player property map never enter this report.
class PlaybackDiagnostics extends ChangeNotifier {
  final sync = SyncSampler();
  final _events = <String>[];
  int? _count;
  SubtitleRef? _attempt;
  SubtitleStep? _step;
  int? _sid;
  SubtitleCodec _codec = SubtitleCodec.unknown;
  SubtitleOutput? _output;
  bool? _nativeVisible;
  bool _fontMissing = false;
  bool _setupFailed = false;
  SubtitleCodec get codec => _codec;
  bool get flutterFallback =>
      _output == SubtitleOutput.fallback &&
      _nativeVisible == false &&
      !_codec.bitmap &&
      _codec != SubtitleCodec.unknown;

  void rendering(
    SubtitleOutput output, {
    bool? nativeVisible,
    bool fontMissing = false,
    bool setupFailed = false,
  }) {
    if (_output == output &&
        _nativeVisible == nativeVisible &&
        _fontMissing == fontMissing &&
        _setupFailed == setupFailed) {
      return;
    }
    _output = output;
    _nativeVisible = nativeVisible;
    _fontMissing = fontMissing;
    _setupFailed = setupFailed;
    notifyListeners();
  }

  String get _route => switch (_output) {
    SubtitleOutput.native when _codec.bitmap => 'mpv 原生位图',
    SubtitleOutput.native when _codec == SubtitleCodec.unknown => 'mpv 原生',
    SubtitleOutput.native => 'mpv / libass',
    SubtitleOutput.direct => '直出 / Flutter 文字',
    SubtitleOutput.flutter => 'Flutter 文字',
    SubtitleOutput.fallback => 'Flutter 文字（字体回退）',
    null => '未核实',
  };

  String? get _renderIssue {
    if (_setupFailed) return '渲染配置失败';
    if (_output == SubtitleOutput.direct && _codec.bitmap) {
      return '直出不支持图片字幕，请在渲染器中选择 GPU';
    }
    if (_fontMissing && !_codec.bitmap) return '系统字幕字体未就绪';
    return null;
  }

  SubtitleRef? _selected;
  int? get sid => _sid;
  bool get failed =>
      _step == SubtitleStep.loadFailed ||
      _step == SubtitleStep.mountFailed ||
      _step == SubtitleStep.selectFailed;
  SubtitleRef? get selected => _selected;
  bool get busy =>
      _step == SubtitleStep.loading ||
      _step == SubtitleStep.mounting ||
      _step == SubtitleStep.selecting;

  void reset() {
    sync.reset();
    _events.clear();
    _count = null;
    _attempt = null;
    _step = null;
    _sid = null;
    _codec = SubtitleCodec.unknown;
    _selected = null;
    notifyListeners();
  }

  void tracks(int count) {
    if (_count == count) return;
    _count = count;
    notifyListeners();
  }

  void observe(
    int? id,
    SubtitleRef? ref, {
    SubtitleCodec codec = SubtitleCodec.unknown,
  }) {
    if (_sid == id && _selected == ref && _codec == codec) return;
    _codec = codec;
    _sid = id;
    _selected = ref;
    notifyListeners();
  }

  void record(
    SubtitleRef ref,
    SubtitleStep step, {
    int? sid,
    SubtitleCodec codec = SubtitleCodec.unknown,
  }) {
    _attempt = ref;
    _step = step;
    if (step == SubtitleStep.selected) {
      _selected = ref;
      _sid = sid!;
      _codec = codec;
    }
    if (!busy) {
      _events.add('${_label(ref)} ${step.label}${sid == null ? "" : " #$sid"}');
      if (_events.length > 8) _events.removeAt(0);
    }
    notifyListeners();
  }

  String _label(SubtitleRef ref) => ref.index == null
      ? ref.source.label
      : '${ref.source.label} [${ref.index}]';

  String get status {
    if (_step != null && _step != SubtitleStep.selected) {
      return '${_label(_attempt!)} · ${_step!.label}';
    }
    if (_selected != null) {
      return [
        _label(_selected!),
        '已选轨 #$_sid',
        _codec.label,
        _route,
        ?_renderIssue,
        '未确认出字',
      ].join(' · ');
    }
    if (_count == null) return '等待引擎报告字幕轨';
    return _count == 0 ? '视频内无字幕轨，可挂载外挂字幕' : '尚未确认选轨';
  }

  String report({
    required bool visible,
    required int delayMs,
    required int serverTracks,
  }) => [
    'Baka Emby 0.1.5 · 本次播放诊断',
    '字幕显示 ${visible ? "开" : "关"} · 引擎轨数 ${_count ?? "未报告"} · Emby 外挂候选 $serverTracks',
    status,
    if (_selected != null && (failed || busy))
      '引擎选轨 ${_label(_selected!)} #$_sid · 未确认出字',
    if (_selected == null || failed || busy)
      '格式 ${_codec.label} · 渲染 $_route${_renderIssue == null ? "" : " · $_renderIssue"}',
    if (_output == SubtitleOutput.native || _output == SubtitleOutput.fallback)
      'mpv 字幕开关 ${switch (_nativeVisible) {
        true => "开",
        false => "关",
        null => "未读到",
      }}',
    '已显示 ${visible ? "未核实（选轨与开关不能证明出字）" : "未核实（已请求关闭）"}',
    if (_events.isNotEmpty) '最近操作 ${_events.join(" → ")}',
    '当前手动校准 $delayMs ms',
    sync.describe(),
  ].join('\n');
}
