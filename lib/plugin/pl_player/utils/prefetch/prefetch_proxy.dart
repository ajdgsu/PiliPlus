import 'dart:async';
import 'dart:convert' show base64Url;
import 'dart:io';
import 'dart:math' show Random;

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_config.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_session.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/tile_store.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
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

  /// 上次注册时的系统代理配置，用于发现运行期改动。
  String? _proxySignature;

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
        ..listen(
          _handle,
          onError: (Object error) {
            debugPrint('[prefetch] server error: $error');
          },
        );
      _server = server;
      debugPrint('[prefetch] listening on ${server.port}');
      return server;
    } catch (error) {
      debugPrint('[prefetch] bind failed: $error');
      // Do not permanently cache a failed bind. A later player creation may
      // succeed after the transient socket/resource failure is gone.
      _binding = null;
      return null;
    }
  }

  Future<String?> _ensureDirectory() async {
    final cached = _directory;
    if (cached != null) return cached;
    try {
      final temp = await getTemporaryDirectory();
      final directory = p.join(temp.path, 'pl_prefetch');
      final dir = Directory(directory);
      await dir.create(recursive: true);
      // 进程被杀时来不及删临时文件，这里在本次进程首次使用时清一遍。
      await _cleanStale(dir);
      _directory = directory;
      return directory;
    } catch (error) {
      debugPrint('[prefetch] temp dir failed: $error');
      return null;
    }
  }

  Future<void> _cleanStale(Directory directory) async {
    try {
      await for (final entity in directory.list()) {
        if (entity is File && entity.path.endsWith('.bin')) {
          await entity.delete();
        }
      }
    } catch (error) {
      debugPrint('[prefetch] stale cleanup failed: $error');
    }
  }

  /// 注册一个上游 URL，返回本地代理 URL；失败时返回 null。
  Future<String?> register({
    required String url,
    required Map<String, String> headers,
    required MediaKind kind,
  }) async {
    // 连接池只在启动时读过一次代理配置，运行期改了要重建，否则预取会走旧代理。
    final proxy = '${Pref.enableSystemProxy}|'
        '${Pref.systemProxyHost}|${Pref.systemProxyPort}';
    final proxyChanged = _proxySignature != null && _proxySignature != proxy;
    _proxySignature = proxy;
    if (proxyChanged) Request.resetAdapters();
    final server = await _ensureServer();
    if (server == null) return null;
    // 目录在首次请求时才用；这里先探一次，让注册阶段就能失败并退回直连，
    // 而不是让 mpv 拿到一个必然 404 的地址。
    if (await _ensureDirectory() == null) return null;
    // 同一地址已有存活会话且配置没变：直接复用。重载时临时文件还留着，
    // 读端不必等重新下载，缓存也就不会从空开始。
    final config = PrefetchConfig.fromPrefs();
    for (final entry in _entries.entries) {
      if (entry.value.url != url || entry.value.kind != kind) continue;
      // 会话可能还在建（首个请求刚发出），同样算存活。
      if (_creating.containsKey(entry.key)) {
        return _urlFor(server.port, entry.key, url);
      }
      if (_sessions[entry.key] case final session?
          when session.config == config) {
        debugPrint('[prefetch] reuse $url');
        return _urlFor(server.port, entry.key, url);
      }
    }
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
    // 首个请求可能正在建会话，此时 _sessions 还没有它，不能当成已销毁。
    if (_creating.containsKey(token)) return uri;
    // 先取 entry：配置变化时下面会把它删掉，但仍要用它构造新 token 的 URL。
    final entry = _entries[token];
    if (entry == null) return uri;
    if (_sessions[token] case final session?) {
      // 设置改过就换新会话，否则旧参数会一直用到会话自然销毁。
      if (session.config == PrefetchConfig.fromPrefs()) return uri;
      _sessions.remove(token);
      unawaited(session.close());
      // 旧 token 已不再被控制器持有，注册项也一并丢掉，否则它还能按旧配置复活。
      _entries.remove(token);
    }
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
      // A registered token can still be referenced by mpv. Evicting its live
      // session here turns an otherwise valid in-flight request into 404/410.
      // Prefer dormant entries; if every entry is live, retain them until a
      // session becomes idle instead of killing active playback.
      String? oldest;
      for (final token in _entries.keys) {
        if (!_sessions.containsKey(token) && !_creating.containsKey(token)) {
          oldest = token;
          break;
        }
      }
      if (oldest == null) return;
      _entries.remove(oldest);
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
        // 文件名带随机后缀：旧会话的 close 是异步的，若与新会话共用路径，
        // 旧会话随后的 delete 会删掉新会话正在写的文件。
        store: FileTileStore(p.join(directory, '$token-${_newToken()}.bin')),
        onIdle: _onIdle,
        nowMs: _nowMs,
        freeBytes: () => _freeBytes(directory),
        onDead: _onDead,
      );
      // 建会话期间可能被 release/dispose 掉（entry 已删）：别把会话塞回注册表，
      // 否则它既不会被释放，也再没人能通过 token 找到它。
      if (!_entries.containsKey(token)) {
        unawaited(session.close());
        return null;
      }
      _sessions[token] = session;
      // 提前探测总长：mpv 的首个请求往往在几百毫秒后才到，先把上游往返付掉。
      unawaited(session.warmUp());
      return session;
    } finally {
      _creating.remove(token);
    }
  }

  /// 存储不可用：丢掉会话，让下一个请求重建（保留 token 注册项）。
  void _onDead(PrefetchSession session) {
    final token = _sessions.entries
        .where((entry) => identical(entry.value, session))
        .map((entry) => entry.key)
        .firstOrNull;
    if (token == null) return;
    _sessions.remove(token);
    debugPrint('[prefetch] store dead, drop $token');
    unawaited(session.close());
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
      contentLength: body.contentLength >= 0 ? body.contentLength : null,
      retryAfter: response.headers.value(HttpHeaders.retryAfterHeader),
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
