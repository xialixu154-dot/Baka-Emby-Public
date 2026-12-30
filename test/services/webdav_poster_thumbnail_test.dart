import 'dart:typed_data';

import 'package:baka/storage/webdav_poster_thumbnail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  test(
    'compresses a large representative poster with aspect ratio intact',
    () async {
      final picture = img.Image(width: 800, height: 1200);
      for (var y = 0; y < picture.height; y++) {
        for (var x = 0; x < picture.width; x++) {
          picture.setPixelRgb(
            x,
            y,
            (x * 3 + y * 5) % 256,
            (x + y * 7) % 256,
            (x * 11 + y) % 256,
          );
        }
      }
      final original = img.encodeJpg(picture, quality: 95);
      expect(original.length, lessThan(2 * 1024 * 1024));
      final bytes = await WebDavPosterThumbnail.encode(original);
      final decoded = img.decodeImage(bytes)!;
      expect(bytes.length, lessThan(original.length));
      expect(decoded.height, lessThanOrEqualTo(480));
      expect(decoded.width / decoded.height, closeTo(2 / 3, .01));
      expect(decoded.width, greaterThanOrEqualTo(250));
      expect(bytes.length, lessThan(64 * 1024));
    },
  );
  test(
    'small already compact art is not re-encoded; unsupported bytes preserved',
    () async {
      final original = img.encodePng(img.Image(width: 100, height: 150));
      expect(await WebDavPosterThumbnail.encode(original), original);
      final unknown = Uint8List.fromList([1, 2, 3, 4]);
      expect(await WebDavPosterThumbnail.encode(unknown), unknown);
    },
  );
}
