/// Accept common integer and NTSC fixed rates below the 48fps skip
/// threshold; preserve the exact rational rather than rounding frame times.
String? doubledRate(String? average, String? nominal) {
  double? rate(String? value) {
    final parts = value?.split('/');
    if (parts == null || parts.length != 2) return null;
    final n = int.tryParse(parts[0]);
    final d = int.tryParse(parts[1]);
    return n == null || d == null || n <= 0 || d <= 0 ? null : n / d;
  }

  final a = rate(average), n = rate(nominal);
  if (a == null ||
      n == null ||
      !a.isFinite ||
      !n.isFinite ||
      (a - n).abs() > .02 ||
      alreadySmooth(average))
    return null;
  for (var base = 12; base < 48; base++) {
    if ((n - base).abs() < .0001) return '${2 * base}/1';
    if ((n - base * 1000 / 1001).abs() < .0001)
      return '${2 * base * 1000}/1001';
  }
  return null;
}

/// Nonstandard rates require a separate frame-timestamp check, rather than
/// assuming equal reported average and nominal rates means CFR.
String? unusualFixedDoubledRate(String? average, String? nominal) {
  if (average == null || nominal == null || alreadySmooth(average)) return null;
  final parts = nominal.split('/');
  if (parts.length != 2) return null;
  final n = int.tryParse(parts[0]), d = int.tryParse(parts[1]);
  if (n == null ||
      d == null ||
      n <= 0 ||
      d <= 0 ||
      n / d < 12 ||
      n / d >= 47.952 ||
      !matchesRate(average, nominal))
    return null;
  final divisor = (2 * n).gcd(d);
  final rn = 2 * n ~/ divisor, rd = d ~/ divisor;
  if (rn > 96000 || rd > 1001) return null;
  return '$rn/$rd';
}

bool fixedTimeline(List<double> timestamps, String doubled) {
  final p = doubled.split('/');
  final interval = 2 * int.parse(p[1]) / int.parse(p[0]);
  if (timestamps.length < 3 || !timestamps.first.isFinite) return false;
  for (var i = 1; i < timestamps.length; i++) {
    if (!timestamps[i].isFinite ||
        timestamps[i] <= timestamps[i - 1] ||
        (timestamps[i] - timestamps.first - i * interval).abs() > .002) {
      return false;
    }
  }
  return true;
}

String frameFailureReason(String stage, String report) {
  final detail = report.toLowerCase();
  final reason = detail.contains('no space left') || detail.contains('enospc')
      ? '存储空间不足'
      : detail.contains('permission denied')
      ? '文件访问被拒绝'
      : detail.contains('non-monoton') || detail.contains('invalid dts')
      ? '时间戳不连续'
      : detail.contains('invalid data') ||
            detail.contains('error while decoding') ||
            detail.contains('corrupt')
      ? '解码错误或缓存数据损坏'
      : detail.contains('could not write header') ||
            detail.contains('not supported in container')
      ? '封装或轨道格式不兼容'
      : detail.contains('error initializing') ||
            detail.contains('error opening encoder')
      ? '编码器初始化失败'
      : '处理失败（详见诊断阶段）';
  return '$stage：$reason';
}

String frameRateText(String? value) {
  final parts = value?.split('/');
  if (parts == null || parts.length != 2) return '未知';
  final n = int.tryParse(parts[0]), d = int.tryParse(parts[1]);
  if (n == null || d == null || n <= 0 || d <= 0) return '未知';
  return (n / d).toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '');
}

bool alreadySmooth(String? value) {
  final parts = value?.split('/');
  if (parts == null || parts.length != 2) return false;
  final n = int.tryParse(parts[0]), d = int.tryParse(parts[1]);
  return n != null && d != null && n > 0 && d > 0 && n * 1001 >= d * 48000;
}

bool matchesRate(String? actual, String target) {
  final a = actual?.split('/');
  final t = target.split('/');
  if (a == null || a.length != 2 || t.length != 2) return false;
  final an = double.tryParse(a[0]), ad = double.tryParse(a[1]);
  final tn = double.tryParse(t[0]), td = double.tryParse(t[1]);
  if (an == null ||
      ad == null ||
      tn == null ||
      td == null ||
      ad <= 0 ||
      td <= 0) {
    return false;
  }
  return (an / ad - tn / td).abs() < 0.01;
}

