import 'dart:async';

import 'package:PiliPlus/plugin/pl_player/utils/background_playback.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late BackgroundPlayback lifecycle;
  late List<String> events;
  late int generation;
  Completer<void>? pending;

  setUp(() {
    lifecycle = BackgroundPlayback();
    events = [];
    generation = 0;
    pending = null;
  });

  Future<void> send(
    AppLifecycleState state, {
    bool playing = true,
    bool completed = false,
    bool background = false,
    bool pendingAutoplay = false,
  }) => lifecycle.handle(
    state,
    playing: playing || pendingAutoplay,
    completed: completed,
    continuePlaying: background,
    generation: () => generation,
    reset: (autoplay) async {
      generation++;
      events.add('reset:$autoplay');
      await pending?.future;
    },
    play: () async => events.add('play'),
  );

  test('focus loss alone does not reset or resume', () async {
    await send(.inactive);
    await send(.resumed);
    expect(events, isEmpty);
  });

  test(
    'reset on entry, once, even when focus loss already paused audio',
    () async {
      await send(.inactive);
      final entering = send(.paused, playing: false);
      expect(events, ['reset:false']);
      await entering;
      await send(.paused);
      await send(.detached);
      await send(.inactive, playing: false);
      await send(.resumed, playing: false);
      await send(.resumed);
      expect(events, ['reset:false', 'play']);
    },
  );

  test(
    'quick return waits for reset and cannot start a replacement source',
    () async {
      pending = Completer<void>();
      final entering = send(.paused);
      final leaving = send(.resumed);
      expect(events, ['reset:false']);
      generation++;
      pending!.complete();
      await Future.wait([entering, leaving]);
      expect(events, ['reset:false']);
    },
  );

  test('a second background transition cancels the pending resume', () async {
    pending = Completer<void>();
    final entering = send(.paused);
    final leaving = send(.resumed);
    await send(.paused, playing: false);
    pending!.complete();
    await Future.wait([entering, leaving]);
    expect(events, ['reset:false']);
    await send(.resumed);
    expect(events, ['reset:false', 'play']);
  });

  test(
    'manual pause stays paused, completed playback stays finished',
    () async {
      await send(.paused, playing: false);
      await send(.resumed, playing: false);
      await send(.paused, completed: true);
      await send(.resumed);
      expect(events, ['reset:false']);
    },
  );

  test(
    'background playback restarts immediately without a second open',
    () async {
      await send(.paused, background: true);
      expect(events, ['reset:true']);
      await send(.resumed, background: true);
      expect(events, ['reset:true']);
    },
  );

  test('focus pause does not cancel background playback', () async {
    await send(.inactive);
    await send(.paused, playing: false, background: true);
    expect(events, ['reset:true']);
  });

  test(
    'new source autoplay waits for foreground, preload stays paused',
    () async {
      await send(.paused, playing: false);
      expect(lifecycle.allowAutoplay(++generation, false), isFalse);
      await send(.resumed);
      expect(events, ['reset:false']);
      await send(.paused, playing: false);
      expect(lifecycle.allowAutoplay(++generation, true), isFalse);
      await send(.resumed);
      expect(events, ['reset:false', 'reset:false', 'play']);
    },
  );

  test('failed reset cannot poison the next transition', () async {
    pending = Completer<void>();
    final entering = send(.paused);
    final leaving = send(.resumed);
    pending!.completeError(StateError('reset failed'));
    await Future.wait([entering, leaving]);
    pending = null;
    await send(.paused);
    await send(.resumed);
    expect(events, ['reset:false', 'reset:false', 'play']);
  });

  test(
    'stalled playback with pending autoplay resumes after a short switch',
    () async {
      await send(.paused, playing: false, pendingAutoplay: true);
      await send(.resumed, playing: false);
      expect(events, ['reset:false', 'play']);
    },
  );
}
