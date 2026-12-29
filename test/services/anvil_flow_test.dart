import 'dart:io';

import 'package:baka/models/download_task.dart';
import 'package:baka/services/frame_export/export.dart';
import 'package:baka/services/frame_export/recipe.dart';
import 'package:flutter_test/flutter_test.dart';

enum _Case {
  ok,
  compatible,
  codecFailure,
  droppedFrame,
  missingAudio,
  cancel,
  npu,
  npuFallback,
}

class _Flow extends Job {
  _Flow(Directory root, this.scenario)
    : super(
        mode: scenario == _Case.npu || scenario == _Case.npuFallback
            ? FrameMode.npu
            : scenario == _Case.compatible
            ? FrameMode.anvilCompatible
            : FrameMode.anvil,
        tempDirectory: () async => root,
        inspect: (path, {countFrames = false}) async {
          final source = path.endsWith('source.mkv');
          final normalized = path.endsWith('gpu-compatible.mkv');
          final fps = source || normalized ? '30/1' : '60/1';
          return {
            'format': {'duration': '120.00', 'start_time': '0'},
            'streams': [
              {
                'index': 0,
                'codec_type': 'video',
                'codec_name': 'h264',
                'has_b_frames': source && scenario == _Case.compatible ? 2 : 0,
                'width': scenario == _Case.compatible ? 1280 : 1920,
                'height': scenario == _Case.compatible ? 720 : 1080,
                'pix_fmt': 'yuv420p',
                'color_space': 'bt709',
                'field_order': 'progressive',
                'start_time': !normalized && scenario == _Case.compatible
                    ? '.021'
                    : '0',
                'avg_frame_rate': fps,
                'r_frame_rate': fps,
                if (countFrames)
                  'nb_read_frames': scenario == _Case.droppedFrame
                      ? '7198'
                      : '7199',
              },
              if (!normalized &&
                  (!countFrames || scenario != _Case.missingAudio))
                {
                  'index': 1,
                  'codec_type': 'audio',
                  'codec_name': 'aac',
                  'start_time': '0',
                },
              if (!normalized)
                {
                  'index': 2,
                  'codec_type': 'subtitle',
                  'codec_name': 'subrip',
                  'start_time': '1',
                },
            ],
          };
        },
      );
  final _Case scenario;
  final calls = <String>[];

  @override
  Future<void> verify(String path, Map info) async {
    expect(await File(path).exists(), isTrue);
  }

  @override
  Future<void> encode(
    List<String> args,
    void Function(int) progress, {
    String stage = '视频编码',
  }) async {
    final target = File(args.last);
    expect(target.existsSync(), isFalse);
    if (target.path.endsWith('gpu-compatible.mkv')) {
      calls.add('normalize');
      expect(
        args,
        containsAll([
          '-bf',
          '0',
          'ref=1:bframes=0',
          '-crf',
          '13',
          '-an',
          '-sn',
        ]),
      );
      expect(args, isNot(contains('-r')));
      expect(args.join(' '), contains('setpts=PTS-STARTPTS'));
    } else if (args.contains('-filter:v:0')) {
      calls.add('cpu');
      expect(args.join(' '), contains('mi_mode=mci'));
      expect(File('${target.parent.path}/video.mp4').existsSync(), isFalse);
    } else {
      calls.add('mux');
      expect(
        args.join(' '),
        contains('video.mp4 -map 1:v:0 -map 0:1 -map 0:2'),
      );
      expect(args, isNot(contains('libx264')));
      if (scenario == _Case.compatible) {
        expect(args, contains('-itsoffset'));
        expect(args[args.indexOf('-itsoffset') + 1], '0.021000');
      }
    }
    await target.writeAsString(calls.last);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final scenario in _Case.values) {
    test('ANVIL export flow: ${scenario.name}', () async {
      final root = await Directory.systemTemp.createTemp('frame-flow-');
      addTearDown(() => root.delete(recursive: true));
      final source = await File('${root.path}/source.mkv')
          .writeAsString('original');
      final job = _Flow(root, scenario);
      final task = DownloadTask(
        id: '1',
        url: '',
        filename: 'source.mkv',
        title: 'fixture',
      );
      addTearDown(task.dispose);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(Job.channel, null));
      final published = <String>[];
      messenger.setMockMethodCallHandler(Job.channel, (call) async {
        if (call.method == 'anvil48') {
          expect(
            call.arguments['requestNpu'],
            scenario == _Case.npu || scenario == _Case.npuFallback,
          );
          final dst = File(call.arguments['output']);
          expect(dst.path, endsWith('video.mp4'));
          expect(
            call.arguments['width'],
            scenario == _Case.compatible ? 1280 : 1920,
          );
          expect(
            call.arguments['height'],
            scenario == _Case.compatible ? 720 : 1080,
          );
          if (scenario == _Case.compatible)
            expect(call.arguments['input'], endsWith('gpu-compatible.mkv'));
          await dst.writeAsString('compressed');
          if (scenario == _Case.codecFailure) return 0;
          if (scenario == _Case.cancel) job.stopEncoding();
          return 3600;
        }
        if (call.method == 'anvilBackend48') {
          return scenario == _Case.npu ? 'NPU+GPU' : 'GPU';
        }
        if (call.method == 'publish48') {
          expect(call.arguments['fps'], '60/1');
          expect(call.arguments['sourceId'], task.id);
          expect(call.arguments['title'], task.title);
          published.add(await File(call.arguments['path']).readAsString());
        }
        return null;
      });
      final action = job.exportFile(task, source.path, (_) {});
      if (scenario == _Case.cancel) {
        await expectLater(action, throwsA('已取消'));
        expect(job.calls, isEmpty);
        expect(published, isEmpty);
      } else {
        expect(await action, FrameExportResult.created);
        expect(job.calls, switch (scenario) {
          _Case.ok || _Case.npu || _Case.npuFallback => ['mux'],
          _Case.compatible => ['normalize', 'mux'],
          _Case.codecFailure => ['cpu'],
          _ => ['mux', 'cpu'],
        });
        expect(published, [job.calls.last]);
        expect(job.completedBackend, switch (scenario) {
          _Case.ok || _Case.npuFallback => 'GPU+硬编',
          _Case.npu => 'NPU+GPU+硬编',
          _Case.compatible => 'GPU兼容+硬编',
          _ => 'CPU',
        });
        expect(
          job.fallbackReason == null,
          scenario == _Case.ok ||
              scenario == _Case.compatible ||
              scenario == _Case.npu,
        );
      }
      expect(await source.readAsString(), 'original');
      expect(root.listSync().length, 1);
    });
  }
}