enum FrameMode { fast, quality, hardware, anvil, anvilCompatible, npu }

class HardwareEncoder {
  const HardwareEncoder(this.name, this.pixelFormat, this.bitrate);
  final String name;
  final String pixelFormat;
  final int bitrate;

  List<String> get arguments => [
    '-c:v:0',
    'h264_mediacodec',
    '-codec_name',
    name,
    '-pix_fmt',
    pixelFormat,
    '-b:v:0',
    '$bitrate',
    '-bitrate_mode',
    'vbr',
    '-bf:v:0',
    '0',
  ];
}

String motionFilter(FrameMode mode, String fps, double duration) {
  final motion = mode == FrameMode.quality
      ? 'mc_mode=aobmc:me_mode=bidir:me=epzs:mb_size=16:search_param=32'
      : 'mc_mode=obmc:me_mode=bilat:me=epzs:mb_size=16:search_param=16';
  return 'tpad=stop_mode=clone:stop_duration=0.15,'
      'minterpolate=fps=$fps:mi_mode=mci:$motion,trim=duration=$duration';
}

List<String> interpolate(
  String input,
  String output,
  double duration,
  String fps, {
  FrameMode mode = FrameMode.quality,
  HardwareEncoder? hardware,
}) => [
  '-nostdin',
  '-xerror',
  '-n',
  '-protocol_whitelist',
  'file',
  '-i',
  input,
  '-map',
  '0',
  '-map_metadata',
  '0',
  '-map_chapters',
  '0',
  '-c',
  'copy',
  if (hardware != null)
    ...hardware.arguments
  else ...[
    '-c:v:0',
    'libx264',
    '-preset',
    'veryfast',
    '-crf',
    '17',
  ],
  '-filter:v:0',
  motionFilter(mode, fps, duration),
  '-fps_mode',
  'passthrough',
  '-f',
  'matroska',
  output,
];

// A truncated Matroska file can exit with status 0 even under -xerror.
bool completeDecode(String report, double seconds) {
  final times = RegExp(
    r'^out_time_us=(\d+)$',
    multiLine: true,
  ).allMatches(report);
  if (times.isEmpty || !report.trimRight().endsWith('progress=end')) {
    return false;
  }
  final end = int.parse(times.last.group(1)!);
  return end > 0 && end / 1000000 + 0.08 >= seconds;
}

// Vulkan-only shaders are geometry-dependent, not fixed to the NPU tensor.
// Reject geometries whose chroma/flow/padded uint32 buffers would be unaligned.
bool anvilGeometry(int w, int h) =>
    w >= 320 && w <= 1920 && h >= 180 && h <= 1080 && w % 4 == 0 && h % 4 == 0;

bool _unknownColor(dynamic v) =>
    const {null, 'unknown', 'unspecified'}.contains(v);
bool _isHD(Map v) =>
    (v['width'] as int? ?? 0) >= 1280 || (v['height'] as int? ?? 0) >= 720;

// The compressed video starts at zero. Restore the source video's offset
// relative to its container before muxing the original audio and subtitles.
double? anvilVideoOffset(Map v, Map format) {
  final start = double.tryParse('${format['start_time']}');
  final first = double.tryParse('${v['start_time']}');
  if (start == null || first == null || !start.isFinite || !first.isFinite) {
    return null;
  }
  final delta = first - start;
  if (delta < -.002 || delta > .05) return null;
  return delta < 0 ? 0 : delta;
}

String? anvilCommonProblem(Map v, Map format) {
  double? time(Map data, String key) => double.tryParse('${data[key]}');
  final duration = time(format, 'duration');
  if (duration == null || !duration.isFinite || duration <= 0) return '片长无效';
  if (anvilVideoOffset(v, format) == null) return '视频起始时间与容器偏差超过安全范围（50ms）';
  final w = v['width'], h = v['height'];
  if (w is! int || h is! int || !anvilGeometry(w, h))
    return '分辨率 ${w}×${h} 暂不支持 GPU（需 320×180 至 1920×1080，宽高为 4 的倍数）';
  if (v['pix_fmt'] != 'yuv420p') return '不是 8 位 YUV420 视频';
  if (!const {null, 'unknown', 'progressive'}.contains(v['field_order']))
    return '隔行视频暂不支持 GPU';
  if (!const {null, '1:1', 'N/A'}.contains(v['sample_aspect_ratio']))
    return '非方形像素暂不支持 GPU';
  if (!(v['side_data_list'] as List? ?? []).every(
    (side) => side['rotation'] == null || side['rotation'] == 0,
  ))
    return '旋转视频暂不支持 GPU';
  if (const {'smpte2084', 'arib-std-b67'}.contains(v['color_transfer']) ||
      const {'bt2020', 'smpte431', 'smpte432'}.contains(v['color_primaries']) ||
      const {'bt2020nc', 'bt2020c', 'ictcp'}.contains(v['color_space']))
    return 'HDR 或宽色域暂不支持 GPU';
  if (doubledRate(
        v['avg_frame_rate'] as String?,
        v['r_frame_rate'] as String?,
      ) ==
      null)
    return '非支持的固定帧率';
  return null;
}

