import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:baka/core/app_logger.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:baka/models/download_task.dart';

import 'recipe.dart';
import 'local_hls.dart';

Future<Map> probe(String path, {bool countFrames = false}) async {
  final s = await FFprobeKit.executeWithArguments([
    '-v',
    'error',
    '-protocol_whitelist',
    'file',
    '-f',
    await container(path),
    if (countFrames) '-count_frames',
    '-show_format',
    '-show_streams',
    '-of',
    'json',
    path,
  ]);
  if (!ReturnCode.isSuccess(await s.getReturnCode())) throw '视频无法读取';
  return jsonDecode((await s.getOutput())!);
}

Future<String> container(String path) async {
  final f = File(path);
  final length = await f.length();
  final bytes = await f
      .openRead(0, length < 377 ? length : 377)
      .expand((x) => x)
      .toList();
  if (bytes.length >= 8 &&
      ascii.decode(bytes.sublist(4, 8), allowInvalid: true) == 'ftyp') {
    return 'mov';
  }
  if (bytes.take(4).join(',') == '26,69,223,163') return 'matroska';
  if (bytes.length >= 377 &&
      bytes[0] == 0x47 &&
      bytes[188] == 0x47 &&
      bytes[376] == 0x47) {
    return 'mpegts';
  }
  throw '需先缓存为完整 MP4、MKV 或 TS 文件';
}

enum FrameExportResult { created, alreadyHigh }

class Job {
  static const channel = MethodChannel('baka/platform');
  Job({
    this.mode = FrameMode.quality,
    this.inspect = probe,
    this.tempDirectory = getTemporaryDirectory,
  });
  final Future<Map> Function(String, {bool countFrames}) inspect;
  final Future<Directory> Function() tempDirectory;
  final FrameMode mode;
  bool stopped = false;
  String? completedBackend;
  String? fallbackReason;
  int? session;
  void cancel() {
    stopped = true;
    unawaited(channel.invokeMethod<void>('cancel48'));
    stopEncoding();
  }

  void stopEncoding() {
    stopped = true;
    final id = session;
    if (id != null) unawaited(FFmpegKit.cancel(id));
  }

  void check() {
    if (stopped) throw '已取消';
  }

  Future<void> encode(
    List<String> args,
    void Function(int) progress, {
    String stage = '视频编码',
  }) async {
    check();
    final done = Completer<bool>();
    final s = await FFmpegKit.executeWithArgumentsAsync(
      args,
      (result) async {
        done.complete(ReturnCode.isSuccess(await result.getReturnCode()));
      },
      null,
      (stats) => progress(stats.getTime()),
    );
    session = s.getSessionId();
    if (stopped) stopEncoding();
    final ok = await done.future;
    session = null;
    check();
    if (!ok) {
      final message = frameFailureReason(stage, await s.getOutput() ?? '');
      Log.w(
        'FrameExport',
        '$message · FFmpeg session=${s.getSessionId()} · return=${await s.getReturnCode()}',
      );
      throw message;
    }
  }

  Future<void> verify(String path, Map info) async {
    final length = double.tryParse(info['format']['duration'] ?? '');
    if (length == null || !length.isFinite || length <= 0) throw '片长无效';
    final dir = await (await tempDirectory()).createTemp('baka-check-');
    final progress = File('${dir.path}/decode.txt');
    try {
      await encode(
        [
          '-progress',
          progress.path,
          '-nostdin',
          '-xerror',
          '-err_detect',
          'explode',
          '-protocol_whitelist',
          'file',
          '-f',
          await container(path),
          '-i',
          path,
          '-map',
          '0:v:0',
          '-map',
          '0:a?',
          '-f',
          'null',
          '-',
        ],
        (_) {},
        stage: '完整性解码检查',
      );
      if (!completeDecode(await progress.readAsString(), length)) {
        throw '解码未达到片尾，文件可能损坏';
      }
    } finally {
      await dir.delete(recursive: true);
    }
  }

