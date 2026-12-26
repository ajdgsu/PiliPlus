import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

int _nowInSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

LoginAccount _account({Set<AccountType>? type, int? expiresIn}) => LoginAccount(
  cookieJar: BiliCookieJar.fromJson({
    'DedeUserID': '123',
    'bili_jct': 'old-csrf',
    'SESSDATA': 'old-session',
  }),
  buvid: 'test-device',
  accessKey: 'old-access-key',
  refresh: 'old-refresh-token',
  type: type,
  expiresIn: expiresIn,
);

Map<String, dynamic> _validRefreshResponse() => {
  'status': 0,
  'cookie_info': {
    'cookies': [
      {'name': 'SESSDATA', 'value': 'new-session'},
      {'name': 'bili_jct', 'value': 'new-csrf'},
      {'name': 'DedeUserID', 'value': '123'},
      {'name': 'DedeUserID__ckMd5', 'value': 'new-md5'},
      {'name': 'sid', 'value': 'new-sid'},
    ],
  },
  'token_info': {
    'access_token': 'new-access-key',
    'refresh_token': 'new-refresh-token',
    'expires_in': 86400 * 30,
  },
};

void main() {
  late Directory tempDir;
  late List<Account> webCookieCalls;
  late List<String> warnings;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-refresh-test-');
    Hive.init(tempDir.path);
    GStorage.regAdapter();
    GStorage.setting = await Hive.openBox('setting');
    GStorage.video = await Hive.openBox('video');
    GStorage.localCache = await Hive.openBox('localCache');
    Accounts.account = await Hive.openBox<LoginAccount>('account');
  });

  setUp(() async {
    await Accounts.account.clear();
    AccountRefreshHooks.reset();
    AccountRefreshHooks.currentMain = () => const NoAccount();
    webCookieCalls = [];
    AccountRefreshHooks.setWebCookie = (account) async {
      webCookieCalls.add(account);
    };
    AccountRefreshHooks.oauthInfo = (_) async =>
        throw StateError('unexpected oauthInfo');
    AccountRefreshHooks.refreshToken = (_) async =>
        throw StateError('unexpected refreshToken');
    AccountRefreshHooks.confirmRefresh = (_, _) async =>
        throw StateError('unexpected confirmRefresh');
    warnings = [];
    LoginAccount.resetRefreshDiagnostics();
    LoginAccount.setRefreshDiagnosticsWriter(warnings.add);
  });

  tearDown(() {
    AccountRefreshHooks.reset();
    LoginAccount.resetRefreshDiagnostics();
  });

  tearDownAll(() async {
    await GStorage.setting.close();
    await GStorage.video.close();
    await GStorage.localCache.close();
    await Accounts.account.close();
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test(
    'refresh updates cached csrf and grpc headers and persists state',
    () async {
      final account = _account(type: {AccountType.main});
      await account.onChange();
      expect(account.csrf, 'old-csrf');
      expect(
        account.grpcHeaders['authorization'],
        'identify_v1 old-access-key',
      );

      AccountRefreshHooks.currentMain = () => account;
      AccountRefreshHooks.oauthInfo = (_) async =>
          const Success<Map>(<String, dynamic>{'expires_in': 0});
      AccountRefreshHooks.refreshToken = (_) async =>
          Success<Map>(_validRefreshResponse());
      AccountRefreshHooks.confirmRefresh = (_, session) async {
        expect(session, 'new-session');
        return const Success(null);
      };

      await account.refreshTokenIfNeeded();

      expect(account.accessKey, 'new-access-key');
      expect(account.refresh, 'new-refresh-token');
      expect(account.expiresIn, greaterThan(_nowInSeconds()));
      expect(account.csrf, 'new-csrf');
      expect(
        account.grpcHeaders['authorization'],
        'identify_v1 new-access-key',
      );
      expect(account.cookieJar.toJson()['SESSDATA'], 'new-session');
      expect(account.cookieJar.toJson()['bili_jct'], 'new-csrf');
      expect(account.cookieJar.toJson()['b_nut'], isNotEmpty);
      expect(webCookieCalls.length, 1);
      expect(identical(webCookieCalls.single, account), isTrue);

      await Accounts.account.flush();
      await File(Accounts.account.path!).copy('${tempDir.path}/snapshot.hive');
      final snapshot = await Hive.openBox<LoginAccount>('snapshot');
      addTearDown(snapshot.close);
      final stored = snapshot.get('123')!;
      expect(stored.accessKey, 'new-access-key');
      expect(stored.refresh, 'new-refresh-token');
      expect(stored.csrf, 'new-csrf');
      expect(stored.expiresIn, account.expiresIn);
    },
  );

  test(
    'late refresh response after delete does not write Hive or WebView',
    () async {
      final account = _account(
        type: {AccountType.main},
        expiresIn: _nowInSeconds() - 10,
      );
      await account.onChange();
      AccountRefreshHooks.currentMain = () => account;
      final responseCompleter = Completer<LoadingState<Map>>();
      AccountRefreshHooks.refreshToken = (_) => responseCompleter.future;
      var confirmCalled = false;
      AccountRefreshHooks.confirmRefresh = (_, _) async {
        confirmCalled = true;
        return const Success(null);
      };

      final refreshFuture = account.refreshTokenIfNeeded();
      await Future<void>.delayed(Duration.zero);
      await account.delete();
      responseCompleter.complete(Success<Map>(_validRefreshResponse()));
      await refreshFuture;

      expect(Accounts.account.containsKey('123'), isFalse);
      expect(account.accessKey, 'old-access-key');
      expect(account.refresh, 'old-refresh-token');
      expect(account.cookieJar.toJson()['SESSDATA'], isNull);
      expect(confirmCalled, isFalse);
      expect(webCookieCalls, isEmpty);
    },
  );

  test('delete during confirm prevents commit and WebView sync', () async {
    final account = _account(
      type: {AccountType.main},
      expiresIn: _nowInSeconds() - 10,
    );
    await account.onChange();
    AccountRefreshHooks.currentMain = () => account;
    final confirmCompleter = Completer<LoadingState<void>>();
    AccountRefreshHooks.refreshToken = (_) async =>
        Success<Map>(_validRefreshResponse());
    AccountRefreshHooks.confirmRefresh = (_, _) => confirmCompleter.future;

    final refreshFuture = account.refreshTokenIfNeeded();
    await Future<void>.delayed(Duration.zero);
    await account.delete();
    confirmCompleter.complete(const Success(null));
    await refreshFuture;

    expect(Accounts.account.containsKey('123'), isFalse);
    expect(account.accessKey, 'old-access-key');
    expect(account.refresh, 'old-refresh-token');
    expect(account.cookieJar.toJson()['SESSDATA'], isNull);
    expect(webCookieCalls, isEmpty);
  });

  test('late refresh response after clear does not write back', () async {
    final account = _account(
      type: {AccountType.main},
      expiresIn: _nowInSeconds() - 10,
    );
    await account.onChange();
    AccountRefreshHooks.currentMain = () => account;
    final responseCompleter = Completer<LoadingState<Map>>();
    AccountRefreshHooks.refreshToken = (_) => responseCompleter.future;
    AccountRefreshHooks.confirmRefresh = (_, _) async => const Success(null);

    final refreshFuture = account.refreshTokenIfNeeded();
    await Future<void>.delayed(Duration.zero);
    await Accounts.account.clear();
    responseCompleter.complete(Success<Map>(_validRefreshResponse()));
    await refreshFuture;

    expect(Accounts.account.containsKey('123'), isFalse);
    expect(account.accessKey, 'old-access-key');
    expect(account.refresh, 'old-refresh-token');
    expect(account.csrf, 'old-csrf');
    expect(account.cookieJar.toJson()['SESSDATA'], 'old-session');
    expect(webCookieCalls, isEmpty);
  });

  test('invalidate during in-flight refresh discards the response', () async {
    final account = _account(
      type: {AccountType.main},
      expiresIn: _nowInSeconds() - 10,
    );
    await account.onChange();
    AccountRefreshHooks.currentMain = () => account;
    final responseCompleter = Completer<LoadingState<Map>>();
    AccountRefreshHooks.refreshToken = (_) => responseCompleter.future;
    AccountRefreshHooks.confirmRefresh = (_, _) async => const Success(null);

    final refreshFuture = account.refreshTokenIfNeeded();
    await Future<void>.delayed(Duration.zero);
    account.invalidate();
    responseCompleter.complete(Success<Map>(_validRefreshResponse()));
    await refreshFuture;

    expect(account.accessKey, 'old-access-key');
    expect(account.refresh, 'old-refresh-token');
    expect(account.csrf, 'old-csrf');
    expect(account.cookieJar.toJson()['SESSDATA'], 'old-session');
    expect(Accounts.account.get('123')!.accessKey, 'old-access-key');
    expect(webCookieCalls, isEmpty);
  });

  test(
    'late refresh from replaced same-mid account does not overwrite',
    () async {
      final oldAccount = _account(
        type: {AccountType.main},
        expiresIn: _nowInSeconds() - 10,
      );
      await oldAccount.onChange();
      AccountRefreshHooks.currentMain = () => oldAccount;
      final responseCompleter = Completer<LoadingState<Map>>();
      AccountRefreshHooks.refreshToken = (_) => responseCompleter.future;
      AccountRefreshHooks.confirmRefresh = (_, _) async => const Success(null);

      final refreshFuture = oldAccount.refreshTokenIfNeeded();
      await Future<void>.delayed(Duration.zero);

      final newAccount = LoginAccount(
        buvid: 'test-device',
        cookieJar: BiliCookieJar.fromJson({
          'DedeUserID': '123',
          'bili_jct': 'new-login-csrf',
          'SESSDATA': 'new-login-session',
        }),
        accessKey: 'new-login-access-key',
        refresh: 'new-login-refresh',
        type: {AccountType.main},
      );
      await newAccount.onChange();

      responseCompleter.complete(Success<Map>(_validRefreshResponse()));
      await refreshFuture;

      expect(identical(Accounts.account.get('123'), newAccount), isTrue);
      expect(newAccount.accessKey, 'new-login-access-key');
      expect(newAccount.csrf, 'new-login-csrf');
      expect(oldAccount.accessKey, 'old-access-key');
      expect(oldAccount.refresh, 'old-refresh-token');
      expect(webCookieCalls, isEmpty);
    },
  );

  test(
    'refresh does not sync WebView when account is not current main',
    () async {
      final account = _account(
        type: {AccountType.main},
        expiresIn: _nowInSeconds() - 10,
      );
      await account.onChange();
      AccountRefreshHooks.currentMain = () => const NoAccount();
      AccountRefreshHooks.refreshToken = (_) async =>
          Success<Map>(_validRefreshResponse());
      AccountRefreshHooks.confirmRefresh = (_, _) async => const Success(null);

      await account.refreshTokenIfNeeded();

      expect(account.accessKey, 'new-access-key');
      expect(Accounts.account.get('123')!.accessKey, 'new-access-key');
      expect(webCookieCalls, isEmpty);
    },
  );

  test(
    'invalid refresh response is rejected before commit and rate limited',
    () async {
      final account = _account(expiresIn: _nowInSeconds() - 10);
      await account.onChange();
      var confirmCalled = false;
      AccountRefreshHooks.refreshToken = (_) async => const Success<Map>(
        <String, dynamic>{
          'status': 0,
          'cookie_info': {
            'cookies': [
              {'name': 'SESSDATA', 'value': 'leaked-session'},
              {'name': 'bili_jct', 'value': 42},
            ],
          },
          'token_info': {
            'access_token': 'leaked-access-key',
            'refresh_token': 'leaked-refresh-token',
            'expires_in': 3600,
          },
        },
      );
      AccountRefreshHooks.confirmRefresh = (_, _) async {
        confirmCalled = true;
        return const Success(null);
      };

      await account.refreshTokenIfNeeded();
      await account.refreshTokenIfNeeded();

      expect(confirmCalled, isFalse);
      expect(account.accessKey, 'old-access-key');
      expect(account.refresh, 'old-refresh-token');
      expect(account.csrf, 'old-csrf');
      expect(account.cookieJar.toJson()['SESSDATA'], 'old-session');
      expect(Accounts.account.get('123')!.accessKey, 'old-access-key');
      expect(warnings.length, 1);
      expect(
        warnings.single,
        contains(
          'AI-DEGRADED: step=account-refresh '
          'reason=invalid-refresh-response '
          'impact=refresh-not-committed recover=',
        ),
      );
      expect(warnings.single, isNot(contains('leaked')));
      expect(warnings.single, isNot(contains('old-access-key')));
      expect(warnings.single, isNot(contains('old-refresh-token')));
      expect(warnings.single, isNot(contains('old-csrf')));
      expect(warnings.single, isNot(contains('old-session')));

      LoginAccount.flushRefreshDiagnostics();
      expect(warnings.length, 2);
      expect(
        warnings.last,
        contains('AI-DEGRADED: step=account-refresh reason=summary'),
      );
      expect(
        warnings.last,
        contains('invalid-refresh-response.refresh-not-committed=2'),
      );
    },
  );

  test('refresh Error result is reported without message leakage', () async {
    final account = _account(expiresIn: _nowInSeconds() - 10);
    await account.onChange();
    AccountRefreshHooks.refreshToken = (_) async =>
        const Error('leaked-refresh-token');

    await account.refreshTokenIfNeeded();

    expect(account.accessKey, 'old-access-key');
    expect(Accounts.account.get('123')!.accessKey, 'old-access-key');
    expect(warnings.length, 1);
    expect(warnings.single, contains('reason=refresh-token-failed'));
    expect(warnings.single, isNot(contains('leaked')));
  });

  test(
    'refresh exceptions are caught and reported without credentials',
    () async {
      final account = _account(expiresIn: _nowInSeconds() - 10);
      await account.onChange();
      AccountRefreshHooks.refreshToken = (_) => Future.error(
        StateError('leaked-refresh-token old-access-key old-session old-csrf'),
      );

      await account.refreshTokenIfNeeded();

      expect(account.accessKey, 'old-access-key');
      expect(account.refresh, 'old-refresh-token');
      expect(Accounts.account.get('123')!.accessKey, 'old-access-key');
      expect(warnings.length, 1);
      expect(
        warnings.single,
        contains(
          'AI-DEGRADED: step=account-refresh '
          'reason=refresh-exception impact=refresh-aborted recover=',
        ),
      );
      expect(warnings.single, isNot(contains('leaked')));
      expect(warnings.single, isNot(contains('old-access-key')));
      expect(warnings.single, isNot(contains('old-refresh-token')));
      expect(warnings.single, isNot(contains('old-csrf')));
      expect(warnings.single, isNot(contains('old-session')));
    },
  );

  test('invalid oauth response is not committed', () async {
    final account = _account();
    await account.onChange();
    AccountRefreshHooks.oauthInfo = (_) async =>
        const Success<Map>(<String, dynamic>{'expires_in': 'bad'});

    await account.refreshTokenIfNeeded();

    expect(account.expiresIn, isNull);
    expect(Accounts.account.get('123')!.expiresIn, isNull);
    expect(warnings.length, 1);
    expect(warnings.single, contains('reason=invalid-oauth-response'));
  });

  test('new login account gets buvid3 cookie', () {
    final account = _account();
    final buvid3 = account.cookieJar.toJson()['buvid3'];
    expect(buvid3, isNotNull);
    expect(buvid3, isNotEmpty);
  });
}
