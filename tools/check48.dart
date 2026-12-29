import 'dart:io';
import '../lib/services/frame_export/recipe.dart';

Future<void> main(List<String> args) async {
  final p = await Process.start(
    'ffmpeg',
    interpolate(args[0], args[1], double.parse(args[2])),
    mode: ProcessStartMode.inheritStdio,
  );
  exitCode = await p.exitCode;
}
