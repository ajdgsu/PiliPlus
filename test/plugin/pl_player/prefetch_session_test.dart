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
  int requests = 0;

  static Future<_Upstream> start() async {
    final body = _body();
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
    if (!supportsRange ||
        range == null ||
        (ignoreRangeAfterFirst && requests > 1)) {
      response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.contentTypeHeader, 'video/mp4')
        ..contentLength = body.length
        ..add(body);
      await response.close();
      return;
    }
    final spec = range.substring('bytes='.length).split('-');
    final start = int.parse(spec[0]);
    final end = spec.length > 1 && spec[1].isNotEmpty
        ? int.parse(spec[1])
        : body.length - 1;
    if (start >= body.length) {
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
  );
}

class _Harness {
  _Harness(this.session, this.server, this.upstream);

  final PrefetchSession session;
  final HttpServer server;
  final _Upstream upstream;

  String get url => 'http://127.0.0.1:${server.port}/t/media.m4s';

  static Future<_Harness> start({bool supportsRange = true}) async {
    final upstream = await _Upstream.start();
    upstream.supportsRange = supportsRange;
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
      fetch: _fetch,
      store: MemoryTileStore(),
      onIdle: (_) {},
      nowMs: () => DateTime.now().millisecondsSinceEpoch,
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(session.handle);
    return _Harness(session, server, upstream);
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

  test('falls back to passthrough when ranges are unsupported', () async {
    final harness = await _Harness.start(supportsRange: false);
    addTearDown(harness.close);
    final data = await _get(harness.url);
    expect(data.length, _size);
    expect(data, _body());
  });

  test('a worker answered with 200 still writes at the right offset', () async {
    final harness = await _Harness.start();
    addTearDown(harness.close);
    harness.upstream.ignoreRangeAfterFirst = true;
    final data = await _get(harness.url, range: 'bytes=0-');
    expect(data, _body());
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