String? anvilSourceProblem(Map v, Map format) {
  final common = anvilCommonProblem(v, format);
  if (common != null) return common;
  if (anvilVideoOffset(v, format)! > .002) return '视频存在起始偏移，需 GPU 兼容模式';
  if (v['codec_name'] != 'h264')
    return '片源编码 ${v['codec_name']}；GPU 直补要求 H.264';
  if (v['has_b_frames'] != 0) return '有 B 帧或无法确认无 B 帧，需 GPU 兼容模式';
  if (const {'pc', 'jpeg'}.contains(v['color_range']))
    return '全色域范围，需 GPU 兼容模式';
  if (v['color_space'] != 'bt709' &&
      !(_unknownColor(v['color_space']) && _isHD(v)))
    return '非 BT.709 色彩矩阵，需 GPU 兼容模式';
  return null;
}

bool anvilCandidate(Map video, Map format) =>
    anvilSourceProblem(video, format) == null;

// This optional prepass is a real, high-quality video transcode: no original
// overwrite, no frame interpolation or frame-rate conversion here. Copy
// original audio/subtitles only into the verified final file.
List<String> anvilPrepare(String input, String output, Map v, int maxRate) {
  final matrix = switch (v['color_space']) {
    'bt709' => 'bt709',
    'bt470bg' || 'smpte170m' => 'bt601',
    'smpte240m' => 'smpte240m',
    'fcc' => 'fcc',
    _ => _isHD(v) ? 'bt709' : 'bt601',
  };
  final range = const {'pc', 'jpeg'}.contains(v['color_range']) ? 'pc' : 'tv';
  return [
    '-nostdin',
    '-xerror',
    '-n',
    '-protocol_whitelist',
    'file',
    '-i',
    input,
    '-map',
    '0:v:0',
    '-an',
    '-sn',
    '-dn',
    '-map_metadata',
    '-1',
    '-vf',
    'scale=iw:ih:in_color_matrix=$matrix:out_color_matrix=bt709:in_range=$range:out_range=tv,setsar=1,setpts=PTS-STARTPTS',
    '-c:v',
    'libx264',
    '-preset',
    'veryfast',
    '-crf',
    '13',
    '-maxrate',
    '$maxRate',
    '-bufsize',
    '${maxRate * 2}',
    '-x264-params',
    'ref=1:bframes=0',
    '-bf',
    '0',
    '-pix_fmt',
    'yuv420p',
    '-colorspace',
    'bt709',
    '-color_range',
    'tv',
    '-color_primaries',
    'bt709',
    '-color_trc',
    'bt709',
    '-fps_mode',
    'passthrough',
    '-f',
    'matroska',
    output,
  ];
}

// Only compressed video and the remuxed result coexist. Leave room for VBR
// fluctuations and copied tracks. The publication step has its own free-space check.
int anvilSpace(int sourceBytes, double seconds, int bitrate) =>
    sourceBytes + (seconds * bitrate / 8 * 2.5).ceil();

int anvilBitrate(
  String fps,
  int sourceBitrate, {
  int width = 1920,
  int height = 1080,
}) {
  final parts = fps.split('/');
  final rate = int.parse(parts.first) / int.parse(parts.last);
  final desired = (width * height * rate * .16).round();
  return (desired > sourceBitrate ? desired : sourceBitrate).clamp(
    3000000,
    50000000,
  );
}

