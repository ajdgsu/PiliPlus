import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/refresh.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

class _Transport implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  bool timeout = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (timeout) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.sendTimeout,
      );
    }
    return ResponseBody.fromString(
      '{"code":0,"data":{}}',
      200,
      headers: {
        'content-type': ['application/json'],
        'set-cookie': ['bili_jct=unconfirmed; Domain=.bilibili.com; Path=/'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('all refresh calls stay on the target account without committing response cookies', () async {
    final temp = await Directory.systemTemp.createTemp('pili-http-');
    addTearDown(() async {
      await Hive.close();
      await temp.delete(recursive: true);
    });
    Hive.init(temp.path);
    GStorage.setting = await Hive.openBox('setting');
    final account = LoginAccount(
      cookieJar: BiliCookieJar.fromJson({
        'DedeUserID': '123',
        'bili_jct': 'original',
      }),
      accessKey: 'test-access',
      refresh: 'test-refresh',
      buvid: 'test-device',
    );
    final transport = _Transport();
    Request();
    Request.dio
      ..httpClientAdapter = transport
      ..interceptors.add(AccountManager());
    addTearDown(() => Request.dio.close(force: true));
    final logs = <String>[];
    await runZoned(
      () async {
        expect((await RefreshHttp.oauthInfo(account)).isSuccess, isTrue);
        expect((await RefreshHttp.refreshToken(account)).isSuccess, isTrue);
        expect(
          (await RefreshHttp.confirmRefresh(
            account,
            session: 'test-session',
          )).isSuccess,
          isTrue,
        );
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => logs.add(line),
      ),
    );
    expect(transport.requests, hasLength(3));
    for (final request in transport.requests) {
      expect(request.extra['account'], same(account));
      expect(request.headers['x-bili-mid'], '123');
      expect(request.followRedirects, isFalse);
      expect(request.isAccountRefresh, isTrue);
    }
    expect(account.csrf, 'original');
    transport.timeout = true;
    expect((await RefreshHttp.refreshToken(account)).isSuccess, isFalse);
    expect(
      (await RefreshHttp.confirmRefresh(
        account,
        session: 'test-session',
      )).isSuccess,
      isFalse,
    );
    expect(transport.requests, hasLength(5));
    expect(logs.join(), isNot(contains('test-access')));
    expect(logs.join(), isNot(contains('test-session')));
  });
}
