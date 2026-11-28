import 'dart:io';

import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-buffer-pref-');
    Hive.init(tempDir.path);
    GStorage.setting = await Hive.openBox('setting');
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test('negative and NaN buffer values are sanitized', () async {
    await GStorage.setting.put(SettingBoxKey.bufferSize, -1);
    await GStorage.setting.put(SettingBoxKey.bufferSec, 'NaN');
    await GStorage.setting.put(SettingBoxKey.liveBufferSize, 0);
    expect(Pref.bufferSize, 0.0);
    expect(Pref.bufferSec, 16.0);
    expect(Pref.initBuffer()['demuxer-max-bytes'], '0');
    expect(Pref.initLiveBuffer()['demuxer-max-bytes'], '0');
  });

  test('imported double values are read as int', () async {
    await GStorage.setting.put(SettingBoxKey.defaultVideoQa, 116.0);
    await GStorage.setting.put(SettingBoxKey.defaultHomePage, 2.0);
    expect(Pref.defaultVideoQa, 116);
    expect(Pref.defaultHomePageIndex, 2);
  });
}
