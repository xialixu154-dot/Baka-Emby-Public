import 'package:baka/services/device/android_device_profile.dart';
import 'package:baka/services/device/android_profile_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

AndroidDeviceProfile device(
  String manufacturer,
  String brand,
  String model, {
  int api = 36,
}) => AndroidDeviceProfile(
  manufacturer: manufacturer,
  brand: brand,
  model: model,
  androidRelease: '16',
  apiLevel: api,
);

void main() {
  test(
    'Samsung and OnePlus detected locally, ambiguous OnePlus OS not invented',
    () {
      final samsung = device('SAMSUNG', 'samsung', 'SM-S9380');
      expect(samsung.suggestion, AndroidProfile.samsungOneUi);
      final onePlus = device('OnePlus', 'oneplus', 'PLQ110');
      expect(onePlus.family, AndroidDeviceFamily.onePlus);
      expect(onePlus.suggestion, isNull);
      expect(
        onePlus.choices,
        containsAll([
          AndroidProfile.onePlusColorOs,
          AndroidProfile.onePlusOxygenOs,
        ]),
      );
      expect(
        device('OPPO', 'oneplus', 'PLQ110').family,
        AndroidDeviceFamily.onePlus,
      );
      expect(
        device('Other', 'samsung', 'SM-S9380').suggestion,
        AndroidProfile.generic,
      );
      expect(
        device('', 'weird', 'Samsung fake').suggestion,
        AndroidProfile.generic,
      );
    },
  );
  test(
    'manual OEM selection cannot override actual Android capability limits',
    () {
      final old = device('Other', 'other', 'older', api: 28);
      final selected = AndroidProfileSelection.restore('samsungOneUi');
      expect(selected.confirmed, true);
      expect(selected.effectiveFor(old), AndroidProfile.samsungOneUi);
      expect(old.usesNearbyWifiPermission, false);
      expect(old.needsRuntimeNotificationPermission, false);
      expect(old.dataSyncMayHavePlatformTimeLimit, false);
      expect(
        device(
          'Other',
          'other',
          'newer',
          api: 35,
        ).dataSyncMayHavePlatformTimeLimit,
        true,
      );
    },
  );
  test(
    'only profile preference is written, unrecognized values recover safely',
    () async {
      SharedPreferences.setMockInitialValues({
        'existing_download_index': 'unchanged',
        AndroidProfileSelection.preferenceKey: 'unsupported_future',
      });
      final prefs = await SharedPreferences.getInstance();
      final store = AndroidProfilePreferences(prefs);
      expect(store.selection.confirmed, false);
      expect(await store.confirm(AndroidProfile.onePlusColorOs), true);
      await prefs.reload();
      expect(
        AndroidProfilePreferences(prefs).selection.selected,
        AndroidProfile.onePlusColorOs,
      );
      expect(prefs.getString('existing_download_index'), 'unchanged');
      expect(await store.confirm(AndroidProfile.generic), true);
      expect(store.selection.selected, AndroidProfile.generic);
      expect(prefs.getKeys().length, 2);
    },
  );
}
