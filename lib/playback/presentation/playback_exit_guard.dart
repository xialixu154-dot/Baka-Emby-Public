import 'dart:async';

import 'package:flutter/material.dart';

/// Android video routes must drop their texture before orientation changes
/// and native player disposal. Keep the outgoing route mounted until a frame
/// without the video has been submitted; the settings page won't inherit it.
class PlaybackExitGuard extends StatefulWidget {
  const PlaybackExitGuard({
    super.key,
    required this.enabled,
    required this.onExit,
    required this.child,
  });

  final bool enabled;
  final Future<void> Function() onExit;
  final Widget child;

  @override
  State<PlaybackExitGuard> createState() => _PlaybackExitGuardState();
}

class _PlaybackExitGuardState extends State<PlaybackExitGuard> {
  bool _leaving = false;
  bool _allowPop = false;

  Future<void> _exit() async {
    if (!mounted || _leaving || _allowPop) return;
    final route = ModalRoute.of(context);
    if (route?.isCurrent != true) return;
    setState(() => _leaving = true);
    // Removing the video subtree queues Texture/Surface release. Submit one
    // frame without it before native disposal and restoring window geometry.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    try {
      await widget.onExit();
    } catch (_) {
      // Cleanup must not leave the user trapped on an outgoing route.
    }
    if (!mounted || route?.isCurrent != true) return;
    setState(() => _allowPop = true);
    await WidgetsBinding.instance.endOfFrame;
    if (mounted && route?.isCurrent == true) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !widget.enabled || _allowPop,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && widget.enabled) unawaited(_exit());
    },
    child: _leaving
        ? const ColoredBox(color: Colors.black, child: SizedBox.expand())
        : widget.child,
  );
}
