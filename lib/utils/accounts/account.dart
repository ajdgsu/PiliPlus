// ignore_for_file: non_constant_identifier_names

import 'dart:io' show stderr;

import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/refresh.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/grpc_headers.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/login_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart' show Options;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive_ce/hive.dart';

sealed class Account {
  Map<String, dynamic>? toJson() => null;

  Future<void>? onChange() => null;

  Set<AccountType> get type => const {};

  bool get activated => false;

  set activated(bool value) => throw UnimplementedError();

  String? get accessKey => throw UnimplementedError();

  DefaultCookieJar get cookieJar => throw UnimplementedError();

  String get csrf => throw UnimplementedError();

  Future<void> delete() => throw UnimplementedError();

  Map<String, String> get headers => throw UnimplementedError();

  Map<String, String> get grpcHeaders => throw UnimplementedError();

  bool get isLogin => throw UnimplementedError();

  int get mid => throw UnimplementedError();

  String? get refresh => throw UnimplementedError();

  set buvid(String value) => throw UnimplementedError();
  String get buvid => throw UnimplementedError();

  int? get _expiresIn => null;
  int? get expiresIn => _expiresIn;

  const Account();
}

@HiveType(typeId: 9)
class LoginAccount extends Account {
  @override
  final bool isLogin = true;
  @override
  @HiveField(0)
  final DefaultCookieJar cookieJar;
  String? _accessKey;
  @override
  @HiveField(1)
  String? get accessKey => _accessKey;
  String? _refresh;
  @override
  @HiveField(2)
  String? get refresh => _refresh;
  @override
  @HiveField(3)
  final Set<AccountType> type;

  late String _buvid = AnonymousAccount()._buvid;
  @override
  @HiveField(4)
  String get buvid => _buvid;
  @override
  set buvid(String value) {
    if (_buvid == value) return;
    _buvid = value;
    grpcHeaders.addAll(GrpcHeaders.newHeaders(this));
    onChange();
  }

  @override
  @HiveField(5)
  int? _expiresIn;

  @override
  bool activated = false;

  @override
  late final int mid = int.parse(_midStr);

  @override
  late final Map<String, String> headers = {
    ...Constants.baseHeaders,
    'x-bili-mid': _midStr,
    'x-bili-aurora-eid': IdUtils.genAuroraEid(mid),
  };

  @override
  late final Map<String, String> grpcHeaders = GrpcHeaders.newHeaders(this);

  @override
  String get csrf =>
      cookieJar.domainCookies['bilibili.com']!['/']!['bili_jct']!.cookie.value;

  bool _hasDelete = false;

  void invalidate() {
    _hasDelete = true;
  }

  @override
  Future<void> delete() {
    invalidate();
    return Future.wait([cookieJar.deleteAll(), _box.delete(_midStr)]);
  }

  @override
  Future<void>? onChange() {
    if (_hasDelete) return null;
    return _box.put(_midStr, this);
  }

  @override
  Map<String, dynamic> toJson() => {
    'cookies': cookieJar.toJson(),
    'accessKey': accessKey,
    'refresh': refresh,
    'buvid': buvid,
    'type': type.map((i) => i.index).toList(),
    'expires_in': ?expiresIn,
  };

  late final String _midStr = cookieJar
      .domainCookies['bilibili.com']!['/']!['DedeUserID']!
      .cookie
      .value;

  late final Box<LoginAccount> _box = Accounts.account;

  LoginAccount({
    required this.cookieJar,
    this._accessKey,
    this._refresh,
    Set<AccountType>? type,
    String? buvid,
    this._expiresIn,
  }) : type = type ?? {} {
    if (buvid != null) _buvid = buvid;
    cookieJar.setBuvid3();
  }

  factory LoginAccount.fromJson(Map json) => LoginAccount(
    cookieJar: BiliCookieJar.fromJson(json['cookies']),
    accessKey: json['accessKey'],
    refresh: json['refresh'],
    type: (json['type'] as Iterable?)
        ?.map((i) => AccountType.values[i])
        .toSet(),
    buvid: json['buvid'],
    expiresIn: json['expires_in'],
  );

