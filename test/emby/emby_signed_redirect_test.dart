import 'package:baka/emby/redirect_security.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('签名 CDN URL 中的合法百分号不会被误拒，原 URL 不改变', () {
    final signed = Uri.parse(
      'https://cdn.example.invalid/video?name=100%25done&sig=a%2Bb%2F%3D',
    );
    final raw = signed.toString();
    expect(
      () => Uri.decodeComponent(Uri.decodeComponent(raw)),
      throwsA(isA<ArgumentError>()),
    );
    expect(externalRedirectContainsToken(raw, 'fake-emby-token'), isFalse);
    expect(signed.toString(), raw);
  });
  test('原始和多层编码的 Emby token 都会被拦截', () {
    const token = 'fake-emby-token';
    for (final raw in [
      'https://cdn.example.invalid/?key=$token',
      'https://cdn.example.invalid/?key=%66ake-emby-token',
      'https://cdn.example.invalid/?key=%2566ake-emby-token',
      'https://cdn.example.invalid/?name=100%25&key=%252566ake-emby-token',
    ]) {
      expect(externalRedirectContainsToken(raw, token), isTrue);
    }
  });
  test('签名参数的非 UTF8 转义与空 token 不误判，仍检查后面的凭证', () {
    expect(
      externalRedirectContainsToken(
        'https://cdn.example.invalid/?sig=%FF%25',
        'fake-token',
      ),
      isFalse,
    );
    expect(
      externalRedirectContainsToken(
        'https://cdn.example.invalid/?sig=%FF%25&key=%66ake-token',
        'fake-token',
      ),
      isTrue,
    );
    expect(
      externalRedirectContainsToken('https://cdn.example.invalid/?sig=abc', ''),
      isFalse,
    );
  });
}
