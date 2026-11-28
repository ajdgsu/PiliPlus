import 'dart:io';

import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-import-');
    Hive.init(tempDir.path);
    GStorage.setting = await Hive.openBox('setting');
    GStorage.video = await Hive.openBox('video');
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test('a missing box node throws before clearing', () async {
    await GStorage.setting.put('keep', 1);
    await GStorage.video.put('keep', 2);
    expect(
      () => GStorage.importAllJsonSettings({'setting': <String, dynamic>{}}),
      throwsArgumentError,
    );
    expect(GStorage.setting.get('keep'), 1);
    expect(GStorage.video.get('keep'), 2);
  });

  test('a well formed payload replaces both boxes', () async {
    await GStorage.importAllJsonSettings({
      'setting': {'a': 1},
      'video': {'b': 2},
    });
    expect(GStorage.setting.get('a'), 1);
    expect(GStorage.video.get('b'), 2);
    expect(GStorage.setting.get('keep'), isNull);
  });
}
