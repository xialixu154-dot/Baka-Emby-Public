import 'dart:io';

import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'package:baka/instance.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/network_buffer_policy.dart';

const String mediacodecEmbedRenderer = 'mediacodec_embed';

Map<String, String> buildPlayerProperties({
  String videoRenderer = 'gpu',
  bool? android,
}) => {
  'volume-max': '100',
  'hwdec-codecs': 'all',
  'cache': 'auto',
  'network-timeout': '30',
  'tls-verify': 'no',
  'user-agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36',
  if (android ?? Platform.isAndroid) ...{
    'cscale': 'bilinear',
    'deband': 'no',
    'interpolation': 'no',
    // Flutter's Android texture is an SDR surface. Use source metadata and
    // libplacebo reshaping, not a forced source color-matrix override.
    if (videoRenderer == dolbyCompatibleRenderer) ...{
      'target-prim': 'bt.709',
      'target-trc': 'srgb',
      'target-colorspace-hint': 'no',
      'tone-mapping': 'auto',
      'gamut-mapping-mode': 'auto',
    },
  } else
    ...buildRendererSwitchProperties(renderer: videoRenderer, android: false),
};

const localDemuxerLavfOptions =
    'seg_max_retry=5,strict=experimental,allowed_extensions=ALL,'
    'protocol_whitelist=[file,http,https,tcp,udp,tls,data,crypto,ftp,rtp,rtsp,rtmp,srt]';

const networkDemuxerLavfOptions =
    'reconnect=1,multiple_requests=1,retry_open=3,hls_wrap=0,hls_allow_cache=1,'
    'fflags=+igndts+ignidx,tls_verify=0';

const directWebDavDemuxerOptions =
    'reconnect=1,reconnect_on_network_error=1,reconnect_on_http_error=5xx,'
    'reconnect_delay_max=8,multiple_requests=1';

Map<String, String> buildMediaProperties(
  String? uri, {
  required bool lowMemoryMode,
  bool directWebDav = false,
}) {
  final scheme = uri == null ? null : Uri.tryParse(uri)?.scheme;
  final network = scheme == 'http' || scheme == 'https';
  return {
    'cache-secs': lowMemoryMode ? '5' : (network ? '24' : '12'),
    'demuxer-max-bytes': lowMemoryMode
        ? '8388608'
        : (network ? '67108864' : '16777216'),
    'demuxer-max-back-bytes': lowMemoryMode
        ? '2097152'
        : (network ? '16777216' : '4194304'),
    'demuxer-hysteresis-secs': lowMemoryMode ? '2' : '3',
    'demuxer-lavf-o': directWebDav
        ? directWebDavDemuxerOptions
        : network
        ? networkDemuxerLavfOptions
        : localDemuxerLavfOptions,
    if (directWebDav)
      ...adaptiveNetworkBuffer(
        lowMemoryMode: lowMemoryMode,
        bitrate: null,
        cacheBytesPerSecond: null,
      ),
  };
}

String effectiveHwdec(String hwdecMode, String videoRenderer, {bool? android}) {
  final isAndroid = android ?? Platform.isAndroid;
  if (!isAndroid) return hwdecMode;
  // The matching route must expose frames to libplacebo, not a direct RGB
  // MediaCodec surface. Hardware copy stays available, independent of color.
  if (videoRenderer == dolbyCompatibleRenderer &&
      (hwdecMode == 'auto' || hwdecMode == 'auto-safe')) {
    return 'mediacodec-copy,auto-copy';
  }
  if (videoRenderer == mediacodecEmbedRenderer) return 'mediacodec';
  return hwdecMode == 'auto' ? 'auto-safe' : hwdecMode;
}

VideoControllerConfiguration videoControllerConfiguration(
  String renderer, {
  String hwdecMode = 'auto',
  bool? android,
}) {
  final isAndroid = android ?? Platform.isAndroid;
  return VideoControllerConfiguration(
    hwdec: effectiveHwdec(hwdecMode, renderer, android: isAndroid),
    // media_kit attaches vo after the Android Surface is ready.
    vo: switch (renderer) {
      dolbyCompatibleRenderer when isAndroid => 'gpu-next',
      'gpu-next' when isAndroid => 'gpu-next,gpu',
      mediacodecEmbedRenderer when isAndroid => mediacodecEmbedRenderer,
      _ => null,
    },
  );
}

bool isFatalPlaybackError(String error) {
  final message = error.toLowerCase();
  return message.contains('could not open codec') ||
      message.contains('failed to open codec');
}

// Android changes renderer by rebuilding the surface. Desktop switches only
// update scaling, keeping the active decoder and enhancement filters.
Map<String, String> buildRendererSwitchProperties({
  required String renderer,
  bool? android,
}) {
  if (android ?? Platform.isAndroid) return const {};

  if (renderer == 'gpu-next') {
    return const <String, String>{
      'scale': 'ewa_lanczossharp',
      'cscale': 'ewa_lanczossharp',
      'dscale': 'mitchell',
      'correct-downscaling': 'yes',
      'linear-downscaling': 'yes',
      'sigmoid-upscaling': 'yes',
    };
  }
  return const <String, String>{
    'scale': 'bilinear',
    'cscale': 'bilinear',
    'dscale': 'bilinear',
    'correct-downscaling': 'no',
    'linear-downscaling': 'no',
    'sigmoid-upscaling': 'no',
  };
}

