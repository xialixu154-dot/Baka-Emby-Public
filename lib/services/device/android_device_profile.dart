// Local UI/compatibility suggestions only. Never used for request headers,
// user identity, decoder capabilities, or permission grants.
enum AndroidProfile { samsungOneUi, onePlusColorOs, onePlusOxygenOs, generic }

enum AndroidDeviceFamily { samsung, onePlus, other }

extension AndroidProfileLabels on AndroidProfile {
  String get label => switch (this) {
    AndroidProfile.samsungOneUi => '三星 One UI',
    AndroidProfile.onePlusColorOs => '一加 ColorOS',
    AndroidProfile.onePlusOxygenOs => '一加 OxygenOS',
    AndroidProfile.generic => '通用 Android',
  };

  String get backgroundGuidance => switch (this) {
    AndroidProfile.samsungOneUi => '若锁屏下载或共享中断，检查系统设置中巴卡的电池限制，以及是否加入了休眠应用。',
    AndroidProfile.onePlusColorOs => '若锁屏下载或共享中断，检查系统设置中巴卡的应用耗电管理和后台活动限制。',
    AndroidProfile.onePlusOxygenOs => '若锁屏下载或共享中断，检查系统设置中巴卡的电池优化与后台活动限制。',
    AndroidProfile.generic => '若锁屏任务中断，请检查系统是否限制巴卡的后台活动。',
  };
}

String _display(String value) {
  // System values are displayed locally only. Remove control characters;
  // use a bounded label, not a persistent device fingerprint.
  final cleaned = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  return cleaned.length > 96 ? cleaned.substring(0, 96) : cleaned;
}

class AndroidDeviceProfile {
  AndroidDeviceProfile({
    required String manufacturer,
    required String brand,
    required String model,
    required String androidRelease,
    required int apiLevel,
  }) : manufacturer = _display(manufacturer),
       brand = _display(brand),
       model = _display(model),
       androidRelease = _display(androidRelease),
       apiLevel = apiLevel > 0 && apiLevel < 1000 ? apiLevel : 0;

  final String manufacturer, brand, model, androidRelease;
  final int apiLevel;

  AndroidDeviceFamily get family {
    final m = manufacturer.toLowerCase();
    final b = brand.toLowerCase();
    // Exact normalized vendor names: do not infer from model substring,
    // language, country or a user-selected compatibility profile.
    if (m == 'samsung' || (m.isEmpty && b == 'samsung')) {
      return AndroidDeviceFamily.samsung;
    }
    if (m == 'oneplus' ||
        (m.isEmpty && b == 'oneplus') ||
        (m == 'oppo' && b == 'oneplus')) {
      return AndroidDeviceFamily.onePlus;
    }
    return AndroidDeviceFamily.other;
  }

  List<AndroidProfile> get choices => switch (family) {
    AndroidDeviceFamily.samsung => const [
      AndroidProfile.samsungOneUi,
      AndroidProfile.generic,
    ],
    AndroidDeviceFamily.onePlus => const [
      AndroidProfile.onePlusColorOs,
      AndroidProfile.onePlusOxygenOs,
      AndroidProfile.generic,
    ],
    AndroidDeviceFamily.other => const [AndroidProfile.generic],
  };

  /// OnePlus ships two software families. The brand alone cannot establish
  /// which ROM is installed. Prompt once rather than invent an OS version.
  AndroidProfile? get suggestion => switch (family) {
    AndroidDeviceFamily.samsung => AndroidProfile.samsungOneUi,
    AndroidDeviceFamily.onePlus => null,
    AndroidDeviceFamily.other => AndroidProfile.generic,
  };

  String get deviceLabel =>
      [
        if (manufacturer.isNotEmpty) manufacturer,
        if (model.isNotEmpty) model,
      ].isEmpty
      ? '未知设备'
      : [
          if (manufacturer.isNotEmpty) manufacturer,
          if (model.isNotEmpty) model,
        ].join(' ');

  String get androidLabel =>
      [
        if (androidRelease.isNotEmpty) 'Android $androidRelease',
        if (apiLevel != 0) 'API $apiLevel',
      ].isEmpty
      ? 'Android 版本未读取'
      : [
          if (androidRelease.isNotEmpty) 'Android $androidRelease',
          if (apiLevel != 0) 'API $apiLevel',
        ].join(' · ');

  // These are capability preconditions, not permission results.
  bool get usesNearbyWifiPermission => apiLevel >= 33;
  bool get needsRuntimeNotificationPermission => apiLevel >= 33;
  bool get dataSyncMayHavePlatformTimeLimit => apiLevel >= 35;
}

class AndroidProfileSelection {
  static const preferenceKey = 'device_compatibility_profile_v1';

  const AndroidProfileSelection(this.selected);
  final AndroidProfile? selected;
  factory AndroidProfileSelection.restore(Object? raw) {
    // Fail safely for malformed or future schema values.
    if (raw is! String) return const AndroidProfileSelection(null);
    return AndroidProfileSelection(
      AndroidProfile.values.where((value) => value.name == raw).firstOrNull,
    );
  }

  bool get confirmed => selected != null;
  AndroidProfile effectiveFor(AndroidDeviceProfile device) =>
      selected ?? device.suggestion ?? AndroidProfile.generic;

  String? get encoded => selected?.name;
}
