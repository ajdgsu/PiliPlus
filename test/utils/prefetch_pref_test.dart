import 'dart:io';

import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_config.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-prefetch-pref-');
    Hive.init(tempDir.path);
    GStorage.setting = await Hive.openBox('setting');
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test('imported double values are read as int', () async {
    await GStorage.setting.put(SettingBoxKey.prefetchThreads, 4.0);
    await GStorage.setting.put(SettingBoxKey.prefetchMinSpeed, 200.0);
    await GStorage.setting.put(SettingBoxKey.prefetchCooldown, 5.0);
    expect(Pref.prefetchThreads, 4);
    expect(Pref.prefetchMinSpeed, 200);
    expect(Pref.prefetchCooldown, 5);
  });

  test('imported int values are read as double', () async {
    await GStorage.setting.put(SettingBoxKey.prefetchMinChunk, 1);
    expect(Pref.prefetchMinChunk, 1.0);
    expect(PrefetchConfig.fromPrefs().minChunkBytes, 0x100000);
  });

  test('unparsable values fall back to the default', () async {
    await GStorage.setting.put(SettingBoxKey.prefetchThreads, 'abc');
    await GStorage.setting.put(SettingBoxKey.prefetchMinChunk, 'abc');
    expect(Pref.prefetchThreads, 4);
    expect(Pref.prefetchMinChunk, 1.0);
  });
}
