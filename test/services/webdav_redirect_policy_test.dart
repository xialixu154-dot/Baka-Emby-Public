import 'package:baka/storage/webdav_redirect_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const auth = {
    'authorization': 'Basic Zml4dHVyZTpwYXNzd29yZA==',
    'Cookie': 'session=cookieSecret',
  };
  test(
    'Unicode / literal percent / nested escapes preserve legitimate CDN access',
    () {
      for (final target in [
        'https://cdn.example.net/%E5%BD%B1%E7%89%87.mp4',
        'https://cdn.example.net/100%25.mp4?signature=%25def',
        'https://cdn.example.net/%25E5%25BD%25B1.mp4?sig=abc',
        'https://cdn.example.net/a%2Fb%25mkv?sig=abc',
      ]) {
        expect(
          WebDavRedirectPolicy.allowsExternal(Uri.parse(target), auth),
          isTrue,
          reason: target,
        );
      }
    },
  );

  test(
    'original credentials cannot be hidden in mixed encoded URI components',
    () {
      for (final target in [
        'https://cdn.example.net/a?secret=password',
        'https://cdn.example.net/%E5%BD%B1%25invalid?secret=%2570%2561%2573%2573%2577%256f%2572%2564',
        'https://cdn.example.net/a?secret=%2563%256F%256F%256B%2569%2565%2553%2565%2563%2572%2565%2574',
        'https://cdn.example.net/a?secret=Zml4dHVyZTpwYXNzd29yZA%3D%3D',
      ]) {
        expect(
          WebDavRedirectPolicy.allowsExternal(Uri.parse(target), auth),
          isFalse,
        );
      }
    },
  );

  test('unsafe host, port, scheme and embedded userinfo remain blocked', () {
    for (final target in [
      'http://cdn.example.net/a',
      'https://cdn.example.net:8443/a',
      'https://127.0.0.1/a',
      'https://cdn.internal/a',
      'https://cdn.test/a',
      'https://user:pass@cdn.example.net/a',
      'https://cdn.example.net/a#fragment',
    ]) {
      expect(
        WebDavRedirectPolicy.allowsExternal(Uri.parse(target), auth),
        isFalse,
      );
    }
  });
}
