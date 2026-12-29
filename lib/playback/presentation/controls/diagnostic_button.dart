import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/utils/toast_utils.dart';

class DiagnosticButton extends StatelessWidget {
  const DiagnosticButton({required this.controller, super.key});
  final PlaybackController controller;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    icon: const Icon(Icons.copy_rounded, size: 16),
    label: const Text('复制本次诊断'),
    onPressed: () async {
      try {
        await Clipboard.setData(
          ClipboardData(text: await controller.currentDiagnosticReport()),
        );
        if (context.mounted) showSnackBar('已复制本次诊断，仅保存在剪贴板');
      } catch (_) {
        if (context.mounted) showSnackBar('复制失败，请重试', isError: true);
      }
    },
  );
}
