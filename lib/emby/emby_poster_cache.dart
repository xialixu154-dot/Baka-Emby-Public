import 'dart:typed_data';

/// Session-local cache. Never persists private artwork, credentials or URLs.
class EmbyPosterCache<K> {
  EmbyPosterCache({this.maxBytes = 16 * 1024 * 1024, this.maxEntries = 128});
  final int maxBytes, maxEntries;
  final _cache = <K, Uint8List>{};
  final _pending = <K, Future<List<int>>>{};
  int _bytes = 0;
  int _generation = 0;
  bool _closed = false;

  Future<List<int>> get(K key, Future<List<int>> Function() fetch) {
    if (_closed) return Future.value(const <int>[]);
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit;
      return Future.value(hit);
    }
    final current = _pending[key];
    if (current != null) return current;
    final generation = _generation;
    // Future.sync also turns immediate exceptions into future errors.
    late final Future<List<int>> task;
    task = Future<List<int>>.sync(fetch)
        .then((data) {
          final bytes = Uint8List.fromList(data);
          if (!_closed &&
              generation == _generation &&
              bytes.isNotEmpty &&
              bytes.length <= maxBytes &&
              maxEntries > 0) {
            _cache[key] = bytes;
            _bytes += bytes.length;
            while (_bytes > maxBytes || _cache.length > maxEntries) {
              _bytes -= _cache.remove(_cache.keys.first)!.length;
            }
          }
          return bytes;
        })
        .whenComplete(() {
          if (identical(_pending[key], task)) _pending.remove(key);
        });
    _pending[key] = task;
    return task;
  }

  void clear() {
    _generation++;
    _cache.clear();
    _pending.clear();
    _bytes = 0;
  }

  void close() {
    _closed = true;
    clear();
  }
}
