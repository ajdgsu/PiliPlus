import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_config.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_session.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/tile_store.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';

const int _size = 0x400000; // 4 MB

Uint8List _body() {
  final data = Uint8List(_size);
  for (var i = 0; i < _size; i++) {
    data[i] = i & 0xff;
  }
  return data;
}

class _Upstream {
  _Upstream(this.server, this.body);

  final HttpServer server;
  final Uint8List body;
  bool supportsRange = true;
  bool ignoreRangeAfterFirst = false;
  bool failFirst = false;
  int badLength = 0;
  int tooManyRequests = 0;
  int requests = 0;
  /// 第 N 个请求故意从错误的起点回包，模拟对齐重发拿到错位数据。
  int wrongStartOnRequest = 0;
  int wrongStartValue = 0;
  /// 末位越过 EOF 时回 416，而不是像宽松 CDN 那样夹到 size-1。
  bool strictRange = false;
  /// 忽略 Range 且不给总长（chunked），模拟最不配合的上游。
  bool chunked = false;

  static Future<_Upstream> start({bool empty = false}) async {
    final body = empty ? Uint8List(0) : _body();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final upstream = _Upstream(server, body);
    server.listen(upstream._handle);
    return upstream;
  }

  String get url => 'http://127.0.0.1:${server.port}/media.m4s';

  Future<void> _handle(HttpRequest request) async {
    requests++;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final response = request.response;
    if (failFirst && requests == 1) {
      response.statusCode = HttpStatus.internalServerError;
      await response.close();
      return;
    }
    if (tooManyRequests > 0 && requests > 1) {
      tooManyRequests--;
      response.statusCode = HttpStatus.tooManyRequests;
      response.headers.set(HttpHeaders.retryAfterHeader, '1');
      await response.close();
      return;
    }
    if (badLength > 0 && requests > 1) {
      badLength--;
      final short = Uint8List.sublistView(body, 0, 1000);
      response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.contentTypeHeader, 'video/mp4')
        ..contentLength = short.length
        ..add(short);
      await response.close();
      return;
    }
    if (body.isEmpty) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */0');
      await response.close();
      return;
    }
    if (!supportsRange ||
        range == null ||
        (ignoreRangeAfterFirst && requests > 1)) {
      response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
      if (!chunked) response.contentLength = body.length;
      for (var i = 0; i < body.length; i += 4096) {
        response.add(
          Uint8List.sublistView(
            body,
            i,
            i + 4096 > body.length ? body.length : i + 4096,
          ),
        );
      }
      await response.close();
      return;
    }
    final spec = range.substring('bytes='.length).split('-');
    var start = int.parse(spec[0]);
    final end = spec.length > 1 && spec[1].isNotEmpty
        ? int.parse(spec[1])
        : body.length - 1;
    if (wrongStartOnRequest > 0 && requests == wrongStartOnRequest) {
      start = wrongStartValue;
    }
    if (start >= body.length || (strictRange && end >= body.length)) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${body.length}',
      );
      await response.close();
      return;
    }
    final last = end >= body.length ? body.length - 1 : end;
    response.statusCode = HttpStatus.partialContent;
    response.headers
      ..set(HttpHeaders.contentTypeHeader, 'video/mp4')
      ..set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$last/${body.length}',
      );
    response
      ..contentLength = last - start + 1
      ..add(Uint8List.sublistView(body, start, last + 1));
    await response.close();
  }

  Future<void> close() => server.close(force: true);
}

Future<UpstreamResponse> _fetch({
  required String url,
  required Map<String, String> headers,
  required int start,
  required int? end,
  required CancelToken cancelToken,
}) async {
  final client = HttpClient();
  final request = await client.getUrl(Uri.parse(url));
  request.headers.set(
    HttpHeaders.rangeHeader,
    end == null ? 'bytes=$start-' : 'bytes=$start-$end',
  );
  final response = await request.close();
  return UpstreamResponse(
    statusCode: response.statusCode,
    stream: response,
    contentRange: response.headers.value(HttpHeaders.contentRangeHeader),
    contentType: response.headers.value(HttpHeaders.contentTypeHeader),
    contentLength: response.contentLength >= 0 ? response.contentLength : null,
    retryAfter: response.headers.value(HttpHeaders.retryAfterHeader),
  );
}

class _Flag {
  bool value = false;
}

class _DeadStore implements TileStore {
  int writes = 0;

  @override
  Future<void> open(int size) async {}

  @override
  Future<void> write(int offset, List<int> bytes) async {
    if (++writes > 2) throw const FileSystemException('gone');
  }

  @override
  Future<Uint8List> read(int offset, int length) async =>
      Uint8List(length);

