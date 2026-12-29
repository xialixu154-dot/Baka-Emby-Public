import 'dart:convert';
import 'dart:typed_data';

class ExternalSubtitle {
  const ExternalSubtitle(this.label, this.load, {this.index});
  final String label;
  final Future<List<int>> Function() load;
  final int? index;

  static const extensions = {'srt', 'ass', 'ssa', 'vtt'};
  static const maxBytes = 8 * 1024 * 1024;

  static String extensionOf(String name) =>
      name.contains('.') ? name.split('.').last.toLowerCase() : '';

  // The system picker may expose just a stream. Never open the source for
  // writing, or use its name to construct the destination.
  static Future<Uint8List> readPicked(
    String name,
    int size,
    Stream<List<int>> input,
  ) async {
    if (!extensions.contains(extensionOf(name)) || size > maxBytes) {
      throw const FormatException();
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in input) {
      if (chunk.length > maxBytes - bytes.length) throw const FormatException();
      bytes.add(chunk);
    }
    if (bytes.isEmpty || (size > 0 && bytes.length != size)) {
      throw const FormatException();
    }
    return bytes.takeBytes();
  }

  // Emby Stream.srt may return a login page with HTTP 200 or a misleading
  // content type. Validate a complete cue but pass the original bytes to mpv.
  static void checkSrt(List<int> data) {
    if (data.isEmpty || data.length > maxBytes) throw const FormatException();
    final body = utf8.decode(data, allowMalformed: true).trimLeft();
    if (RegExp(
          r'<(?:!doctype\s+html|html|head|body|form|script)\b',
          caseSensitive: false,
        ).hasMatch(body) ||
        !RegExp(
          r'^(?:\d+[ \t]*\r?\n)?[ \t]*\d{1,3}:\d{2}:\d{2}[,.]\d{3}[ \t]+-->[ \t]+\d{1,3}:\d{2}:\d{2}[,.]\d{3}[^\r\n]*\r?\n[ \t]*\S',
        ).hasMatch(body)) {
      throw const FormatException();
    }
  }
}
