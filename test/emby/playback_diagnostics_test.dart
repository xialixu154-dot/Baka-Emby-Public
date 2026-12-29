import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baka/playback/domain/external_subtitle.dart';
import 'package:baka/playback/domain/playback_diagnostics.dart';
import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/engine/subtitle_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

void main() {
  const cue = '1\r\n00:00:01,080 --> 00:00:02,000\r\n内嵌中文字幕\r\n';

  test('未报告、无字幕轨、已选和挂载失败分别记录，失败不冒充选轨', () {
    final d = PlaybackDiagnostics();
    addTearDown(d.dispose);
    expect(d.status, contains('等待'));
    d.tracks(0);
    expect(d.status, contains('无字幕轨'));
    d.tracks(1);
    expect(d.status, contains('尚未确认'));
    const embedded = (source: SubtitleSource.embedded, index: 1);
    d.record(embedded, SubtitleStep.selected, sid: 1);
    expect(d.status, contains('已选轨 #1'));
    expect(d.status, contains('未确认出字'));
    const server = (source: SubtitleSource.emby, index: 8);
    d.record(server, SubtitleStep.mountFailed);
    expect(d.status, contains('挂载失败'));
    final text = d.report(visible: false, delayMs: -50, serverTracks: 1);
    expect(text, contains('视频内嵌 [1] #1'));
    expect(text, contains('Emby 外挂 [8] 挂载失败'));
    expect(text, contains('显示 关'));
    expect(text, isNot(contains('正常')));
    d.reset();
    expect(d.sid, isNull);
    expect(
      d.report(visible: true, delayMs: 0, serverTracks: 0),
      isNot(contains('挂载失败')),
    );
  });

  test('外挂验证必须是同一个选中字幕文件，内嵌验证必须是相同轨号', () async {
    final props = <String, String>{
      'track-list/count': '3',
      'track-list/0/type': 'audio',
      'track-list/0/selected': 'yes',
      'track-list/1/type': 'sub',
      'track-list/1/selected': 'yes',
      'track-list/1/id': '1',
      'track-list/1/codec': 'hdmv_pgs_subtitle',
      'track-list/2/type': 'sub',
      'track-list/2/selected': 'no',
      'track-list/2/id': '2',
      'track-list/2/external-filename': '/tmp/手机 1.srt',
    };
    Future<String> read(String key) async => props[key] ?? '';
    final uri = Uri.file('/tmp/手机 1.srt').toString();
    final selected = await verifySubtitle(read, expectedId: 1);
    expect(selected.id, 1);
    expect(selected.codec, SubtitleCodec.pgs);
    await expectLater(
      verifySubtitle(read, fileUri: uri),
      throwsFormatException,
    );
    props['track-list/1/selected'] = 'no';
    props['track-list/2/selected'] = 'yes';
    expect((await verifySubtitle(read, fileUri: uri)).id, 2);
    await expectLater(
      verifySubtitle(read, expectedId: 2),
      throwsFormatException,
    );
    await expectLater(
      verifySubtitle(read, fileUri: 'file:///tmp/other.srt'),
      throwsFormatException,
    );
    props['track-list/2/selected'] = 'no';
    expect(await selectedSubtitle(read), isNull);
  });

  test('同名手机文件只读、支持无路径流、拒绝截断或超限', () async {
    final dir = await Directory.systemTemp.createTemp('baka-test-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/字幕.SRT');
    final bytes = utf8.encode(cue);
    await file.writeAsBytes(bytes);
    final data = await ExternalSubtitle.readPicked(
      '字幕.SRT',
      bytes.length,
      file.openRead(),
    );
    expect(data, bytes);
    expect(await file.readAsBytes(), bytes);
    for (final ext in ['vtt', 'ssa', 'ass', 'srt']) {
      expect(
        await ExternalSubtitle.readPicked('测试.$ext', 0, Stream.value(bytes)),
        bytes,
      );
    }
    await expectLater(
      ExternalSubtitle.readPicked('x.zip', 1, Stream.value([1])),
      throwsFormatException,
    );
    await expectLater(
      ExternalSubtitle.readPicked('x.vtt', 2, Stream.value([1])),
      throwsFormatException,
    );
    await expectLater(
      ExternalSubtitle.readPicked('x.srt', 0, const Stream.empty()),
      throwsFormatException,
    );
    await expectLater(
      ExternalSubtitle.readPicked(
        'x.srt',
        0,
        Stream.fromIterable([
          Uint8List(ExternalSubtitle.maxBytes),
          [1],
        ]),
      ),
      throwsFormatException,
    );
  });

  test('Emby SRT 需有文本，拒绝伪装成纯文本的登录页', () {
    ExternalSubtitle.checkSrt(utf8.encode('\uFEFF$cue'));
    for (final bad in [
      '',
      '<html><form>$cue</form></html>',
      '1\n00:00:00,000 --> 00:00:01,000\n  \n',
      '{"x":"00:00:00,000 --> 00:00:01,000"}',
    ]) {
      expect(
        () => ExternalSubtitle.checkSrt(utf8.encode(bad)),
        throwsFormatException,
      );
    }
  });

  test('读取、挂载、内嵌选轨失败不混淆，诊断不带文件名', () async {
    final c = PlaybackController();
    addTearDown(c.dispose);
    final g = c.mediaGeneration;
    await c.mountLocalSubtitle(
      'private.srt',
      0,
      Stream.error(const FileSystemException('secret')),
      g,
    );
    expect(c.diagnostics.status, contains('手机外挂 · 加载失败'));
    await c.mountLocalSubtitle(
      'private.srt',
      0,
      Stream.value(utf8.encode(cue)),
      g,
    );
    expect(c.diagnostics.status, contains('手机外挂 · 挂载失败'));
    await c.selectSubtitle(const SubtitleTrack('1', 'secret', null), g);
    expect(c.diagnostics.status, contains('选轨失败'));
    expect(c.diagnosticReport(), isNot(matches('private|secret|正常')));
  });

  test('切片后上一个媒体的加载结果和音画读数不能回写', () async {
    final c = PlaybackController();
    addTearDown(c.dispose);
    final pending = Completer<List<int>>();
    final operation = c.mountServerSubtitle(
      ExternalSubtitle('旧片', () => pending.future, index: 10),
      c.mediaGeneration,
    );
    final pendingSync = Completer<String>();
    final sample = c.diagnostics.sync.sample(500, 0, () => pendingSync.future);
    await c.stop();
    pending.completeError(StateError('token'));
    pendingSync.complete('0.765');
    await Future.wait([operation, sample]);
    expect(c.diagnosticReport(), isNot(matches(r'失败|765|token|\[10\]')));
  });

  test('开播、连续、拖后读取 avsync 秒转毫秒，不将缺失伪装为零', () async {
    final s = SyncSampler();
    await s.sample(100, 0, () async => '-0.0125');
    expect(s.due(101), isFalse);
    await s.sample(5100, 50, () async => '0.003');
    final stale = s.startSeek();
    final recent = s.startSeek();
    s.endSeek(stale, succeeded: true, targetMs: 60000);
    expect(s.due(60000), isFalse);
    s.endSeek(recent, succeeded: true, targetMs: 2000);
    await s.sample(2090, -50, () async => '0.007');
    final result = s.describe();
    expect(result, contains('开播 0.10s -12.50 ms'));
    expect(result, contains('连续播放 5.10s 3.00 ms（校准 50 ms）'));
    expect(result, contains('拖动后 2.09s 7.00 ms（校准 -50 ms）'));
    expect(result, contains('非实测'));
    for (final missing in ['', 'NaN', 'Infinity', 'https://x?token=secret']) {
      s.reset();
      await s.sample(10, 0, () async => missing);
      expect(s.describe(), contains('引擎未报告'));
      expect(s.describe(), isNot(matches(r'0\.00 ms|token|secret')));
    }
  });
  test('引擎仍在跳转时不采样，不把自动跳过片头当作手动拖动', () async {
    final sync = SyncSampler();
    sync.endSeek(sync.startSeek(), succeeded: true, targetMs: 600);
    await sync.sample(600, 0, () async => null);
    expect(sync.describe(), contains('拖动后 暂无采样'));
    expect(sync.due(750), isTrue);
    await sync.sample(750, 0, () async => '0.002');
    sync.endSeek(
      sync.startSeek(),
      succeeded: true,
      targetMs: 90000,
      manual: false,
    );
    await sync.sample(90000, 0, () async => '-0.009');
    expect(sync.describe(), contains('拖动后 0.75s 2.00 ms'));
    expect(sync.describe(), contains('自动或远程跳转后 90.00s -9.00 ms'));
  });
  test('暂停时会话字幕挂载失败与主视频错误分开处理', () {
    final dir = Directory('/tmp/baka-sub-123');
    final uri = File('${dir.path}/4.srt').absolute.uri;
    expect(
      isSessionSubtitleError('Can not open external file $uri.', dir),
      isTrue,
    );
    expect(isSessionSubtitleError('Failed to open $uri.', dir), isTrue);
    expect(
      isSessionSubtitleError(
        "Cannot open file '${uri.toFilePath()}': No such file or directory",
        dir,
      ),
      isTrue,
    );
    for (final unrelated in [
      'Failed to open file:///tmp/other/4.srt.',
      "Cannot open file '${dir.path}/movie.mkv': No such file or directory",
      'Failed to open ${dir.absolute.uri}../4.srt.',
      'Can not open external file file:///tmp/other/4.srt.',
      'Can not open external file ${dir.absolute.uri}4.mkv.',
      'failed to open codec',
    ]) {
      expect(isSessionSubtitleError(unrelated, dir), isFalse);
    }
  });
  test('实测跳到 9.4 秒时旧位置 35.1 秒不得记为拖动后', () async {
    final sync = SyncSampler();
    sync.endSeek(sync.startSeek(), succeeded: true, targetMs: 9400);
    await sync.sample(35100, 0, () async => '0.055');
    expect(sync.describe(), contains('拖动后 暂无采样'));
    await sync.sample(9567, 0, () async => '0.000015');
    expect(sync.describe(), contains('拖动后 9.57s'));
    expect(sync.describe(), isNot(contains('35.10s')));
    sync.endSeek(sync.startSeek(), succeeded: true, targetMs: 3000);
    for (var i = 0; i < 10; i++) {
      await sync.sample(6000 + i * 250, 0, () async => '0.001');
    }
    expect(sync.describe(), contains('连续播放 8.00s'));
  });
}
