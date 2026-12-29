enum ColorPlaybackMode {
  automatic('自动识别'),
  original('原色输出'),
  compatible('色彩兼容（SDR）');

  const ColorPlaybackMode(this.label);
  final String label;
}

enum VideoColorKind { unknown, sdr, hdrPq, hdrHlg, dolbyVision }

/// Values originate from the native demuxer/decoder, not file names.
typedef VideoColorSignal = ({
  VideoColorKind kind,
  int? dolbyVisionProfile,
  bool fullRangeDolbyVision,
  String? primaries,
  String? transfer,
});

const VideoColorSignal unknownVideoColorSignal = (
  kind: VideoColorKind.unknown,
  dolbyVisionProfile: null,
  fullRangeDolbyVision: false,
  primaries: null,
  transfer: null,
);

const colorProbeProperties = <String>[
  'current-tracks/video/dolby-vision-profile',
  'video-dec-params/colormatrix',
  'video-dec-params/colorlevels',
  'video-dec-params/primaries',
  'video-dec-params/gamma',
  'video-params/colormatrix',
  'video-params/colorlevels',
  'video-params/primaries',
  'video-params/gamma',
  'current-vo',
  'hwdec-current',
  'target-prim',
  'target-trc',
  'seekable',
  'partially-seekable',
  'cache-speed',
  'video-bitrate',
  'audio-bitrate',
];

String? _known(String? value, Set<String> accepted) {
  final s = value?.trim().toLowerCase();
  return accepted.contains(s) ? s : null;
}

VideoColorSignal detectVideoColor(Map<String, String> values) {
  String? get(String name) {
    final first = values['video-dec-params/$name'];
    return first == null ||
            const {'', 'auto', 'unknown', 'unavailable'}.contains(first)
        ? values['video-params/$name']
        : first;
  }

  final profile = int.tryParse(
    values['current-tracks/video/dolby-vision-profile'] ?? '',
  );
  final profileKnown = profile != null && profile > 0 && profile < 128;
  final matrix =
      values['video-dec-params/colormatrix'] == 'dolbyvision' ||
          values['video-params/colormatrix'] == 'dolbyvision'
      ? 'dolbyvision'
      : get('colormatrix');
  final fullRange = get('colorlevels') == 'full';
  final primaries = _known(get('primaries'), {
    'bt.601-525',
    'bt.601-625',
    'bt.709',
    'bt.2020',
    'dci-p3',
    'display-p3',
    'apple',
    'adobe',
    'prophoto',
    'v-gamut',
  });
  final transfer = _known(get('gamma'), {
    'pq',
    'hlg',
    'srgb',
    'bt.1886',
    'linear',
    'gamma2.2',
    'gamma2.4',
    'gamma2.6',
    'gamma1.8',
    'st428',
  });
  final kind = profileKnown || matrix == 'dolbyvision'
      ? VideoColorKind.dolbyVision
      : transfer == 'pq'
      ? VideoColorKind.hdrPq
      : transfer == 'hlg'
      ? VideoColorKind.hdrHlg
      : transfer == null
      ? VideoColorKind.unknown
      : VideoColorKind.sdr;
  return (
    kind: kind,
    dolbyVisionProfile: profileKnown ? profile : null,
    fullRangeDolbyVision: matrix == 'dolbyvision' && fullRange,
    primaries: primaries,
    transfer: transfer,
  );
}

/// Profile 5 has no HDR10-compatible base layer. With older mpv builds where
/// the track profile property is absent, Dolby Vision + full range is a risk
/// indicator, not proof of the profile number.
bool requiresDolbyCompatibility(VideoColorSignal signal) =>
    signal.kind == VideoColorKind.dolbyVision &&
    (signal.dolbyVisionProfile == 5 ||
        (signal.dolbyVisionProfile == null && signal.fullRangeDolbyVision));

String describeVideoColor(VideoColorSignal signal) => switch (signal.kind) {
  VideoColorKind.unknown => '片源色彩：尚未报告',
  VideoColorKind.sdr => 'SDR · ' + (signal.primaries ?? '原色域'),
  VideoColorKind.hdrPq => 'HDR PQ（HDR10 / HDR10+ 未细分）',
  VideoColorKind.hdrHlg => 'HDR HLG',
  VideoColorKind.dolbyVision =>
    signal.dolbyVisionProfile != null
        ? 'Dolby Vision · Profile ' + signal.dolbyVisionProfile.toString()
        : signal.fullRangeDolbyVision
        ? 'Dolby Vision · 全范围（可能为 Profile 5）'
        : 'Dolby Vision · Profile 未报告',
};

bool shouldUseCompatibleColor(
  VideoColorSignal signal,
  ColorPlaybackMode mode,
) => switch (mode) {
  ColorPlaybackMode.automatic => requiresDolbyCompatibility(signal),
  ColorPlaybackMode.original => false,
  ColorPlaybackMode.compatible => true,
};

typedef PlaybackColorStatus = ({
  VideoColorSignal signal,
  ColorPlaybackMode mode,
  bool compatibleOutput,
  String? renderer,
  String? decoder,
  String requestedDecoder,
  String? targetPrimaries,
  String? targetTransfer,
  String? issue,
});

const PlaybackColorStatus initialPlaybackColorStatus = (
  signal: unknownVideoColorSignal,
  mode: ColorPlaybackMode.automatic,
  compatibleOutput: false,
  renderer: null,
  decoder: null,
  requestedDecoder: 'auto',
  targetPrimaries: null,
  targetTransfer: null,
  issue: null,
);

/// Source controls accept only a known label, never an arbitrary native value
/// (or raw media path) and don't claim that decoder metadata proves pixels.
PlaybackColorStatus readColorStatus({
  required VideoColorSignal signal,
  required ColorPlaybackMode mode,
  required bool compatible,
  required Map<String, String> values,
  required String requestedDecoder,
  String? issue,
}) {
  final renderer = _known(values['current-vo'], {
    'gpu-next',
    'gpu',
    'libmpv',
    'mediacodec_embed',
    'null',
  });
  final decoder = _known(values['hwdec-current'], {
    'no',
    'mediacodec',
    'mediacodec-copy',
    'auto-safe',
    'auto-copy',
    'auto',
    'd3d11va',
    'd3d11va-copy',
    'videotoolbox',
    'videotoolbox-copy',
    'vaapi',
    'vaapi-copy',
    'nvdec',
    'nvdec-copy',
    '',
  });
  final targetPrimaries = _known(values['target-prim'], {'bt.709', 'bt.2020'});
  final targetTransfer = _known(values['target-trc'], {'srgb', 'pq', 'hlg'});
  return (
    signal: signal,
    mode: mode,
    compatibleOutput: compatible,
    renderer: renderer,
    decoder: decoder?.isEmpty == true ? null : decoder,
    requestedDecoder: requestedDecoder,
    targetPrimaries: targetPrimaries,
    targetTransfer: targetTransfer,
    issue:
        issue ??
        (compatible && renderer != null && renderer != 'gpu-next'
            ? 'GPU-next 未确认，色彩兼容输出不可核实'
            : compatible &&
                  (targetPrimaries != 'bt.709' || targetTransfer != 'srgb')
            ? '色调映射目标未核实'
            : null),
  );
}
