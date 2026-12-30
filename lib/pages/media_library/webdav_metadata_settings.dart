import 'package:baka/storage/webdav_metadata_options.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

Future<WebDavMetadataOptions?> showWebDavMetadataSettings(
  BuildContext context,
  WebDavMetadataOptions current,
  ({int charged, int actual, int calls}) usage, {
  required bool online,
  required Future<void> Function(bool) onOnlineChanged,
  required Future<void> Function() onTestPoster,
  required VoidCallback onRetryPoster,
}) async {
  final tmdb = TextEditingController(text: current.tmdbToken);
  final deep = TextEditingController(text: current.deepSeekKey);
  final limit = TextEditingController(text: current.dailyLimit.toString());
  var background = current.background, enabled = current.deepSeekEnabled;
  var onlineEnabled = online, testing = false, retried = false;
  String? error;
  try {
    return await showDialog<WebDavMetadataOptions>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('海报匹配设置'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: onlineEnabled,
                  title: const Text('自动联网匹配海报'),
                  subtitle: const Text('优先匹配可见海报；长按影视卡片可纠正'),
                  onChanged: (v) async {
                    update(() => onlineEnabled = v);
                    await onOnlineChanged(v);
                  },
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: testing
                          ? null
                          : () async {
                              update(() => testing = true);
                              await onTestPoster();
                              if (ctx.mounted) update(() => testing = false);
                            },
                      child: Text(testing ? '测试中…' : '测试海报服务'),
                    ),
                    TextButton(
                      onPressed: () {
                        onRetryPoster();
                        update(() => retried = true);
                      },
                      child: Text(retried ? '已开始重试' : '重试海报'),
                    ),
                  ],
                ),
                const Text('测试与重试使用已保存的 API 配置。'),
                const Text('已获取的海报以清晰缩略图持久保存，重启和升级不会自动清理；详情页点海报可按需查看原图。'),
                const Divider(),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: background,
                  title: const Text('后台补全海报'),
                  subtitle: const Text('优先屏幕内海报，播放时暂停'),
                  onChanged: (v) => update(() => background = v),
                ),
                const Text('TMDB（可选）'),
                const Text('填写自己申请的 API Read Access Token。未填写时仍可使用默认识别服务。'),
                TextField(
                  controller: tmdb,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'TMDB Read Access Token',
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: enabled,
                  title: const Text('DeepSeek 辅助识别'),
                  subtitle: const Text('仅普通服务无法识别时提交片名、年份和类型；调用由你的 API 账号计费。'),
                  onChanged: (v) => update(() => enabled = v),
                ),
                TextField(
                  controller: deep,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(
                    labelText: 'DeepSeek API Key',
                  ),
                ),
                TextField(
                  controller: limit,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '每日 Token 预算（1000–100000）',
                  ),
                ),
                Text(
                  '今日：已知用量 ${usage.actual} tokens · 预算占用 ${usage.charged} · ${usage.calls} 次调用（未知结果按预留计算）',
                ),
                const SizedBox(height: 8),
                const Text('关于资料来源与许可'),
                SvgPicture.asset('assets/tmdb_attribution.svg', width: 112),
                const Text(
                  'This product uses the TMDB API but is not endorsed or certified by TMDB.',
                ),
                const Text(
                  'TMDB 资料来自 The Movie Database。本应用未获 TMDB 背书。AI 不直接赋予海报或影片编号。',
                ),
                if (error != null)
                  Text(
                    error!,
                    style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final budget = int.tryParse(limit.text.trim());
                if (budget == null ||
                    budget < 1000 ||
                    budget > 100000 ||
                    (enabled && deep.text.trim().isEmpty)) {
                  update(() => error = '请填写有效预算及已启用服务的 API Key');
                  return;
                }
                Navigator.pop(
                  ctx,
                  WebDavMetadataOptions(
                    tmdbToken: tmdb.text.trim(),
                    deepSeekKey: deep.text.trim(),
                    deepSeekEnabled: enabled,
                    dailyLimit: budget,
                    background: background,
                  ),
                );
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
  } finally {
    tmdb.dispose();
    deep.dispose();
    limit.dispose();
  }
}