  static int get _nowInSeconds => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  bool _isCurrentAccount() {
    if (_hasDelete) return false;
    final box = _box;
    if (!box.isOpen) return false;
    return identical(box.get(_midStr), this);
  }

  _RefreshPayload? _parseRefreshResponse(Map response) {
    final cookieInfo = response['cookie_info'];
    final tokenInfo = response['token_info'];
    if (cookieInfo is! Map || tokenInfo is! Map) return null;

    final cookies = cookieInfo['cookies'];
    if (cookies is! List) return null;

    final parsedCookies = <String, SerializableCookie>{};
    for (final item in cookies) {
      if (item is! Map) return null;
      final name = item['name'];
      final value = item['value'];
      if (name is! String || value is! String) return null;
      if (name == 'DedeUserID' && value != _midStr) return null;
      if (name == 'SESSDATA' ||
          name == 'bili_jct' ||
          name == 'DedeUserID' ||
          name == 'DedeUserID__ckMd5' ||
          name == 'sid') {
        if (parsedCookies.containsKey(name)) return null;
        parsedCookies[name] = SerializableCookie(
          Cookie(name, value)..setBiliDomain(),
        );
      }
    }
    final session = parsedCookies['SESSDATA']?.cookie.value;

    final accessKey = tokenInfo['access_token'];
    final refresh = tokenInfo['refresh_token'];
    final expiresIn = tokenInfo['expires_in'];
    if (session == null ||
        session.isEmpty ||
        accessKey is! String ||
        accessKey.isEmpty ||
        refresh is! String ||
        refresh.isEmpty ||
        expiresIn is! int ||
        expiresIn <= 0) {
      return null;
    }

    return _RefreshPayload(
      accessKey: accessKey,
      refresh: refresh,
      expiresIn: expiresIn,
      session: session,
      cookies: parsedCookies,
    );
  }

  Future<void> refreshTokenIfNeeded([_]) async {
    try {
      var expiresIn = _expiresIn;
      if (expiresIn == null) {
        final oauthInfo = await AccountRefreshHooks.oauthInfo(this);
        if (oauthInfo case Success(:final response)) {
          final responseExpiresIn = response['expires_in'];
          if (responseExpiresIn is! int) {
            _RefreshDiagnostics.degraded(
              'invalid-oauth-response',
              'token-expiry-not-updated',
            );
            return;
          }
          if (!_isCurrentAccount()) return;
          _expiresIn = expiresIn = _nowInSeconds + responseExpiresIn;
          await onChange();
          if (!_isCurrentAccount()) return;
        } else {
          _RefreshDiagnostics.degraded(
            'oauth-info-failed',
            'token-expiry-not-checked',
          );
          return;
        }
      }

      final expiresInDays =
          (expiresIn - _nowInSeconds) / Duration.secondsPerDay;
      if (expiresInDays >= 5) return;
      if (!_isCurrentAccount()) return;

      final refreshToken = await AccountRefreshHooks.refreshToken(this);
      if (refreshToken case Success(:final response)) {
        final status = response['status'];
        if (status != 0) {
          _RefreshDiagnostics.degraded(
            status is int ? 'refresh-rejected' : 'invalid-refresh-response',
            'refresh-not-committed',
          );
          return;
        }

        final payload = _parseRefreshResponse(response);
        if (payload == null) {
          _RefreshDiagnostics.degraded(
            'invalid-refresh-response',
            'refresh-not-committed',
          );
          return;
        }
        if (!_isCurrentAccount()) return;

        final confirm = await AccountRefreshHooks.confirmRefresh(
          this,
          payload.session,
        );
        if (!confirm.isSuccess) {
          _RefreshDiagnostics.degraded(
            'confirm-refresh-failed',
            'refresh-not-committed',
          );
          return;
        }
        if (!_isCurrentAccount()) return;

        final nowInSeconds = _nowInSeconds;
        _accessKey = payload.accessKey;
        _refresh = payload.refresh;
        _expiresIn = nowInSeconds + payload.expiresIn;

        cookieJar.domainCookies['bilibili.com']!['/']!
          ..addAll(payload.cookies)
          ..['b_nut'] = SerializableCookie(
            Cookie('b_nut', nowInSeconds.toString())..setBiliDomain(),
          );
        grpcHeaders.addAll(GrpcHeaders.newHeaders(this));

        await onChange();
        if (type.contains(AccountType.main) &&
            _isCurrentAccount() &&
            identical(AccountRefreshHooks.currentMain(), this)) {
          await AccountRefreshHooks.setWebCookie(this);
        }
      } else {
        _RefreshDiagnostics.degraded(
          'refresh-token-failed',
          'token-not-refreshed',
        );
      }
    } catch (_) {
      _RefreshDiagnostics.degraded('refresh-exception', 'refresh-aborted');
    }
  }

