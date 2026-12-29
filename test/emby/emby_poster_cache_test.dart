import 'dart:async';

import 'package:baka/emby/emby_poster_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('coalesces, caches and evicts least recently used entries', () async {
    final cache = EmbyPosterCache<String>(maxBytes: 4, maxEntries: 2);
    final waiting = Completer<List<int>>();
    var requests = 0;
    Future<List<int>> fetch() {
      requests++;
      return waiting.future;
    }

    final first = cache.get('a', fetch);
    final same = cache.get('a', fetch);
    expect(identical(first, same), isTrue);
    waiting.complete([1, 2]);
    expect(await first, [1, 2]);
    expect(await cache.get('a', fetch), [1, 2]);
    expect(requests, 1);
    await cache.get('b', () async => [3, 4]);
    await cache.get('a', fetch);
    await cache.get('c', () async => [5, 6]);
    expect(await cache.get('b', () async => [7]), [7]);
  });

  test('empty and failed requests are never cached', () async {
    final cache = EmbyPosterCache<String>();
    expect(await cache.get('x', () async => []), isEmpty);
    await expectLater(
      cache.get('x', () async => throw StateError('test')),
      throwsStateError,
    );
    expect(await cache.get('x', () async => [8]), [8]);
  });

  test(
    'clear discards delayed old-session data and close stops fetching',
    () async {
      final cache = EmbyPosterCache<String>();
      final pending = Completer<List<int>>();
      final old = cache.get('image', () => pending.future);
      cache.clear();
      expect(await cache.get('image', () async => [2]), [2]);
      pending.complete([1]);
      expect(await old, [1]);
      expect(await cache.get('image', () async => [3]), [2]);
      cache.close();
      expect(
        await cache.get('image', () async => throw StateError('closed')),
        isEmpty,
      );
    },
  );
}
