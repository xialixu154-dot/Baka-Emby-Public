import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'android_device_profile.dart';

/// Read only public Android Build information; no device ID, serial, account
/// or hardware identifier is persisted or transmitted.
Future<AndroidDeviceProfile?> detectAndroidDevice() async {
  if (!Platform.isAndroid) return null;
  try {
    final data = await DeviceInfoPlugin().androidInfo;
    return AndroidDeviceProfile(
      manufacturer: data.manufacturer,
      brand: data.brand,
      model: data.model,
      androidRelease: data.version.release,
      apiLevel: data.version.sdkInt,
    );
  } catch (_) {
    return AndroidDeviceProfile(
      manufacturer: '',
      brand: '',
      model: '',
      androidRelease: '',
      apiLevel: 0,
    );
  }
}

class AndroidProfilePreferences {
  const AndroidProfilePreferences(this.preferences);
  final SharedPreferences preferences;

  AndroidProfileSelection get selection => AndroidProfileSelection.restore(
    preferences.get(AndroidProfileSelection.preferenceKey),
  );

  Future<bool> confirm(AndroidProfile profile) => preferences.setString(
    AndroidProfileSelection.preferenceKey,
    profile.name,
  );
}
