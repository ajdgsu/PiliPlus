import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/app_sign.dart';
import 'package:dio/dio.dart' show Options;

abstract final class RefreshHttp {
  // 刷新结果由 LoginAccount 在确认并检查账号归属后统一写入。
  static Options _options(LoginAccount account) => Options(
    extra: {'account': account, 'accountRefresh': true},
    followRedirects: false,
  );

  static Future<LoadingState<Map>> oauthInfo(LoginAccount account) async {
    final params = {'access_key': account.accessKey};
    AppSign.appSign(params);
    final res = await Request().get(
      Api.oauthInfo,
      queryParameters: params,
      options: _options(account),
    );
    if (res.data case {'code': 0, 'data': final Map data}) return Success(data);
    return const Error('获取账号有效期失败');
  }

  static Future<LoadingState<Map>> refreshToken(LoginAccount account) async {
    final params = {
      'access_key': account.accessKey,
      'refresh_token': account.refresh,
    };
    AppSign.appSign(params);
    final res = await Request().post(
      Api.refreshToken,
      queryParameters: params,
      options: _options(account),
    );
    if (res.data case {'code': 0, 'data': final Map data}) return Success(data);
    return const Error('更新账号凭据失败');
  }

  static Future<LoadingState<void>> confirmRefresh(
    LoginAccount account, {
    required String session,
  }) async {
    final params = {
      'access_key': account.accessKey,
      'refresh_token': account.refresh,
      'mid': account.mid,
      'session': session,
    };
    AppSign.appSign(params);
    final res = await Request().post(
      Api.confirmRefresh,
      queryParameters: params,
      options: _options(account),
    );
    if (res.data case {'code': 0}) return const Success(null);
    return const Error('确认账号更新失败');
  }
}