  @override
  Future<void> close({required bool delete}) async {}
}

class _ReadFailStore implements TileStore {
  int reads = 0;

  @override
  Future<void> open(int size) async {}

  @override
  Future<void> write(int offset, List<int> bytes) async {}

  @override
  Future<Uint8List> read(int offset, int length) async {
    if (++reads > 1) throw const FileSystemException('deleted');
    return Uint8List(length);
  }

  @override
  Future<void> close({required bool delete}) async {}
}

class _OpenFailStore implements TileStore {
  @override
  Future<void> open(int size) async =>
      throw const FileSystemException('no directory');

  @override
  Future<void> write(int offset, List<int> bytes) async {}

  @override
  Future<Uint8List> read(int offset, int length) async => Uint8List(length);

  @override
  Future<void> close({required bool delete}) async {}
}

Future<UpstreamResponse> _throwingFetch({
  required String url,
  required Map<String, String> headers,
  required int start,
  required int? end,
  required CancelToken cancelToken,
}) async => throw const SocketException('boom');

class _Harness {
  _Harness(this.session, this.server, this.upstream, this.dead, this.gate);

  final PrefetchSession session;
  final HttpServer server;
  final _Upstream upstream;
  final _Flag dead;
  final Completer<void> gate;

  String get url => 'http://127.0.0.1:${server.port}/t/media.m4s';

