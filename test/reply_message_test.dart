import 'dart:io';

import 'package:PiliPlus/common/widgets/text_more/text_more.dart';
import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/pages/video/reply/widgets/reply_item_grpc.dart';
import 'package:dio/dio.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late Directory temp;
  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('pili-reply-');
    Hive.init(temp.path);
    GStorage.setting = await Hive.openBox('setting');
    await GStorage.setting.put(SettingBoxKey.horizontalScreen, false);
    GStorage.localCache = await Hive.openBox('localCache');
    GStorage.video = await Hive.openBox('video');
    // The like button initializes an anonymous account on first build.
    Request();
    Request.dio.interceptors.insert(
      0,
      InterceptorsWrapper(
        onRequest: (options, handler) {
          handler.resolve(
            Response(
              requestOptions: options,
              data: const {
                'code': 0,
                'data': {'b_3': 'test3', 'b_4': 'test4'},
              },
            ),
          );
        },
      ),
    );
  });
  tearDownAll(() async {
    Request.dio.close(force: true);
    await Hive.close();
    await temp.delete(recursive: true);
  });

  testWidgets('reply uses the selected translation and configured line limit', (
    tester,
  ) async {
    final item = ReplyInfo(
      content: Content(message: 'original'),
      translatedContent: Content(message: 'translated'),
      replyControl: ReplyControl(
        translationSwitch: .TRANSLATION_SWITCH_SHOW_TRANSLATION,
      ),
    );
    Future<void> show(int? limit) async {
      ReplyItemGrpc.replyLengthLimit = limit;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ReplyItemGrpc(replyItem: item, replyLevel: 1)),
        ),
      );
    }

    TextMore body() => tester.widget<TextMore>(find.byType(TextMore));
    await show(3);
    await tester.pump(Duration.zero);
    expect(body().maxLines, 3);
    expect(body().textSpan!.toPlainText(), 'original');
    await tester.tap(find.text('翻译'));
    await tester.pump();
    expect(body().textSpan!.toPlainText(), 'translated');
    await tester.tap(find.text('原文'));
    await tester.pump();
    expect(body().textSpan!.toPlainText(), 'original');
    await show(null);
    expect(body().maxLines, isNull);
  });
}