  Future<FrameScanResult> scan(
    DownloadTask task, {
    required bool gpu,
    required bool npu,
  }) async {
    final cached = task.filePath;
    if (task.status != DownloadStatus.completed || cached == null) {
      throw '需要已完成的本地视频';
    }
    Future<FrameScanResult> inspectLocal(String path) async {
      final info = await inspect(path);
      check();
      final v = (info['streams'] as List).singleWhere(
        (t) => t['codec_type'] == 'video',
      ) as Map;
      final result = scanFrameSource(
        v,
        info['format'] as Map,
        gpu: gpu,
        npu: npu,
      );
      Log.i(
        'FrameExport',
        '扫描 size=${v['width']}x${v['height']} fps=${v['avg_frame_rate']} recommend=${result.label} reason=${result.reason}',
      );
      return result;
    }

    if (task.kind == DownloadTaskKind.hls &&
        cached.toLowerCase().endsWith('.m3u8')) {
      final dir = await (await tempDirectory()).createTemp('baka-scan-');
      try {
        final size = task.progress.value.total;
        if (size <= 0) throw '缓存文件大小无效';
        await channel.invokeMethod('space48', size * 4);
        final duration = await stageLocalHls(File(cached), dir, check);
        final source = '${dir.path}/source.mkv';
        await encode(
          localHlsRemux('${dir.path}/index.m3u8', source),
          (_) {},
          stage: '扫描分片合并',
        );
        final info = await inspect(source);
        final actual = double.tryParse('${info['format']['duration']}');
        if (actual == null ||
            !actual.isFinite ||
            (actual - duration).abs() > 0.75)
          throw '缓存合并片长不符';
        return await inspectLocal(source);
      } finally {
        await dir.delete(recursive: true);
      }
    }
    final size = await File(cached).length();
    if (size <= 0 || size != task.progress.value.total) throw '文件不完整';
    return inspectLocal(cached);
  }

  Future<FrameExportResult> export(
    DownloadTask task,
    void Function(String) update,
  ) async {
    if (!Platform.isAndroid ||
        task.status != DownloadStatus.completed ||
        task.filePath == null) {
      throw '需要已完成的 Android 本地视频';
    }
    final cached = task.filePath!;
    if (task.kind == DownloadTaskKind.hls &&
        cached.toLowerCase().endsWith('.m3u8')) {
      final dir = await (await tempDirectory()).createTemp('baka-hls-');
      try {
        final size = task.progress.value.total;
        if (size <= 0) throw '缓存文件大小无效';
        await channel.invokeMethod('space48', size * 4);
        update('正在整理本地分片…');
        final duration = await stageLocalHls(File(cached), dir, check);
        final source = '${dir.path}/source.mkv';
        update('正在合并本地分片…');
        await encode(
          localHlsRemux('${dir.path}/index.m3u8', source),
          (_) {},
          stage: '分片合并',
        );
        final info = await inspect(source);
        final actual = double.tryParse(
          info['format']['duration']?.toString() ?? '',
        );
        if (actual == null ||
            !actual.isFinite ||
            (actual - duration).abs() > 0.75) {
          throw '合并片长与缓存清单不符';
        }
        return await exportFile(task, source, update);
      } finally {
        await dir.delete(recursive: true);
      }
    }
    final size = await File(cached).length();
    if (size <= 0 || size != task.progress.value.total) throw '文件不完整';
    return exportFile(task, cached, update);
  }

