import 'dart:convert';
import 'dart:io';

import 'package:baka/services/frame_export/recipe.dart';

Map inspect(String path) {
  final r = Process.runSync('ffprobe', [
    '-v',
    'error',
    '-count_frames',
    '-show_streams',
    '-show_format',
    '-of',
    'json',
    path,
  ]);
  if (r.exitCode != 0) throw StateError(r.stderr);
  return jsonDecode(r.stdout);
}

void main(List<String> args) {
  final info = inspect(args[0]);
  final streams = info['streams'] as List;
  final video = streams.firstWhere((s) => s['codec_type'] == 'video');
  final fps = doubledRate(video['avg_frame_rate'], video['r_frame_rate'])!;
  final encoded = inspect(args[1])['streams'].first;
  if (!anvilCandidate(video, info['format']) ||
      !validAnvilOutput(
        int.parse(video['nb_read_frames']),
        int.parse(encoded['nb_read_frames']),
        fps,
        double.parse(info['format']['duration']),
      )) {
    throw StateError('invalid input or compressed frame count: $video');
  }
  final timer = Stopwatch()..start();
  final r = Process.runSync(
    'ffmpeg',
    anvilMux(args[0], args[1], args[2], streams),
  );
  if (r.exitCode != 0) throw StateError(r.stderr);
  print('remuxMs=${timer.elapsedMilliseconds}');
  final intermediate = File(args[1]).lengthSync();
  final result = File(args[2]).lengthSync();
  print(
    'intermediateBytes=$intermediate finalBytes=$result peakBytes=${intermediate + result} estimatedPublishBytes=${2 * result}',
  );
  final output = inspect(args[2]);
  for (final track in output['streams']) {
    print(
      "${track['codec_name']} ${track['nb_read_frames']} ${track['avg_frame_rate']} start=${track['start_time']}",
    );
  }
  print("duration=${output['format']['duration']}");
}
