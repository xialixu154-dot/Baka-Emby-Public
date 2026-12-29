import 'dart:convert';
import 'dart:io';

import 'package:baka/playback/domain/playback_diagnostics.dart';
import 'package:baka/playback/domain/playback_state.dart';
import 'package:baka/playback/engine/subtitle_probe.dart';
import 'package:baka/playback/engine/subtitle_rendering.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const ref = (source: SubtitleSource.embedded, index: 1);
  const fonts = (family: 'Noto Sans CJK SC', directory: '/private/fonts');

  test('Android GPU 和 GPU Next 走原生路径，直出和其他平台保留文字层', () {
    expect(useNativeSubtitles('gpu', android: true), isTrue);
    expect(useNativeSubtitles('gpu-next', android: true), isTrue);
    expect(useNativeSubtitles('mediacodec_embed', android: true), isFalse);
    expect(useNativeSubtitles('gpu', android: false), isFalse);
  });

  test('原生字幕参数与像素测试一致，开关不重置轨号、解码或时间', () {
    final props = nativeSubtitleProperties(
      defaultSubtitleConfig,
      visible: true,
      fonts: fonts,
    );
    final fixture =
        jsonDecode(
              File('test/fixtures/android_subtitles.json').readAsStringSync(),
            )
            as Map;
    expect(props, {...fixture, 'sub-fonts-dir': fonts.directory});
    expect(
      nativeSubtitleProperties(
        defaultSubtitleConfig,
        visible: false,
        fonts: fonts,
      ),
      {...props, 'sub-visibility': 'no'},
    );
    final custom = nativeSubtitleProperties(
      defaultSubtitleConfig.copyWith(
        bold: true,
        opacity: .5,
        fontColor: const Color(0xFFFF0000),
        borderColor: Colors.white,
        borderWidth: 3,
        fontSize: 33,
        position: 81,
        backgroundColor: Colors.black,
      ),
      visible: true,
      fonts: fonts,
    );
    expect(custom, {
      ...props,
      'sub-bold': 'yes',
      'sub-color': '#80ff0000',
      'sub-outline-color': '#ffffffff',
      'sub-outline-size': '3.0',
      'sub-font-size': '33.0',
      'sub-pos': '81.0',
      'sub-back-color': '#ff000000',
      'sub-border-style': 'background-box',
    });
  });

  test('字体目录只引用可读系统字体，不枚举手机文件，不写回原件', () async {
    final root = await Directory.systemTemp.createTemp('baka-test-fonts-');
    addTearDown(() => root.delete(recursive: true));
    final dir = await Directory('${root.path}/session').create();
    expect(await prepareSubtitleFonts(dir, systemFonts: root.path), isNull);
    await File('${root.path}/other.otf').writeAsString('ignored');
    final source = await File(
      '${root.path}/NotoSansCJK-Regular.ttc',
    ).writeAsString('original');
    final found = await prepareSubtitleFonts(dir, systemFonts: root.path);
    expect(found!.family, fonts.family);
    expect(await Directory(found.directory).list().length, 1);
    await dir.delete(recursive: true);
    expect(await source.readAsString(), 'original');
  });

  test('按主 sid 读同一行的 codec，拒绝副轨和查询期间切轨', () async {
    final data = {
      'sid': '2',
      'track-list/count': '2',
      for (var i = 0; i < 2; i++) ...{
        'track-list/$i/type': 'sub',
        'track-list/$i/id': '${i + 1}',
        'track-list/$i/selected': 'yes',
      },
      'track-list/0/codec': 'hdmv_pgs_subtitle',
      'track-list/1/codec': 'ass',
    };
    Future<String> read(String key) async => data[key] ?? '';
    final selected = await selectedSubtitle(read);
    expect(selected?.id, 2);
    expect(selected?.codec, SubtitleCodec.ass);
    expect(
      await selectedSubtitle((key) async {
        if (key.endsWith('/codec')) data['sid'] = '1';
        return read(key);
      }),
      isNull,
    );
    data['sid'] = 'no';
    expect(await selectedSubtitle(read), isNull);
  });

  test('诊断按白名单报告格式、路径和失败阶段，不把轨道或开关当作已出字', () {
    final d = PlaybackDiagnostics();
    addTearDown(d.dispose);
    String report() => d.report(visible: true, delayMs: 0, serverTracks: 0);
    d.rendering(SubtitleOutput.native, nativeVisible: true);
    d.observe(1, ref, codec: SubtitleCodec.parse('hdmv_pgs_subtitle'));
    expect(report(), contains('已选轨 #1'));
    expect(report(), contains('PGS'));
    expect(report(), contains('mpv 原生位图'));
    expect(report(), contains('已显示 未核实'));
    d.rendering(SubtitleOutput.direct);
    expect(report(), contains('直出不支持图片字幕'));
    d.rendering(SubtitleOutput.native, nativeVisible: false, setupFailed: true);
    d.record(
      ref,
      SubtitleStep.selected,
      sid: 1,
      codec: SubtitleCodec.parse('https://alice?token=secret'),
    );
    expect(report(), contains('渲染配置失败'));
    expect(report(), contains('mpv 字幕开关 关'));
    expect(report(), contains('未知'));
    expect(report(), isNot(matches('alice|secret|PGS|正常')));
    d.rendering(SubtitleOutput.native, nativeVisible: true);
    d.record(ref, SubtitleStep.selected, sid: 1, codec: SubtitleCodec.srt);
    expect(report(), contains('mpv / libass'));
    d.record((
      source: SubtitleSource.phone,
      index: null,
    ), SubtitleStep.mountFailed);
    expect(report(), contains('挂载失败'));
    expect(report(), contains('SubRip'));
    d.reset();
    expect(report(), isNot(matches('SubRip|选轨 #1|挂载失败')));
  });

  test('未安装的字体不能让原生文字消失，位图和未知轨不依赖文字流', () {
    final custom = defaultSubtitleConfig.copyWith(fontFamily: 'SimSun');
    expect(needsFlutterText(SubtitleCodec.srt, custom, fonts), isTrue);
    expect(
      needsFlutterText(SubtitleCodec.srt, defaultSubtitleConfig, null),
      isTrue,
    );
    expect(needsFlutterText(SubtitleCodec.ass, custom, fonts), isFalse);
    expect(needsFlutterText(SubtitleCodec.pgs, custom, null), isFalse);
    expect(needsFlutterText(SubtitleCodec.unknown, custom, null), isFalse);
    expect(
      nativeSubtitleProperties(custom, visible: true, fonts: fonts)['sub-font'],
      fonts.family,
    );
    final d = PlaybackDiagnostics();
    addTearDown(d.dispose);
    d.observe(1, ref, codec: SubtitleCodec.srt);
    d.rendering(SubtitleOutput.fallback, nativeVisible: true);
    expect(d.flutterFallback, isFalse);
    d.rendering(SubtitleOutput.fallback, nativeVisible: false);
    expect(d.flutterFallback, isTrue);
    d.observe(2, ref, codec: SubtitleCodec.pgs);
    expect(d.flutterFallback, isFalse);
    d.reset();
    expect(d.flutterFallback, isFalse);
  });

  test('复制时只输出瞬时主轨、白名单 VO 和文字数据是否存在，位图不读文本', () async {
    const secret = 'alice https://host.example/?api_key=secret';
    final props = {
      'sid': '1',
      'track-list/count': '1',
      'track-list/0/type': 'sub',
      'track-list/0/selected': 'yes',
      'track-list/0/id': '1',
      'track-list/0/codec': 'subrip',
      'track-list/0/external-filename': secret,
      'current-vo': secret,
      'sub-visibility': 'yes',
      'sub-text': secret,
    };
    final snapshot = await subtitleSnapshot((key) async => props[key] ?? '');
    expect(snapshot, contains('文字数据 有'));
    expect(snapshot, contains('主轨 #1 SRT'));
    expect(snapshot, isNot(matches('alice|https|api_key|secret|正常')));
    props['track-list/0/codec'] = 'hdmv_pgs_subtitle';
    props['current-vo'] = 'gpu-next';
    final bitmap = await subtitleSnapshot((key) async {
      expect(key, isNot('sub-text'));
      return props[key] ?? '';
    });
    expect(bitmap, contains('gpu-next'));
    expect(bitmap, contains('PGS'));
  });
}
