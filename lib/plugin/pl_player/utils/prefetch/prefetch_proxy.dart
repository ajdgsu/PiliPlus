import 'dart:async';
import 'dart:convert' show base64Url;
import 'dart:io';
import 'dart:math' show Random;

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_config.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_session.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/tile_store.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class _Entry {
  const _Entry(this.url, this.headers, this.kind);

  final String url;
  final Map<String, String> headers;
  final MediaKind kind;
}

/// 本地回环预取代理。token 注册表比会话活得久，会话销毁后仍可复活。
class PrefetchProxy {
  PrefetchProxy._();

  static final PrefetchProxy instance = PrefetchProxy._();

  static const int _maxEntries = 8;

  HttpServer? _server;
  Future<HttpServer?>? _binding;
  final Map<String, _Entry> _entries = {};
  final Map<String, PrefetchSession> _sessions = {};
  final Map<String, Future<PrefetchSession?>> _creating = {};
  final _random = Random.secure();

  String? _directory;

  Future<HttpServer?> _ensureServer() {
    final server = _server;
    if (server != null) return Future.value(server);
    return _binding ??= _bind();
  }

  Future<HttpServer?> _bind() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server
        ..autoCompress = false
        ..listen(_handle, onError: (Object error) {
          debugPrint('[prefetch] server error: $error');
        });
      _server = server;
      debugPrint('[prefetch] listening on ${server.port}');
      return server;
    } catch (error) {
      debugPrint('[prefetch] bind failed: $error');
      return null;
    }
  }

  Future<String?> _ensureDirectory() async {
    final cached = _directory;
    if (cached != null) return cached;
    try {
      final temp = await getTemporaryDirectory();
      final directory = p.join(temp.path, 'pl_prefetch');
      await Directory(directory).create(recursive: true);
      _directory = directory;
      return directory;
    } catch (error) {
      debugPrint('[prefetch] temp dir failed: $error');
      return null;
    }
  }

  /// 注册一个上游 URL，返回本地代理 URL；失败时返回 null。
  Future<String?> register({
    required String url,
    required Map<String, String> headers,
    required MediaKind kind,
  }) async {
    final server = await _ensureServer();
    if (server == null) return null;
    final token = _newToken();
    _entries[token] = _Entry(url, headers, kind);
    _trimEntries();
    return _urlFor(server.port, token, url);
  }

  /// 会话已销毁时用新 token 复活；非代理 URL 原样返回。
  Future<String> revive(String uri) async {
    final parsed = Uri.tryParse(uri);
    if (parsed == null || parsed.host != InternetAddress.loopbackIPv4.address) {
      return uri;
    }
    final segments = parsed.pathSegments;
    if (segments.isEmpty) return uri;
    final token = segments.first;
    if (_sessions.containsKey(token)) return uri;
    final entry = _entries[token];
    if (entry == null) return uri;
    final server = _server;
    if (server == null) return uri;
    final fresh = _newToken();
    _entries[fresh] = entry;
    _trimEntries();
    debugPrint('[prefetch] revive $token -> $fresh');
    return _urlFor(server.port, fresh, entry.url);
  }

  /// 释放某个 token 对应的会话与注册项。
  Future<void> release(String token) async {
    _entries.remove(token);
    final session = _sessions.remove(token);
    await session?.close();
  }

  Future<void> dispose() async {
    final sessions = _sessions.values.toList();
    _sessions.clear();
    _entries.clear();
    for (final session in sessions) {
      await session.close();
    }
  }

  String _newToken() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  String _urlFor(int port, String token, String url) {
    final name = Uri.tryParse(url)?.pathSegments.lastOrNull;
    final suffix = name == null || name.isEmpty ? 'media' : name;
    return 'http://${InternetAddress.loopbackIPv4.address}:$port/$token/$suffix';
  }

  void _trimEntries() {
    while (_entries.length > _maxEntries) {
      final oldest = _entries.keys.first;
      _entries.remove(oldest);
      final session = _sessions.remove(oldest);
      unawaited(session?.close());
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    if (segments.isEmpty) {
      await _notFound(request);
      return;
    }
    final token = segments.first;
    var session = _sessions[token];
    if (session == null) {
      final entry = _entries[token];
      if (entry == null) {
        await _notFound(request);
        return;
      }
      // 同一 token 的首个请求可能并发到达，只允许建一次会话。
      session = await (_creating[token] ??= _createSession(token, entry));
      if (session == null) {
        await _notFound(request);
        return;
      }
    }
    try {
      await session.handle(request);
    } catch (error) {
      debugPrint('[prefetch] handle error: $error');
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<PrefetchSession?> _createSession(String token, _Entry entry) async {
    try {
      final directory = await _ensureDirectory();
      if (directory == null) return null;
      final existing = _sessions[token];
      if (existing != null) return existing;
      final session = PrefetchSession(
        url: entry.url,
        headers: entry.headers,
        kind: entry.kind,
        config: PrefetchConfig.fromPrefs(),
        fetch: _fetch,
        store: FileTileStore(p.join(directory, '$token.bin')),
        onIdle: _onIdle,
        nowMs: _nowMs,
        freeBytes: () => _freeBytes(directory),
      );
      _sessions[token] = session;
      return session;
    } finally {
      _creating.remove(token);
    }
  }

  void _onIdle(PrefetchSession session) {
    final token = _sessions.entries
        .where((entry) => identical(entry.value, session))
        .map((entry) => entry.key)
        .firstOrNull;
    if (token == null) return;
    _sessions.remove(token);
    debugPrint('[prefetch] idle close $token');
    unawaited(session.close());
  }

  Future<UpstreamResponse> _fetch({
    required String url,
    required Map<String, String> headers,
    required int start,
    required int? end,
    required CancelToken cancelToken,
  }) async {
    final response = await Request.http11Dio.get<ResponseBody>(
      url.http2https,
      options: Options(
        headers: {
          ...headers,
          'range': end == null ? 'bytes=$start-' : 'bytes=$start-$end',
          'accept-encoding': 'identity',
        },
        responseType: ResponseType.stream,
        validateStatus: (status) =>
            status != null &&
            (status == HttpStatus.partialContent ||
                status == HttpStatus.ok ||
                status >= 400),
      ),
      cancelToken: cancelToken,
    );
    final body = response.data!;
    return UpstreamResponse(
      statusCode: response.statusCode!,
      stream: body.stream,
      contentRange: response.headers.value(HttpHeaders.contentRangeHeader),
      contentType: response.headers.value(HttpHeaders.contentTypeHeader),
    );
  }

  Future<void> _notFound(HttpRequest request) async {
    request.response.statusCode = HttpStatus.notFound;
    try {
      await request.response.close();
    } catch (_) {}
  }

  static int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  /// 临时目录剩余字节数，取不到时返回 null。
  static Future<int?> _freeBytes(String directory) async {
    try {
      final result = await Process.run('df', ['-k', directory]);
      if (result.exitCode != 0) return null;
      final lines = (result.stdout as String).trim().split('\n');
      if (lines.length < 2) return null;
      final columns = lines.last.trim().split(RegExp(r'\s+'));
      if (columns.length < 4) return null;
      final kb = int.tryParse(columns[3]);
      return kb == null ? null : kb * 1024;
    } catch (_) {
      return null;
    }
  }
}