  static Future<_Harness> start({
    bool supportsRange = true,
    bool deadStore = false,
    bool empty = false,
    bool throwFetch = false,
    bool openFailStore = false,
    bool readFailStore = false,
    bool strictRange = false,
    bool blockFetch = false,
  }) async {
    final upstream = await _Upstream.start(empty: empty);
    upstream
      ..supportsRange = supportsRange
      ..strictRange = strictRange;
    final dead = _Flag();
    final gate = Completer<void>();
    if (!blockFetch) gate.complete();
    final session = PrefetchSession(
      url: upstream.url,
      headers: const {},
      kind: MediaKind.video,
      config: PrefetchConfig(
        threads: 2,
        minSpeedKb: 0,
        cooldownSeconds: 0,
        minChunkMb: 0.0625,
      ),
      fetch: throwFetch
          ? _throwingFetch
          : ({
              required String url,
              required Map<String, String> headers,
              required int start,
              required int? end,
              required CancelToken cancelToken,
            }) async {
              await gate.future;
              return _fetch(
                url: url,
                headers: headers,
                start: start,
                end: end,
                cancelToken: cancelToken,
              );
            },
      store: openFailStore
          ? _OpenFailStore()
          : readFailStore
          ? _ReadFailStore()
          : deadStore
          ? _DeadStore()
          : MemoryTileStore(),
      onIdle: (_) {},
      nowMs: () => DateTime.now().millisecondsSinceEpoch,
      onDead: (session) => dead.value = true,
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(session.handle);
    return _Harness(session, server, upstream, dead, gate);
  }

  Future<void> close() async {
    await server.close(force: true);
    await session.close();
  }
}

Future<Uint8List> _get(String url, {String? range}) async {
  final client = HttpClient();
  final request = await client.getUrl(Uri.parse(url));
  if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
  final response = await request.close();
  final builder = BytesBuilder();
  await for (final chunk in response) {
    builder.add(chunk);
  }
  client.close();
  return builder.takeBytes();
}

void main() {
  test('serves the whole file through parallel ranges', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data.length, _size);
    expect(data, _body());
  });

  test('serves a mid-file range', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    final data = await _get(harness.url, range: 'bytes=1000-1999');
    expect(data.length, 1000);
    expect(data, Uint8List.sublistView(_body(), 1000, 2000));
  });

  test('answers HEAD with the length', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.headUrl(Uri.parse(harness.url));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    expect(response.contentLength, _size);
    client.close();
  });

  test('returns 416 past the end', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=${_size + 10}-');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    expect(response.headers.value(HttpHeaders.contentRangeHeader), 'bytes */$_size');
    client.close();
  });

  test('a zero-byte upstream answers 200 without Range and 416 with it', () async {
    final harness = await _Harness.start(empty: true);
    addTearDown(harness.close);
    final plainClient = HttpClient();
    final plainRequest = await plainClient.getUrl(Uri.parse(harness.url));
    final plain = await plainRequest.close();
    expect(plain.statusCode, HttpStatus.ok);
    expect(plain.contentLength, 0);
    await plain.drain<void>();
    plainClient.close();
    for (var i = 0; i < 2; i++) {
      final client = HttpClient();
      final request = await client.getUrl(Uri.parse(harness.url));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final response = await request.close();
      expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
      expect(
        response.headers.value(HttpHeaders.contentRangeHeader),
        'bytes */0',
      );
      await response.drain<void>();
      client.close();
    }
  });

  test('a request after an out-of-range first request still serves data', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=${_size + 10}-');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    await response.drain<void>();
    client.close();

    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('a misaligned refetch is rejected instead of corrupting data', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    harness.upstream
      ..wrongStartOnRequest = 2
      ..wrongStartValue = 1000;
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=1000-1999');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.badGateway);
    await response.drain<void>();
    client.close();

    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('HEAD reports 502 when the upstream probe throws', () async {
    final harness = await _Harness.start(throwFetch: true);
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.headUrl(Uri.parse(harness.url));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.badGateway);
    client.close();
  });

  test('a degraded passthrough HEAD still reports the length', () async {
    final harness = await _Harness.start(openFailStore: true);
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.headUrl(Uri.parse(harness.url));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    expect(response.contentLength, _size);
    expect(response.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
    expect(
      response.headers.value(HttpHeaders.contentTypeHeader),
      'video/mp4',
    );
    client.close();
  });

  test('a store that cannot open degrades to passthrough', () async {
    final harness = await _Harness.start(openFailStore: true);
    addTearDown(harness.close);
    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('falls back to passthrough when ranges are unsupported', () async {
    final harness = await _Harness.start(supportsRange: false);
    addTearDown(harness.close);
    final data = await _get(harness.url);
    expect(data.length, _size);
    expect(data, _body());
  });

  test('passthrough trims an upstream that ignores Range', () async {
    final harness = await _Harness.start(supportsRange: false);
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=1000-1999');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.partialContent);
    expect(response.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 1000-1999/$_size');
    final builder = BytesBuilder();
    await for (final chunk in response) {
      builder.add(chunk);
    }
    client.close();
    expect(builder.takeBytes(), Uint8List.sublistView(_body(), 1000, 2000));
  });

  test('passthrough trims an unknown length upstream', () async {
    final harness = await _Harness.start(supportsRange: false);
    addTearDown(harness.close);
    harness.upstream.chunked = true;
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=1000-1999');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    final builder = BytesBuilder();
    await for (final chunk in response) {
      builder.add(chunk);
    }
    client.close();
    expect(builder.takeBytes(), Uint8List.sublistView(_body(), 1000, 2000));
  });

  test('passthrough resolves a suffix range', () async {
    final harness = await _Harness.start(supportsRange: false);
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=-500');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.partialContent);
    final builder = BytesBuilder();
    await for (final chunk in response) {
      builder.add(chunk);
    }
    client.close();
    expect(
      builder.takeBytes(),
      Uint8List.sublistView(_body(), _size - 500, _size),
    );
  });

  test('passthrough answers 416 past the end', () async {
    final harness = await _Harness.start(supportsRange: false);
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$_size-');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    expect(response.headers.value(HttpHeaders.contentRangeHeader),
        'bytes */$_size');
    await response.drain<void>();
    client.close();
  });

  test('a worker answered with 200 still writes at the right offset', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    harness.upstream.ignoreRangeAfterFirst = true;
    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('a failed start is retried on the next request', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    harness.upstream.failFirst = true;
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.internalServerError);
    await response.drain<void>();
    client.close();

    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('a 200 with the wrong length is rejected', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    harness.upstream.badLength = 2;
    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('429 waits for Retry-After and still finishes', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    harness.upstream.tooManyRequests = 3;
    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('the last worker range ends on the last byte', () async {
    final harness = await _Harness.start(strictRange: true);
    addTearDown(harness.close);
    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });

  test('a read failure marks the session dead', () async {
    final harness = await _Harness.start(readFailStore: true);
    addTearDown(harness.close);
    await _get(harness.url, range: 'bytes=0-').catchError((_) => Uint8List(0));
    expect(harness.dead.value, isTrue);
  });

  test('a request in flight when the session closes still gets a reply', () async {
    final harness = await _Harness.start(blockFetch: true);
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final pending = request.close();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final closing = harness.session.close();
    harness.gate.complete();
    final response = await pending;
    expect(response.statusCode, HttpStatus.gone);
    await response.drain<void>();
    client.close();
    await closing;
  });

  test('a dead store reports the session dead', () async {
    final harness = await _Harness.start(deadStore: true);
    addTearDown(harness.close);
    await _get(harness.url, range: 'bytes=0-').catchError((_) => Uint8List(0));
    expect(harness.dead.value, isTrue);
  });

  test('a second request after an aborted one still works', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse(harness.url));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final response = await request.close();
    await response.take(10).drain<void>();
    client.close(force: true);

    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
  });
}