String sanitizePlaybackError(Object error) {
  var message = error.toString();
  message = message.replaceAllMapped(
    RegExp(r'(https?:\/\/)([^\/\s?#@]+@)', caseSensitive: false),
    (match) => match.group(1)!,
  );
  message = message.replaceAll(
    RegExp(r'Authorization:\s*Basic\s+[A-Za-z0-9+/=]+', caseSensitive: false),
    'Authorization: Basic ***',
  );
  message = message.replaceAllMapped(
    RegExp(
      r'([?&](?:password|passwd|token|access_token|auth|authorization)=)[^&\s]+',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}***',
  );
  message = message.replaceAll(
    RegExp(r'[A-Za-z]:\\Users\\[^\\]+', caseSensitive: false),
    r'C:\Users\***',
  );
  message = message.replaceAll(
    RegExp(r'/(?:Users|home)/[^/]+', caseSensitive: false),
    '/Users/***',
  );
  // Never include a media URI (including the private loopback proxy token)
  // in user-visible playback errors or logs.
  message = message.replaceAll(
    RegExp(r'https?://[^\s"<>]+', caseSensitive: false),
    '[媒体地址已隐藏]',
  );
  return message;
}

const _technicalPropertyNames = <String>[
  'current-vo',
  'hwdec-current',
  'video-codec-name',
  'estimated-vf-fps',
  'video-bitrate',
  'audio-codec-name',
  'audio-bitrate',
  'avsync',
  'frame-drop-count',
  'vo-delayed-frame-count',
  'current-tracks/video/dolby-vision-profile',
  'video-params/colorlevels',
  'video-dec-params/colormatrix',
  'video-dec-params/gamma',
  'video-params/colormatrix',
  'video-params/primaries',
  'video-params/gamma',
  'video-out-params/primaries',
  'video-out-params/gamma',
  'target-prim',
  'target-trc',
];

Future<Map<String, String>> readNativePlaybackProperties(
  Player player, {
  Iterable<String> names = _technicalPropertyNames,
}) async {
  final platform = player.platform;
  if (platform is! NativePlayer) return const <String, String>{};

  final result = <String, String>{};
  for (final name in names) {
    try {
      final value = await platform.getProperty(name);
      if (value.isNotEmpty) result[name] = value;
    } catch (_) {
      // Missing optional metadata must not hide the real VO/decoder.
    }
  }
  return result;
}

String anime4kShaderPath(VideoEnhancementMode mode) {
  const restoreM = 'Anime4K_Restore_CNN_M.glsl';
  const restoreSoftM = 'Anime4K_Restore_CNN_Soft_M.glsl';
  const upscaleS = 'Anime4K_Upscale_CNN_x2_S.glsl';
  const upscaleM = 'Anime4K_Upscale_CNN_x2_M.glsl';
  const upscaleVL = 'Anime4K_Upscale_CNN_x2_VL.glsl';
  const downscale = [
    'Anime4K_AutoDownscalePre_x2.glsl',
    'Anime4K_AutoDownscalePre_x4.glsl',
  ];
  final mobile = Platform.isAndroid || Platform.isIOS || Instances.isTV;
  final passes = switch ((mode, mobile)) {
    (VideoEnhancementMode.off, _) => const <String>[],
    (VideoEnhancementMode.low, true) => const [restoreM, upscaleS],
    (VideoEnhancementMode.low, false) => const [
      restoreSoftM,
      upscaleM,
      ...downscale,
      upscaleS,
    ],
    (VideoEnhancementMode.medium, true) => const [restoreM, upscaleM],
    (VideoEnhancementMode.medium, false) || (VideoEnhancementMode.high, true) =>
      const [restoreM, upscaleM, ...downscale, upscaleS],
    (VideoEnhancementMode.high, false) => const [
      'Anime4K_Restore_CNN_Soft_VL.glsl',
      upscaleVL,
      ...downscale,
      upscaleM,
    ],
    (VideoEnhancementMode.ultra, true) => const [
      restoreM,
      upscaleM,
      ...downscale,
      restoreSoftM,
      upscaleS,
    ],
    (VideoEnhancementMode.ultra, false) => const [
      'Anime4K_Restore_CNN_VL.glsl',
      upscaleVL,
      restoreM,
      ...downscale,
      upscaleM,
    ],
  };
  if (passes.isEmpty) return '';
  final files = [
    'Anime4K_Clamp_Highlights.glsl',
    'AniBaka_Clear_v1.glsl',
    ...passes,
  ];
  return files
      .map((name) => Media.normalizeURI('asset:///assets/anime4k/$name'))
      .join(Platform.isWindows ? ';' : ':');
}
