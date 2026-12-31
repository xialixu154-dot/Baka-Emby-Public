import 'dart:async';

import 'package:baka/playback/engine/playback_controller.dart';
import 'package:baka/playback/data/cross_source_history.dart';
import 'package:media_kit/media_kit.dart';

import 'emby_client.dart';
import 'emby_history.dart';

class EmbySelection {
  EmbySelection(this.source);
  final EmbySource source;
  Map? audio, subtitle;
  bool off = false;
  ({String name, List<int> bytes})? phone;
}

/// One direct-play session. Never serialize credentials or the proxy URL.
class EmbyPlayback {
  EmbyPlayback(
    this.account,
    this.item,
    this.selection,
    this.history,
    this.start,
    this.notice, {
    this.crossResume,
    this.explicitResume = false,
  });
  final EmbyAccount account;
  final EmbyItem item;
  final EmbySelection selection;
  final EmbyHistory history;
  Duration start;
  final CrossSourceResume? crossResume;
  final bool explicitResume;
  bool shouldResume(bool rememberPosition) =>
      explicitResume || rememberPosition;
  Duration initialStart(bool rememberPosition) =>
      shouldResume(rememberPosition) ? start : Duration.zero;
  void setEffectiveStart(Duration position) => start = position;
  final void Function(String) notice;
  late final _client = EmbyClient(account.server, account.device);
  PlaybackController? _controller;
  bool _initialApplied = false;
  int _applyRevision = 0;
  EmbySource get source => selection.source;
  int _position = 0, _duration = 0;
  bool _started = false, _done = false;
  final _clock = Stopwatch();
  int _lastReport = 0;
  Future<void> _pending = Future.value();

  void attach(PlaybackController controller) {
    _controller?.timeline.removeListener(_tick);
    _controller?.videoOutput.removeListener(_outputChanged);
    _controller = controller;
    _applyRevision++;
    controller.timeline.addListener(_tick);
    controller.videoOutput.addListener(_outputChanged);
    _outputChanged();
  }

  void _outputChanged() {
    final current = _controller;
    if (current != null && !_initialApplied) unawaited(_apply(current));
  }

  Future<void> _apply(PlaybackController controller) async {
    final revision = ++_applyRevision;
    final generation = controller.mediaGeneration;
    final player = controller.videoOutput.value?.player;
    if (player == null) return;
    bool current() =>
        _controller == controller &&
        controller.mediaGeneration == generation &&
        revision == _applyRevision &&
        identical(controller.videoOutput.value?.player, player);
    final audio = selection.audio;
    final sub = selection.subtitle;
    if (audio == null &&
        sub == null &&
        selection.phone == null &&
        !selection.off) {
      if (current()) _initialApplied = true;
      return;
    }
    final embedded = sub != null && sub['IsExternal'] != true;
    // Emby indexes the whole file. mpv numbers each track type separately.
    bool ready(Tracks t) =>
        (audio == null ||
            t.audio.where((a) => int.tryParse(a.id) != null).length >=
                source.internal('Audio').length) &&
        (!embedded ||
            t.subtitle.where((s) => int.tryParse(s.id) != null).length >=
                source.internal('Subtitle').length) &&
        t.video.any((v) => int.tryParse(v.id) != null);
    try {
      final tracks = ready(player.state.tracks)
          ? player.state.tracks
          : await player.stream.tracks
                .firstWhere(ready)
                .timeout(const Duration(seconds: 20));
      if (!current()) return;
      if (audio != null) {
        final index = source.internal('Audio').indexOf(audio);
        await player.setAudioTrack(
          tracks.audio
              .where((t) => int.tryParse(t.id) != null)
              .elementAt(index),
        );
      }
      if (!current()) return;
      if (selection.off) {
        await player.setSubtitleTrack(SubtitleTrack.no());
      } else if (selection.phone case final file?) {
        await controller.mountLocalSubtitle(
          file.name,
          file.bytes.length,
          Stream.value(file.bytes),
          generation,
        );
      } else if (embedded) {
        final index = source.internal('Subtitle').indexOf(sub);
        await controller.selectSubtitle(
          tracks.subtitle
              .where((t) => int.tryParse(t.id) != null)
              .elementAt(index),
          generation,
        );
      } else if (sub != null) {
        await controller.mountServerSubtitle(
          controller.externalSubtitles.firstWhere(
            (t) => t.index == sub['Index'],
          ),
          generation,
        );
      }
      if (current()) _initialApplied = true;
    } catch (_) {
      if (current()) notice('无法应用所选轨道，请在播放器中检查。');
    }
  }

  void _tick() {
    final c = _controller!;
    final value = c.timeline.value;
    final ms = value.position.inMilliseconds;
    if (_done || ms <= 0 || (!_started && !c.core.value.playing)) return;
    if (!_started && ms + 1500 < start.inMilliseconds) return;
    _position = ms;
    // Persist the actually opened media's duration first. PlaybackInfo is
    // useful while loading, but may describe a different cut or stale value.
    final measured = value.duration.inMilliseconds;
    if (measured > 0) {
      _duration = measured;
    } else if (_duration <= 0) {
      _duration = source.duration > 0 ? source.duration : item.duration;
    }
    if (_started && c.core.value.playing && _clock.elapsedMilliseconds < 1000) {
      return;
    }
    _save(forceCanonical: !c.core.value.playing);
    if (!_started || (_lastReport - ms).abs() >= 10000) {
      _report(_started ? 'Progress' : '');
    }
    _started = true;
    _clock
      ..reset()
      ..start();
  }

  void _save({bool forceCanonical = false}) => history.record(
    item,
    source,
    _position,
    _duration,
    _done,
    forceCanonical: forceCanonical,
  );
  void _report(String event) {
    _lastReport = _position;
    final payload = {
      'ItemId': item.id,
      'MediaSourceId': source.id,
      'PlaySessionId': ?source.session,
      'PositionTicks': _position * 10000,
      'PlayMethod': 'DirectPlay',
      'CanSeek': true,
      'IsPaused': !(_controller?.core.value.playing ?? false),
    };
    _pending = _pending.then((_) async {
      try {
        await _client.report(account, payload, event);
      } catch (_) {
        notice('Emby 进度上报失败，已保留本机记录。');
      }
    });
  }

  void complete() {
    if (!_started) return;
    _done = true;
    if (_duration > 0) _position = _duration;
    _save(forceCanonical: true);
  }

  void detach() {
    _controller?.timeline.removeListener(_tick);
    _controller?.videoOutput.removeListener(_outputChanged);
    _applyRevision++;
    if (_started) {
      _save(forceCanonical: true);
      _report('Stopped');
      _pending.whenComplete(_client.close);
    }
    _controller = null;
  }
}
