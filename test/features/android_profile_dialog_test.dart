import 'package:baka/pages/setting/android_profile_dialog.dart';
import 'package:baka/services/device/android_device_profile.dart';
import 'package:baka/services/device/android_profile_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'OnePlus ROM is explicitly chosen and can be corrected in settings',
    (tester) async {
      SharedPreferences.setMockInitialValues({'old_index': 'keep'});
      final prefs = await SharedPreferences.getInstance();
      final store = AndroidProfilePreferences(prefs);
      final device = AndroidDeviceProfile(
        manufacturer: 'OnePlus',
        brand: 'oneplus',
        model: 'PLQ110',
        androidRelease: '16',
        apiLevel: 36,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                children: [
                  TextButton(
                    onPressed: () => showAndroidProfileDialog(
                      context,
                      device: device,
                      store: store,
                    ),
                    child: const Text('首次确认'),
                  ),
                  TextButton(
                    onPressed: () => showAndroidProfileDialog(
                      context,
                      device: device,
                      store: store,
                      manual: true,
                    ),
                    child: const Text('设置修改'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('首次确认'));
      await tester.pumpAndSettle();
      expect(find.text('OnePlus PLQ110'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('一加 ColorOS'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(store.selection.selected, AndroidProfile.onePlusColorOs);
      await tester.tap(find.text('设置修改'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('通用 Android'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(store.selection.selected, AndroidProfile.generic);
      expect(prefs.getString('old_index'), 'keep');
    },
  );
}