  @override
  int get hashCode => mid.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is LoginAccount && mid == other.mid);

  static void flushRefreshDiagnostics() => _RefreshDiagnostics.flush();

  @visibleForTesting
  static void resetRefreshDiagnostics() => _RefreshDiagnostics.reset();

  @visibleForTesting
  static void setRefreshDiagnosticsWriter(void Function(String) writer) =>
      _RefreshDiagnostics.writer = writer;
}

final class _RefreshPayload {
  final String accessKey;
  final String refresh;
  final int expiresIn;
  final String session;
  final Map<String, SerializableCookie> cookies;

  const _RefreshPayload({
    required this.accessKey,
    required this.refresh,
    required this.expiresIn,
    required this.session,
    required this.cookies,
  });
}

abstract final class _RefreshDiagnostics {
  static final Set<String> _reported = {};
  static final Map<String, int> _counts = {};
  static bool _summaryFlushed = false;
  static void Function(String message) writer = stderr.writeln;

  static void degraded(String reason, String impact) {
    final key = '$reason.$impact';
    _counts.update(key, (count) => count + 1, ifAbsent: () => 1);
    _summaryFlushed = false;
    if (_reported.add(key)) {
      writer(
        'AI-DEGRADED: step=account-refresh reason=$reason impact=$impact recover=relogin',
      );
    }
  }

  static void flush() {
    if (_summaryFlushed || _counts.isEmpty) return;
    _summaryFlushed = true;
    final details = _counts.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join(',');
    writer(
      'AI-DEGRADED: step=account-refresh reason=summary impact=suppressed-warnings recover=none details=$details',
    );
  }

  static void reset() {
    _reported.clear();
    _counts.clear();
    _summaryFlushed = false;
    writer = stderr.writeln;
  }
}

abstract final class AccountRefreshHooks {
  static Future<LoadingState<Map>> Function(LoginAccount) oauthInfo =
      RefreshHttp.oauthInfo;
  static Future<LoadingState<Map>> Function(LoginAccount) refreshToken =
      RefreshHttp.refreshToken;
  static Future<LoadingState<void>> Function(LoginAccount, String)
  confirmRefresh = (account, session) =>
      RefreshHttp.confirmRefresh(account, session: session);
  static Future<void> Function(Account) setWebCookie = (account) async =>
      LoginUtils.setWebCookie(account);
  static Account Function() currentMain = () => Accounts.main;

  @visibleForTesting
  static void reset() {
    oauthInfo = RefreshHttp.oauthInfo;
    refreshToken = RefreshHttp.refreshToken;
    confirmRefresh = (account, session) =>
        RefreshHttp.confirmRefresh(account, session: session);
    setWebCookie = (account) async => LoginUtils.setWebCookie(account);
    currentMain = () => Accounts.main;
  }
}

