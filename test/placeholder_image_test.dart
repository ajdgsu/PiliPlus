import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/utils/storage.dart';
import 'package:hive_ce/hive.dart';

import 'package:PiliPlus/common/widgets/gesture/image_horizontal_drag_gesture_recognizer.dart';
import 'package:PiliPlus/common/widgets/image_viewer/image.dart' as viewer;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Frame extends ImageProvider<_Frame> {
  final result = Completer<ImageInfo>();

  @override
  Future<_Frame> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_Frame key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(result.future);
}

void main() {
  late Directory temp;
  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('pili-image-');
    Hive.init(temp.path);
    GStorage.setting = await Hive.openBox('setting');
  });
  tearDownAll(() async {
    await Hive.close();
    await temp.delete(recursive: true);
  });

  testWidgets(
    'async placeholder follows provider changes and yields to main image',
    (tester) async {
      final tap = DoubleTapGestureRecognizer();
      final drag = ImageHorizontalDragGestureRecognizer();
      addTearDown(tap.dispose);
      addTearDown(drag.dispose);
      final main = _Frame(),
          old = _Frame(),
          current = _Frame(),
          next = _Frame();
      Future<void> show(_Frame source, _Frame placeholder) => tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: viewer.Image(
            image: source,
            placeholder: placeholder,
            gaplessPlayback: true,
            minScale: 1,
            maxScale: 3,
            containerSize: const Size(800, 600),
            onDragStart: null,
            onDragUpdate: null,
            onDragEnd: null,
            onChangePage: null,
            doubleTapGestureRecognizer: tap,
            horizontalDragGestureRecognizer: drag,
          ),
        ),
      );
      int? width() =>
          tester.widget<RawImage>(find.byType(RawImage)).image?.width;
      Future<void> deliver(_Frame frame, int size) async {
        frame.result.complete(
          ImageInfo(
            image: (await tester.runAsync(() => createTestImage(width: size)))!,
          ),
        );
        await tester.pump();
        await tester.pump();
      }

      await show(main, old);
      await show(main, current);
      await deliver(old, 10);
      expect(width(), isNull);
      await deliver(current, 20);
      expect(width(), 20);
      await deliver(main, 30);
      expect(width(), 30);
      await show(next, current);
      expect(width(), 30);
      await deliver(next, 40);
      expect(width(), 40);
    },
  );
}
