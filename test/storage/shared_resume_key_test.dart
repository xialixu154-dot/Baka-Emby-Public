import 'package:baka/storage/shared_resume_key.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'resume namespace persists and is never derived from device information',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = await SharedResumeKey.load();
      expect(first, hasLength(32));
      expect(await SharedResumeKey.load(), first);
      SharedPreferences.setMockInitialValues({});
      final second = await SharedResumeKey.load();
      expect(second, hasLength(32));
      expect(second, isNot(first));
    },
  );
  test('corrupt namespace safely disables cross-session resume', () async {
    SharedPreferences.setMockInitialValues({
      'offlineSharedResumeNamespaceV1': 'bad',
    });
    expect(await SharedResumeKey.load(), isNull);
  });
}
