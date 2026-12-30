import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Store small, readable wall artwork; keep original on its authorized
/// provider. No repeated lossy encoding for already compact posters.
abstract final class WebDavPosterThumbnail {
  static const targetBytes = 32 * 1024;
  static const maxDimension = 480;

  static Future<Uint8List> encode(Uint8List original) async {
    if (original.isEmpty || original.length > 2 * 1024 * 1024) return original;
    try {
      return await Isolate.run(() => _encode(original));
    } catch (_) {
      // Preserve a valid existing image rather than lose it if encoding fails.
      return original;
    }
  }

  static Uint8List _encode(Uint8List original) {
    final decoder = img.findDecoderForData(original);
    final info = decoder?.startDecode(original);
    if (decoder == null ||
        info == null ||
        info.width <= 0 ||
        info.height <= 0 ||
        info.width * info.height > 20000000)
      return original;
    final longSide = info.width > info.height ? info.width : info.height;
    if (original.length <= targetBytes && longSide <= maxDimension)
      return original;
    final decoded = decoder.decodeFrame(0);
    if (decoded == null) return original;
    final source = img.bakeOrientation(decoded);
    img.Image resize(int limit) {
      final longest = source.width > source.height
          ? source.width
          : source.height;
      if (longest <= limit) return source;
      return img.copyResize(
        source,
        width: source.width >= source.height ? limit : null,
        height: source.height > source.width ? limit : null,
        interpolation: img.Interpolation.average,
      );
    }

    final resized = resize(maxDimension);
    Uint8List? smallest;
    for (final quality in [82, 75, 68]) {
      final encoded = img.encodeJpg(resized, quality: quality);
      if (smallest == null || encoded.length < smallest.length)
        smallest = encoded;
      if (encoded.length <= targetBytes)
        return encoded.length < original.length || longSide > maxDimension
            ? encoded
            : original;
    }
    final smaller = resize(384);
    final reduced = img.encodeJpg(smaller, quality: 68);
    if (smallest == null || reduced.length < smallest.length)
      smallest = reduced;
    return smallest.length < original.length ? smallest : original;
  }
}