class AnonymousAccount extends Account {
  @override
  final bool isLogin = false;
  @override
  final DefaultCookieJar cookieJar = DefaultCookieJar();
  @override
  final String? accessKey = null;
  @override
  final String? refresh = null;
  @override
  final Set<AccountType> type = {};
  @override
  final int mid = 0;
  @override
  final String csrf = '';
  @override
  final Map<String, String> headers = Constants.baseHeaders;

  @override
  late final Map<String, String> grpcHeaders = GrpcHeaders.newHeaders(this);

  @override
  bool activated = true;

  late String _buvid = Pref.buvid;
  @override
  String get buvid => _buvid;
  @override
  set buvid(String value) {
    if (_buvid == value) return;
    _buvid = value;
    grpcHeaders.addAll(GrpcHeaders.newHeaders(this));
    GStorage.setting.put(SettingBoxKey.buvid, value);
  }

  @override
  Future<void> delete() {
    grpcHeaders['x-bili-fawkes-req-bin'] = GrpcHeaders.fawkes;
    return cookieJar.deleteAll().whenComplete(_getBuvid);
  }

  static final _instance = AnonymousAccount._();

  AnonymousAccount._() {
    _getBuvid();
  }

  Future<void> _getBuvid() async {
    try {
      final res = await Request().get(
        '/x/frontend/finger/spi',
        options: Options(extra: {'account': const NoAccount()}),
      );
      final resData = res.data;
      if (resData['code'] == 0) {
        final data = resData['data'];
        final String b3 = data['b_3'];
        final String b4 = data['b_4'];
        final bnut = (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();
        (cookieJar.domainCookies['bilibili.com'] ??= {
            '/': {},
          })['/']!
          ..['buvid3'] = SerializableCookie(
            Cookie('buvid3', b3)..setBiliDomain(),
          )
          ..['b_nut'] = SerializableCookie(
            Cookie('b_nut', bnut)..setBiliDomain(),
          )
          ..['buvid4'] = SerializableCookie(
            Cookie('buvid4', b4)..setBiliDomain(),
          );
      } else {
        throw resData;
      }
    } catch (_) {
      cookieJar.setBuvid3();
    }
  }

  factory AnonymousAccount() => _instance;

  @override
  int get hashCode => cookieJar.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is AnonymousAccount && cookieJar == other.cookieJar);
}

extension BiliCookie on Cookie {
  void setBiliDomain([String domain = '.bilibili.com']) {
    this.domain = domain;
    httpOnly = false;
    path = '/';
  }
}

extension BiliCookieJar on DefaultCookieJar {
  Map<String, String> toJson() {
    final cookies = domainCookies['bilibili.com']?['/'] ?? const {};
    return {for (final i in cookies.values) i.cookie.name: i.cookie.value};
  }

  List<Cookie> toList() =>
      domainCookies['bilibili.com']?['/']?.entries
          .map((i) => i.value.cookie)
          .toList() ??
      [];

  void setBuvid3() {
    (domainCookies['bilibili.com'] ??= {
      '/': {},
    })['/']!['buvid3'] ??= SerializableCookie(
      Cookie('buvid3', IdUtils.genBuvid3())..setBiliDomain(),
    );
  }

  static DefaultCookieJar fromJson(Map json) =>
      DefaultCookieJar(ignoreExpires: true)
        ..domainCookies['bilibili.com'] = {
          '/': {
            for (final i in json.entries)
              i.key: SerializableCookie(
                Cookie(i.key, i.value)..setBiliDomain(),
              ),
          },
        };

  static DefaultCookieJar fromList(List cookies) =>
      DefaultCookieJar(ignoreExpires: true)
        ..domainCookies['bilibili.com'] = {
          '/': {
            for (final i in cookies)
              i['name']!: SerializableCookie(
                Cookie(i['name']!, i['value']!)..setBiliDomain(),
              ),
          },
        };
}

final class NoAccount extends Account {
  const NoAccount();
}
