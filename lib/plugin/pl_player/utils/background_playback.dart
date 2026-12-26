import 'dart:io';

import 'package:flutter/widgets.dart';

/// Shared by all views of the same player. A transient loss of focus is not
/// a background transition, and paused → detached is only one transition.
class BackgroundPlayback {
  bool _background = false;
  bool get isBackground => _background;
  bool get canPlayInBackground => !_background || _continuePlaying;
  bool _continuePlaying = false;
  bool? _playingWhenLeaving;
  int? _leavingGeneration;
  int? _resumeGeneration;
  Future<bool>? _reset;
  static final _reported = <String>{};

  bool allowAutoplay(int generation, bool requested) {
    if (!_background || _continuePlaying || !requested) return requested;
    _resumeGeneration = generation;
    return false;
  }

  Future<bool> _run(String step, Future<void> Function() action) async {
    try {
      await action();
      return true;
    } catch (_) {
      if (_reported.add(step)) {
        stderr.writeln(
          'AI-DEGRADED: step=background-$step reason=player-error impact=playback-interrupted recover=reopen-video',
        );
      }
      return false;
    }
  }

  Future<void> handle(
    AppLifecycleState state, {
    required bool playing,
    required bool completed,
    required bool continuePlaying,
    required int Function() generation,
    required Future<void> Function(bool autoplay) reset,
    required Future<void> Function() play,
  }) async {
    switch (state) {
      case .inactive:
        if (!_background && _leavingGeneration != generation()) {
          _leavingGeneration = generation();
          _playingWhenLeaving = playing;
        }
      case .hidden:
        return;
      case .paused:
      case .detached:
        if (_background) return;
        _background = true;
        _continuePlaying = continuePlaying;
        final wasPlaying = _leavingGeneration == generation()
            ? _playingWhenLeaving!
            : playing;
        _leavingGeneration = null;
        if (completed) {
          _resumeGeneration = null;
          return;
        }
        if (_resumeGeneration == generation()) return;
        final autoplay = continuePlaying && wasPlaying;
        final pending = _reset = _run('reset', () => reset(autoplay));
        final gen = generation();
        _resumeGeneration = !autoplay && wasPlaying ? gen : null;
        if (!await pending &&
            identical(_reset, pending) &&
            _resumeGeneration == gen) {
          _resumeGeneration = null;
        }
      case .resumed:
        _leavingGeneration = null;
        if (!_background) return;
        _background = false;
        final gen = _resumeGeneration;
        if (gen == null) return;
        await _reset;
        if (_background || _resumeGeneration != gen) return;
        _resumeGeneration = null;
        if (generation() == gen) await _run('resume', play);
    }
  }
}