// N source frames provide N-1 real intervals. No cloned final frame.
bool validAnvilOutput(int frames, int encoded, String fps, double duration) {
  final parts = fps.split('/');
  final target = int.parse(parts.first) / int.parse(parts.last);
  return frames >= 2 &&
      encoded == 2 * frames - 1 &&
      (frames * 2 / target - duration).abs() <= .05;
}

List<String> anvilMux(
  String source,
  String compressed,
  String output,
  List tracks, {
  double videoOffset = 0,
}) => [
  '-nostdin',
  '-xerror',
  '-n',
  '-protocol_whitelist',
  'file',
  '-i',
  source,
  if (videoOffset > .0005) ...['-itsoffset', videoOffset.toStringAsFixed(6)],
  '-protocol_whitelist',
  'file',
  '-i',
  compressed,
  for (final track in tracks) ...[
    '-map',
    track['codec_type'] == 'video' ? '1:v:0' : '0:${track['index']}',
  ],
  '-map_metadata',
  '0',
  // Mapping video metadata disables FFmpeg's automatic stream metadata
  // copy for every track. Restore each source stream by its output position.
  for (final (i, track) in tracks.indexed) ...[
    '-map_metadata:s:$i',
    '0:s:${track['index']}',
    // Keep forced/commentary/etc. on copied streams, including when none
    // of the original tracks of that type was marked as the default.
    '-disposition:$i',
    track['disposition']?['default'] == 1 ? '+default' : '-default',
  ],
  '-map_chapters',
  '0',
  '-c',
  'copy',
  '-f',
  'matroska',
  output,
];

// Scan recommendations are candidates, not a claim that native inference
// succeeded. Export still performs all validation and records the real backend.
class FrameScanResult {
  const FrameScanResult(this.mode, this.reason);
  final FrameMode? mode;
  final String reason;
  bool get supported => mode != null;
  String get label => switch (mode) {
    FrameMode.npu => 'NPU + GPU 候选',
    FrameMode.anvil => 'GPU 直补候选',
    FrameMode.anvilCompatible => 'GPU 兼容候选',
    FrameMode.fast => 'CPU 快速',
    _ => '不可补帧',
  };
}

FrameScanResult scanFrameSource(
  Map v,
  Map format, {
  required bool gpu,
  required bool npu,
}) {
  final avg = v['avg_frame_rate'] as String?;
  final nominal = v['r_frame_rate'] as String?;
  if (alreadySmooth(avg)) {
    return const FrameScanResult(null, '原片已达到高帧率');
  }
  final regular = doubledRate(avg, nominal);
  final unusual = unusualFixedDoubledRate(avg, nominal);
  if (regular == null && unusual == null) {
    return const FrameScanResult(null, '帧率不支持或为变帧率');
  }
  final duration = double.tryParse('${format['duration']}');
  if (duration == null ||
      !duration.isFinite ||
      duration <= 0 ||
      v['pix_fmt'] != 'yuv420p' ||
      const {'smpte2084', 'arib-std-b67'}.contains(v['color_transfer']) ||
      !const {'progressive', 'unknown', null}.contains(v['field_order'])) {
    return const FrameScanResult(null, '片长或逐行 SDR 格式不支持');
  }
  if (regular == null) {
    return const FrameScanResult(FrameMode.fast, '非常规固定帧率候选，补帧前核对时间戳');
  }
  if (!gpu) {
    return const FrameScanResult(FrameMode.fast, '设备 GPU 环境不可用');
  }
  final common = anvilCommonProblem(v, format);
  final bitrate = int.tryParse('${v['bit_rate']}') ?? 0;
  if (common != null || bitrate > 50000000) {
    return FrameScanResult(FrameMode.fast, common ?? '码率超过硬件范围');
  }
  final direct = anvilSourceProblem(v, format);
  if (direct != null &&
      !const {
        null,
        'unknown',
        'unspecified',
        'bt709',
        'bt470bg',
        'smpte170m',
        'smpte240m',
        'fcc',
      }.contains(v['color_space'])) {
    return const FrameScanResult(FrameMode.fast, '色彩矩阵不适合 GPU 兼容转换');
  }
  if (npu && v['width'] == 1920 && v['height'] == 1080) {
    return FrameScanResult(FrameMode.npu, direct ?? '1080p 模型匹配');
  }
  return FrameScanResult(
    direct == null ? FrameMode.anvil : FrameMode.anvilCompatible,
    direct ?? '片源符合 GPU 直接补帧条件',
  );
}
