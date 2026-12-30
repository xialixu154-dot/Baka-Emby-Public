import 'package:baka/services/device/android_device_profile.dart';
import 'package:baka/services/device/android_profile_preferences.dart';
import 'package:flutter/material.dart';

Future<bool?> showAndroidProfileDialog(
  BuildContext context, {
  required AndroidDeviceProfile device,
  required AndroidProfilePreferences store,
  bool manual = false,
}) => showDialog<bool>(
  context: context,
  builder: (_) =>
      _AndroidProfileDialog(device: device, store: store, manual: manual),
);

class _AndroidProfileDialog extends StatefulWidget {
  const _AndroidProfileDialog({
    required this.device,
    required this.store,
    required this.manual,
  });
  final AndroidDeviceProfile device;
  final AndroidProfilePreferences store;
  final bool manual;

  @override
  State<_AndroidProfileDialog> createState() => _AndroidProfileDialogState();
}

class _AndroidProfileDialogState extends State<_AndroidProfileDialog> {
  AndroidProfile? _selected;
  bool _saving = false;
  bool _saveFailed = false;

  @override
  void initState() {
    super.initState();
    _selected = widget.store.selection.selected ?? widget.device.suggestion;
  }

  Future<void> _confirm() async {
    final selection = _selected;
    if (_saving || selection == null) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
    });
    var saved = false;
    try {
      saved = await widget.store.confirm(selection);
    } catch (_) {}
    if (!mounted) return;
    if (saved) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _saving = false;
        _saveFailed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final choices = widget.manual
        ? AndroidProfile.values
        : widget.device.choices;
    return AlertDialog(
      title: const Text('确认手机系统'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.device.deviceLabel,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text(widget.device.androidLabel),
            const SizedBox(height: 12),
            const Text('根据设备品牌推荐适配档案，系统界面及版本由你确认。此设置保存在本机，不改变系统权限。'),
            const SizedBox(height: 8),
            for (final choice in choices)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: ChoiceChip(
                  label: Text(choice.label),
                  selected: _selected == choice,
                  onSelected: _saving
                      ? null
                      : (selected) {
                          if (selected) setState(() => _selected = choice);
                        },
                ),
              ),
            if (_selected != null) ...[
              const SizedBox(height: 8),
              Text(
                _selected!.backgroundGuidance,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (_saveFailed)
              Text(
                '未保存，请重试',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 8),
            const Text('以后可在设置 → 手机系统适配修改。'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: Text(widget.manual ? '取消' : '稍后'),
        ),
        FilledButton(
          onPressed: _saving || _selected == null ? null : _confirm,
          child: const Text('确认'),
        ),
      ],
    );
  }
}
