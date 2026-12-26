import 'package:PiliPlus/common/widgets/sliver/trending_header.dart';
import 'package:PiliPlus/pages/video/widgets/video_layout.dart';
import 'package:PiliPlus/pages/video/widgets/video_layout_constraints.dart';
import 'package:PiliPlus/plugin/pl_player/widgets/screenshot_layout.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('ultrawide video leaves no negative space below the player', (
    tester,
  ) async {
    const player = Key('player');
    const intro = Key('intro');
    const body = Key('body');

    Widget layout(double width, {bool fullScreen = false}) => Center(
      child: SizedBox(
        width: width,
        height: 300,
        child: VideoLayout(
          layoutType: VideoLayoutType.HLH,
          appBar: const SizedBox(),
          player: const SizedBox(key: player),
          body: const SizedBox(key: body),
          intro: const SizedBox(key: intro),
          padding: const EdgeInsets.only(top: 24),
          isVertical: false,
          isPortrait: false,
          isFullScreen: fullScreen,
        ),
      ),
    );

    await tester.binding.setSurfaceSize(const Size(1600, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(layout(800));
    expect(tester.getSize(find.byKey(player)).height, 225);
    expect(tester.getSize(find.byKey(intro)).height, 51);

    await tester.pumpWidget(layout(1600));
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byKey(player)).height, 276);
    expect(tester.getSize(find.byKey(intro)).height, 0);
    expect(tester.getSize(find.byKey(body)).height, 276);

    await tester.pumpWidget(layout(1600, fullScreen: true));
    expect(tester.getSize(find.byKey(player)), const Size(1600, 300));
  });

  testWidgets('screenshot taps stop at the image edges', (tester) async {
    const image = Key('image');
    var saves = 0;
    await tester.pumpWidget(
      Center(
        child: SizedBox(
          width: 300,
          height: 200,
          child: GestureDetector(
            onTap: () => saves++,
            child: const ScreenshotLayout(
              color: Color(0xFFFFFFFF),
              child: SizedBox(height: 80, child: RawImage(key: image)),
            ),
          ),
        ),
      ),
    );

    final rect = tester.getRect(find.byKey(image));
    final x = rect.center.dx;
    await tester.tapAt(Offset(x, rect.bottom - 1));
    await tester.tapAt(Offset(x, rect.top));
    expect(saves, 2);

    await tester.tapAt(Offset(x, rect.bottom));
    await tester.tapAt(Offset(x, rect.bottom + 10));
    await tester.tapAt(Offset(x, rect.top - 1));
    await tester.tapAt(Offset(rect.right, rect.center.dy));
    expect(saves, 2);
  });

  for (final extent in [60.0, 80.0, 120.0]) {
    testWidgets('trending header scroll ratio for extent $extent', (
      tester,
    ) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final ratios = <double>[];
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: CustomScrollView(
            controller: controller,
            slivers: [
              TrendingHeader(
                offset: 80,
                onScrollRatioChanged: ratios.add,
                child: SizedBox(height: extent),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 1000)),
            ],
          ),
        ),
      );
      expect(ratios, [0.0]);

      controller.jumpTo(20);
      await tester.pump();
      expect(ratios.last, extent <= 80 ? 1.0 : 0.5);

      controller.jumpTo(50);
      await tester.pump();
      expect(ratios.last, 1.0);

      controller.jumpTo(0);
      await tester.pump();
      expect(ratios.last, 0.0);
    });
  }
}
