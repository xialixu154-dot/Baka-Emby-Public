import 'dart:convert';

// Inspect a URL for the current Emby token without mutating the signed URL.
// A literal '%' from an already-decoded %25 is legal in this inspection view;
// decoding the whole string repeatedly with Uri.decodeComponent would reject it.
final _percentRun = RegExp(r'(?:%[0-9a-fA-F]{2})+');

bool externalRedirectContainsToken(String url, String token) {
  if (token.isEmpty) return false;
  var view = url;
  for (var depth = 0; depth < 8; depth++) {
    if (view.contains(token)) return true;
    final decoded = view.replaceAllMapped(_percentRun, (m) {
      final bytes = <int>[
        for (var i = 0; i < m[0]!.length; i += 3)
          int.parse(m[0]!.substring(i + 1, i + 3), radix: 16),
      ];
      return utf8.decode(bytes, allowMalformed: true);
    });
    if (decoded == view) return false;
    view = decoded;
  }
  // Unreasonably deep nested escapes are not needed by signed CDN links.
  return view.contains(token) || _percentRun.hasMatch(view);
}
