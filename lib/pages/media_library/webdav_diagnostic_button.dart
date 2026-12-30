import 'package:baka/instance.dart';
import 'package:baka/storage/webdav_diagnostics.dart';
import 'package:baka/storage/webdav_poster_lookup.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class WebDavDiagnosticButton extends StatelessWidget {
  const WebDavDiagnosticButton({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: '一键复制 WebDAV 诊断',
    iconSize: compact ? 21 : 24,
    padding: compact ? EdgeInsets.zero : const EdgeInsets.all(8),
    constraints: compact
        ? const BoxConstraints.tightFor(width: 44, height: 44)
        : null,
    icon: const Icon(Icons.copy_outlined),
    onPressed: () => copy(context),
  );

  static Future<void> copy(BuildContext context) async {
    final entries = WebDavDiagnostics.entries;
    final report = [
      'Baka WebDAV ${Instances.appVersion}',
      '只记录请求阶段、协议、HTTP 状态、耗时、目录条目数及错误分类；不含账号、密码、地址、影片链接或原始响应。',
      if (entries.isEmpty) '暂无本次运行的 WebDAV 请求记录',
      ...entries,
      '播放与下载诊断（不含地址、认证信息或原始响应）',
      if (WebDavDiagnostics.mediaEntries.isEmpty) '暂无视频请求记录',
      ...WebDavDiagnostics.mediaEntries,
      '海报诊断（不含片名、地址或原始响应）',
      if (WebDavPosterLookup.diagnostics.isEmpty) '暂无海报匹配请求',
      ...WebDavPosterLookup.diagnostics,
    ].join('\n');
    await Clipboard.setData(ClipboardData(text: report));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已复制 WebDAV 诊断')));
    }
  }
}
