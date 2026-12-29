import 'package:baka/pages/home/film_home_panel.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'existing WebDAV auto-opens on Film tab, without secondary navigation',
    () {
      expect(resolveFilmSource([], null), embyFilmSource);
      expect(resolveFilmSource([0, 1], null), 1);
      expect(resolveFilmSource([0, 1], 0), 0);
      expect(resolveFilmSource([0, 1], embyFilmSource), embyFilmSource);
      expect(resolveFilmSource([0], 1), 0);
      expect(resolveFilmSource([], 1), embyFilmSource);
    },
  );
}