  Future<FrameExportResult> exportFile(
    DownloadTask task,
    String path,
    void Function(String) update,
  ) async {
    check();
    final size = await File(path).length();
    final info = await inspect(path);
    final tracks = info['streams'] as List;
    final v = tracks.singleWhere((t) => t['codec_type'] == 'video');
    final average = v['avg_frame_rate'] as String?;
    final nominal = v['r_frame_rate'] as String?;
    Log.i(
      'FrameExport',
      '片源帧率 avg=$average nominal=$nominal size=${v['width']}x${v['height']}',
    );
    if (alreadySmooth(average)) {
      return FrameExportResult.alreadyHigh;
    }
    var rate = doubledRate(average, nominal);
    final unusual = rate == null;
    if (unusual) {
      final candidate = unusualFixedDoubledRate(average, nominal);
      if (candidate != null) {
        update('检查非常规帧率的实际时间戳…');
        final session = await FFprobeKit.executeWithArguments([
          '-v',
          'error',
          '-protocol_whitelist',
          'file',
          '-f',
          await container(path),
          '-select_streams',
          'v:0',
          '-show_frames',
          '-show_entries',
          'frame=best_effort_timestamp_time',
          '-of',
          'json',
          path,
        ]);
        check();
        if (ReturnCode.isSuccess(await session.getReturnCode())) {
          final report = jsonDecode(await session.getOutput() ?? '{}') as Map;
          final timestamps = (report['frames'] as List? ?? [])
              .map(
                (f) =>
                    double.tryParse('${f['best_effort_timestamp_time']}') ??
                    double.nan,
              )
              .toList();
          if (fixedTimeline(timestamps, candidate)) rate = candidate;
          Log.i(
            'FrameExport',
            '非常规帧率时间戳检查 count=${timestamps.length} fixed=${rate != null}',
          );
        }
      }
    }
    final fps = rate;
    if (fps == null) {
      throw '平均 ${frameRateText(average)} / 标称 ${frameRateText(nominal)} 帧：实际时间戳不符合固定帧率，暂不能安全补帧';
    }
    if (unusual && mode != FrameMode.fast && mode != FrameMode.quality) {
      fallbackReason = '非常规固定帧率暂用 CPU 运动补偿';
    }
    update('片源 ${frameRateText(nominal)} → ${frameRateText(fps)} FPS');
    if (v['pix_fmt'] != 'yuv420p' ||
        const {'smpte2084', 'arib-std-b67'}.contains(v['color_transfer']) ||
        !const {'progressive', 'unknown', null}.contains(v['field_order'])) {
      throw '目前支持逐行 SDR 视频';
    }
    final duration = double.parse(info['format']['duration']);
    if (!duration.isFinite || duration <= 0) throw '片长无效';
    check();
    await channel.invokeMethod('space48', size * 2);
    update('检查视频完整性…');
    await verify(path, info);
    final dir = await (await tempDirectory()).createTemp('baka48-');
    final target = '${dir.path}/output.mkv';
    final compressed = File('${dir.path}/video.mp4');
    final normalized = File('${dir.path}/gpu-compatible.mkv');
    final videoOffset = anvilVideoOffset(v, info['format']) ?? 0.0;
    Future<void> runAndVerify(HardwareEncoder? hardware, {int? frames}) async {
      final timer = Stopwatch()..start();
      final backend = frames != null
          ? 'ANVIL 封装'
          : hardware == null
          ? 'CPU'
          : '硬件编码';
      await encode(
        frames != null
            ? anvilMux(
                path,
                compressed.path,
                target,
                tracks,
                videoOffset: videoOffset,
              )
            : interpolate(
                path,
                target,
                duration,
                fps,
                mode: mode,
                hardware: hardware,
              ),
        (ms) {
          final percent = (ms / 10 / duration).clamp(0, 99).toInt();
          update('$backend · 补帧 $percent%');
        },
        stage: '$backend 编码或封装',
      );
      Log.i(
        'FrameExport',
        '补帧编码完成 backend=$backend mode=${mode.name} hardware=${hardware?.name} elapsedMs=${timer.elapsedMilliseconds} mediaSeconds=$duration',
      );
      if (frames != null) {
        final peak = await compressed.length() + await File(target).length();
        Log.i('FrameExport', 'ANVIL compressedAndMuxBytes=$peak');
        await compressed.delete();
      }
      update('核对轨道和片长…');
      final result = await inspect(target, countFrames: frames != null);
      final after = result['streams'] as List;
      final video = after.singleWhere((t) => t['codec_type'] == 'video');
      await verify(target, result);
      if (frames != null &&
          !validAnvilOutput(
            frames,
            int.tryParse('${video['nb_read_frames']}') ?? 0,
            fps,
            duration - videoOffset,
          )) {
        throw 'ANVIL 输出帧数不符';
      }
      if (after.length != tracks.length ||
          video['width'] != v['width'] ||
          video['height'] != v['height'] ||
          !matchesRate(video['avg_frame_rate'] as String?, fps) ||
          (double.parse(result['format']['duration']) - duration).abs() >
              0.06) {
        throw '输出核验失败';
      }
      double? start(dynamic t) =>
          double.tryParse(t['start_time']?.toString() ?? '');
      final beforeVideoStart = start(v), afterVideoStart = start(video);
      final outputOffset = anvilVideoOffset(video, result['format']);
      if (frames != null &&
          (outputOffset == null || (outputOffset - videoOffset).abs() > .004)) {
        throw '视频起始时间恢复失败';
      }
      for (var i = 0; i < tracks.length; i++) {
        final type = tracks[i]['codec_type'];
        if (type == 'video') continue;
        if (type != after[i]['codec_type'] ||
            tracks[i]['codec_name'] != after[i]['codec_name']) {
          throw '轨道不兼容';
        }
        final before = start(tracks[i]), current = start(after[i]);
        if (before != null &&
            current != null &&
            beforeVideoStart != null &&
            afterVideoStart != null &&
            ((before - beforeVideoStart) - (current - afterVideoStart)).abs() >
                (frames != null ? .004 : .06)) {
          throw '音频或字幕时间偏移过大';
        }
      }
    }

    try {
      HardwareEncoder? hardware;
      if (!unusual && mode == FrameMode.hardware) {
        update('检测骁龙硬件编码器…');
        try {
          final rate = fps.split('/');
          final outputFps = int.parse(rate[0]) / int.parse(rate[1]);
          final width = v['width'] as int, height = v['height'] as int;
          // High VBR target at original dimensions; decline hardware if source exceeds the cap.
          final original = int.tryParse(v['bit_rate']?.toString() ?? '') ?? 0;
          if (original > 50000000) throw '源视频码率超出硬件试验范围';
          final suggested = (width * height * outputFps * 0.16).round();
          final bitrate = (suggested > original ? suggested : original)
              .clamp(3000000, 50000000)
              .toInt();
          final choice = await channel.invokeMapMethod<String, dynamic>(
            'encoder48',
            {
              'width': width,
              'height': height,
              'fps': outputFps,
              'bitrate': bitrate,
            },
          );
          if (choice != null) {
            final candidate = HardwareEncoder(
              choice['name'] as String,
              choice['pixelFormat'] as String,
              choice['bitrate'] as int,
            );
            await channel.invokeMethod(
              'space48',
              ((duration * bitrate / 8).ceil() + size) * 2,
            );
            final trial = '${dir.path}/codec-trial.mkv';
            // Real eight-frame local encode tests the actual hardware and buffer
            // formats before starting the long task. This output is never published.
            await encode([
              '-nostdin',
              '-xerror',
              '-n',
              '-protocol_whitelist',
              'file',
              '-i',
              path,
              '-map',
              '0:v:0',
              '-an',
              '-sn',
              '-dn',
              '-vf',
              'fps=$fps',
              '-frames:v',
              '8',
              ...candidate.arguments,
              '-f',
              'matroska',
              trial,
            ], (_) {});
            await inspect(trial);
            await File(trial).delete();
            hardware = candidate;
            Log.i(
              'FrameExport',
              '硬件编码预检通过 codec=${hardware.name} bitrate=${hardware.bitrate}',
            );
          }
        } catch (e) {
          check();
          Log.w('FrameExport', '硬件编码预检失败，使用 CPU: ${e.runtimeType}');
        }
        if (hardware == null) {
          fallbackReason = '硬件编码器不可用';
          update('硬件编码不可用，使用快速 CPU…');
        }
      }
      var finished = false;
      if (!unusual &&
          (mode == FrameMode.anvil ||
              mode == FrameMode.anvilCompatible ||
              mode == FrameMode.npu)) {
        try {
          final reason = anvilSourceProblem(v, info['format']);
          final common = anvilCommonProblem(v, info['format']);
          Log.i(
            'FrameExport',
            'GPU source codec=${v['codec_name']} size=${v['width']}x${v['height']} bFrames=${v['has_b_frames']} color=${v['color_space']} range=${v['color_range']} field=${v['field_order']} SAR=${v['sample_aspect_ratio']} fps=${v['avg_frame_rate']} start=${v['start_time']} containerStart=${info['format']['start_time']} eligibility=${reason ?? 'direct'}',
          );
          if (common != null) throw common;
          final width = v['width'] as int, height = v['height'] as int;
          final original = int.tryParse(v['bit_rate']?.toString() ?? '') ?? 0;
          if (original > 50000000) throw '原片码率超出硬件编码范围';
          final bitrate = anvilBitrate(
            fps,
            original,
            width: width,
            height: height,
          );
          var gpuSource = path;
          var gpuNormalized = false;
          if (reason != null) {
            if (mode != FrameMode.anvilCompatible && mode != FrameMode.npu)
              throw reason;
            final knownColor = const {
              null,
              'unknown',
              'unspecified',
              'bt709',
              'bt470bg',
              'smpte170m',
              'smpte240m',
              'fcc',
            }.contains(v['color_space']);
            if (!knownColor) throw '原片色彩矩阵暂不支持安全转换';
            // Temporary preprocessing only; final audio/subtitle content comes from the original.
            final nominal = fps.split('/');
            final inputFps =
                int.parse(nominal.first) / int.parse(nominal.last) / 2;
            final maxRate = (width * height * inputFps * .45)
                .round()
                .clamp(6000000, 30000000)
                .toInt();
            await channel.invokeMethod(
              'space48',
              anvilSpace(size, duration, bitrate) +
                  (duration * maxRate / 8 * 1.2).ceil(),
            );
            update('GPU 兼容 · 整理 H.264 无 B 帧片源…');
            await encode(anvilPrepare(path, normalized.path, v, maxRate), (ms) {
              final percent = (ms / 10 / duration).clamp(0, 99).toInt();
              update('GPU 兼容 · 整理片源 $percent%');
            }, stage: 'GPU 兼容预处理');
            final normalizedInfo = await inspect(normalized.path);
            final nv = (normalizedInfo['streams'] as List).singleWhere(
              (t) => t['codec_type'] == 'video',
            );
            final normalizedDuration = double.tryParse(
              '${normalizedInfo['format']['duration']}',
            );
            if (anvilSourceProblem(nv, normalizedInfo['format']) != null ||
                nv['width'] != width ||
                nv['height'] != height ||
                doubledRate(nv['avg_frame_rate'], nv['r_frame_rate']) != fps ||
                normalizedDuration == null ||
                (normalizedDuration - (duration - videoOffset)).abs() > .06) {
              throw 'GPU 兼容片源整理未通过核验';
            }
            gpuSource = normalized.path;
            gpuNormalized = true;
            Log.i(
              'FrameExport',
              'GPU 兼容片源整理通过 reason=$reason size=$width x $height',
            );
          } else {
            await channel.invokeMethod(
              'space48',
              anvilSpace(size, duration, bitrate),
            );
          }
          if (gpuNormalized)
            await channel.invokeMethod(
              'space48',
              anvilSpace(size, duration, bitrate),
            );
          check();
          final rate = fps.split('/');
          update('ANVIL · 插帧并硬件编码…');
          final timer = Stopwatch()..start();
          final expected =
              duration * int.parse(rate.first) / int.parse(rate.last);
          var polling = false;
          var done = false;
          final ticker = Timer.periodic(const Duration(seconds: 1), (_) async {
            if (polling || done || stopped) return;
            polling = true;
            try {
              final count = await channel.invokeMethod<int>('anvilProgress48');
              if (!done && !stopped && count != null && count > 0) {
                final percent = (count * 100 / expected).clamp(0, 99).toInt();
                update('ANVIL · 插帧并编码 $percent%');
              }
            } on PlatformException {
              // Progress is advisory; export and integrity checks own success.
            } on MissingPluginException {
              // Host-side tests can omit the progress channel.
            } finally {
              polling = false;
            }
          });
          final int? frames;
          try {
            frames = await channel.invokeMethod<int>('anvil48', {
              'input': gpuSource,
              'output': compressed.path,
              'width': width,
              'height': height,
              'bitrate': bitrate,
              'requestNpu': mode == FrameMode.npu,
              'num': int.parse(rate.first),
              'den': int.parse(rate.last) * 2,
            });
          } finally {
            done = true;
            ticker.cancel();
          }
          check();
          if (frames == null || frames < 2 || await compressed.length() == 0) {
            throw 'ANVIL 计算失败';
          }
          Log.i(
            'FrameExport',
            'ANVIL frames=$frames elapsedMs=${timer.elapsedMilliseconds} videoOffsetMs=${(videoOffset * 1000).round()}',
          );
          if (await normalized.exists()) await normalized.delete();
          await runAndVerify(null, frames: frames);
          completedBackend = gpuNormalized ? 'GPU兼容+硬编' : 'GPU+硬编';
          if (mode == FrameMode.npu) {
            final actual = await channel.invokeMethod<String>('anvilBackend48');
            if (actual == 'NPU+GPU') {
              completedBackend = gpuNormalized ? 'NPU+GPU兼容+硬编' : 'NPU+GPU+硬编';
            } else if (actual == 'GPU') {
              fallbackReason = width != 1920 || height != 1080
                  ? 'NPU 模型仅支持 1080p'
                  : 'NPU 未启用或初始化失败，详见诊断';
            } else {
              throw 'NPU 实际后端未知';
            }
          }
          finished = true;
        } catch (e) {
          check();
          fallbackReason = e is PlatformException
              ? (e.message ?? e.code)
              : e is String
              ? e
              : e.runtimeType.toString();
          Log.w('FrameExport', 'ANVIL fallback: $fallbackReason');
          if (await File(target).exists()) await File(target).delete();
          update('GPU 回退 CPU：$fallbackReason');
        } finally {
          if (await compressed.exists()) await compressed.delete();
          if (await normalized.exists()) await normalized.delete();
        }
      }
      try {
        if (!finished) {
          await runAndVerify(hardware);
          completedBackend = hardware == null ? 'CPU' : 'CPU补帧+硬编';
        }
      } catch (e) {
        check();
        if (hardware == null) rethrow;
        Log.w('FrameExport', '硬件编码或成品核验失败，重试快速 CPU: ${e.runtimeType}');
        if (await File(target).exists()) await File(target).delete();
        fallbackReason = '硬件编码未通过核验';
        update('硬件编码未通过核验，重试快速 CPU…');
        await runAndVerify(null);
        completedBackend = 'CPU';
      }
      check();
      update('正在保存到软件内…');
      Log.i(
        'FrameExport',
        '核验通过，目标 fps=$fps，准备发布 ${await File(target).length()} bytes',
      );
      await channel.invokeMethod('publish48', {
        'path': target,
        'title': task.title,
        'sourceId': task.id,
        'episode': task.episodeNumber != null && task.episodeNumber! > 0
            ? '第 ${task.episodeNumber} 集'
            : task.subtitle ?? '',
        'backend': completedBackend,
        'fallback': fallbackReason != null,
        'fps': fps,
      });
      Log.i(
        'FrameExport',
        '成品已保存到应用内 · 实际后端=$completedBackend · 回退原因=${fallbackReason ?? '无'}',
      );
      return FrameExportResult.created;
    } on PlatformException catch (e) {
      Log.w('FrameExport', 'Android 保存失败: ${e.code} ${e.message} ${e.details}');
      throw e.message ?? '保存失败';
    } finally {
      await dir.delete(recursive: true);
    }
  }
}
