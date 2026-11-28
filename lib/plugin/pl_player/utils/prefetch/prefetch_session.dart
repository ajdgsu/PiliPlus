import 'dart:async';
import 'dart:io';
import 'dart:math' show min;

import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_config.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_scheduler.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/range_header.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/tile_store.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

enum MediaKind { video, audio }

class UpstreamResponse {
  const UpstreamResponse({
    required this.statusCode,
    required this.stream,
    this.contentRange,
    this.contentType,
  });

  final int statusCode;
  final Stream<List<int>> stream;
  final String? contentRange;
  final String? contentType;
}

typedef UpstreamFetch =
    Future<UpstreamResponse> Function({
      required String url,
      required Map<String, String> headers,
      required int start,
      required int? end,
      required CancelToken cancelToken,
    });

final _contentRangePattern = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$');
final _unsatisfiedRangePattern = RegExp(r'^bytes\s+\*/(\d+)$');

int? parseContentRangeStart(String? value) {
  if (value == null) return null;
  final match = _contentRangePattern.firstMatch(value.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

int? parseContentRangeTotal(String? value) {
  if (value == null) return null;
  final match = _contentRangePattern.firstMatch(value.trim());
  if (match == null) return null;
  return int.tryParse(match.group(3)!);
}

int? parseUnsatisfiedRangeTotal(String? value) {
  if (value == null) return null;
  final match = _unsatisfiedRangePattern.firstMatch(value.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

/// 单个上游 URL 的预取会话。
class PrefetchSession {
  PrefetchSession({
    required this.url,
    required this.headers,
    required this.kind,
    required this.config,
    required this.fetch,
    required this.store,
    required this.onIdle,
    required this.nowMs,
    this.freeBytes,
  });

  final String url;
  final Map<String, String> headers;
  final MediaKind kind;
  final PrefetchConfig config;
  final UpstreamFetch fetch;
  final TileStore store;
  final void Function(PrefetchSession session) onIdle;
  final int Function() nowMs;

  /// 返回临时目录剩余字节数，null 表示未知。
  final Future<int?> Function()? freeBytes;

  bool _started = false;
  bool _passthrough = false;
  bool _closed = false;
  bool _storeDead = false;
  int? _startError;
  int _size = 0;
  String? _contentType;

  PrefetchScheduler? _scheduler;
  Future<void>? _starting;
  final List<Future<void>> _workers = [];
  final Set<CancelToken> _tokens = {};
  Timer? _ticker;
  Timer? _idleTimer;
  int _readerSeq = 0;

  bool get closed => _closed;

  bool get passthrough => _passthrough;

  int get size => _size;

  PrefetchScheduler? get scheduler => _scheduler;

  String get _defaultContentType =>
      kind == MediaKind.audio ? 'audio/mp4' : 'video/mp4';

  Future<void> handle(HttpRequest request) async {
    _idleTimer?.cancel();
    if (_closed) {
      await _reply(request, HttpStatus.gone, 'session closed');
      return;
    }
    final spec = parseRangeHeader(request.headers.value(HttpHeaders.rangeHeader));
    final start = switch (spec) {
      ByteRange(:final start) => start,
      SuffixRange() => 0,
      null => 0,
    };

    if (request.method == 'HEAD') {
      await _handleHead(request);
      _touchIdle();
      return;
    }

    try {
      await _ensureStarted(start);
    } catch (error) {
      await _reply(request, HttpStatus.badGateway, '$error');
      _touchIdle();
      return;
    }
    if (_closed) return;
    if (_startError case final status?) {
      await _reply(request, status, 'upstream $status');
      _touchIdle();
      return;
    }
    if (_passthrough) {
      await _handlePassthrough(request, start, switch (spec) {
        ByteRange(:final end) => end,
        _ => null,
      });
      return;
    }
    await _handleSegmented(request, spec);
  }

  Future<void> _handleHead(HttpRequest request) async {
    try {
      await _ensureStarted(0);
    } catch (_) {}
    final response = request.response;
    if (_startError case final status?) {
      response.statusCode = status;
      await response.close();
      return;
    }
    if (_passthrough) {
      response.headers.set(HttpHeaders.contentTypeHeader, _defaultContentType);
      await response.close();
      return;
    }
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, _contentType ?? _defaultContentType);
    response.contentLength = _size;
    await response.close();
  }

  Future<void> _ensureStarted(int offset) {
    if (_started) return Future.value();
    final running = _starting;
    if (running != null) return running;
    final future = _doStart(offset);
    _starting = future;
    return future.whenComplete(() => _starting = null);
  }

  Future<void> _doStart(int offset) async {
    var token = _newToken();
    // 先按原偏移探测总长，拿到总长后再按片长对齐重发，保证写入起点与片首一致。
    var response = await fetch(
      url: url,
      headers: headers,
      start: offset,
      end: null,
      cancelToken: token,
    );
    if (_closed) {
      token.cancel();
      return;
    }
    if (response.statusCode == HttpStatus.partialContent) {
      final total = parseContentRangeTotal(response.contentRange);
      if (total != null && total > 0) {
        final free = await freeBytes?.call();
        if (_closed) {
          token.cancel();
          return;
        }
        if (free != null && free < total * 2) {
          debugPrint(
            '[prefetch] low disk free=$free need=${total * 2} -> passthrough',
          );
          token.cancel();
          _passthrough = true;
          _started = true;
          return;
        }
        _size = total;
        _contentType = response.contentType;
        final tile = config.tileFor(total);
        final aligned = offset - offset % tile;
        if (aligned != offset) {
          token.cancel();
          token = _newToken();
          response = await fetch(
            url: url,
            headers: headers,
            start: aligned,
            end: null,
            cancelToken: token,
          );
          if (_closed) {
            token.cancel();
            return;
          }
        }
        debugPrint(
          '[prefetch] start size=$total threads=${config.threads} '
          'tile=$tile minChunk=${config.minChunkBytes}',
        );
        await store.open(total);
        if (_closed) {
          token.cancel();
          await store.close(delete: true);
          return;
        }
        final scheduler = PrefetchScheduler(
          totalSize: total,
          tileBytes: tile,
          minChunkBytes: config.minChunkBytes,
          maxWorkers: config.threads,
          minSpeedBytesPerSec: config.minSpeedBytesPerSec,
          cooldownMs: config.cooldownMs,
          nowMs: nowMs,
        );
        _scheduler = scheduler;
        _started = true;
        _spawnWorkers(initial: response, initialToken: token);
        return;
      }
    }
    if (response.statusCode == HttpStatus.ok) {
      // 不支持分段：丢掉这次响应，后续每个请求各自直连上游。
      debugPrint('[prefetch] upstream ignores Range -> passthrough');
      token.cancel();
      _passthrough = true;
      _started = true;
      return;
    }
    if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      final total = parseUnsatisfiedRangeTotal(response.contentRange);
      if (total != null) {
        token.cancel();
        _size = total;
        _started = true;
        return;
      }
    }
    token.cancel();
    _startError = response.statusCode >= 400
        ? response.statusCode
        : HttpStatus.badGateway;
    debugPrint('[prefetch] start failed status=${response.statusCode}');
  }

  void _spawnWorkers({UpstreamResponse? initial, CancelToken? initialToken}) {
    final scheduler = _scheduler!;
    for (var id = 0; id < scheduler.effectiveMaxWorkers; id++) {
      _workers.add(
        _workerLoop(
          id,
          initial: id == 0 ? initial : null,
          initialToken: id == 0 ? initialToken : null,
        ),
      );
    }
    _ticker = Timer.periodic(
      const Duration(milliseconds: kPrefetchSpeedIntervalMs),
      (_) => _onTick(),
    );
  }

  int _tickCount = 0;

  void _onTick() {
    final scheduler = _scheduler;
    if (scheduler == null || _closed) return;
    for (final id in scheduler.tick()) {
      _abortWorker(id);
    }
    // 每 2 秒打一次并发状态，仅 debug 构建，便于真机确认确实在并发拉流。
    if (kDebugMode && ++_tickCount % 4 == 0) {
      final active = _workerTokens.values
          .where((token) => !token.isCancelled)
          .length;
      debugPrint(
        '[prefetch] active=$active/${scheduler.effectiveMaxWorkers} '
        'frontier=${scheduler.frontier}',
      );
    }
  }

  final Map<int, CancelToken> _workerTokens = {};

  void _abortWorker(int id) {
    final token = _workerTokens[id];
    if (token != null && !token.isCancelled) {
      debugPrint('[prefetch] worker#$id abort (slow)');
      token.cancel();
    }
  }

  Future<void> _workerLoop(
    int id, {
    UpstreamResponse? initial,
    CancelToken? initialToken,
  }) async {
    var pending = initial;
    var pendingToken = initialToken;
    while (!_closed) {
      final scheduler = _scheduler;
      if (scheduler == null) return;

      UpstreamResponse response;
      CancelToken token;
      if (pending != null) {
        response = pending;
        token = pendingToken!;
        pending = null;
        pendingToken = null;
        _workerTokens[id] = token;
        if (scheduler.claim(id) == null) {
          token.cancel();
          continue;
        }
      } else {
        final wait = scheduler.cooldownLeft(id);
        if (wait > 0) {
          await Future<void>.delayed(Duration(milliseconds: wait));
          if (_closed) return;
        }
        if (scheduler.claim(id) == null) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        final runEnd = scheduler.runEndOf(id)!;
        final from = scheduler.tileStart(scheduler.runStartOf(id)!);
        final to = scheduler.tileEnd(runEnd);
        token = _newToken();
        _workerTokens[id] = token;
        debugPrint('[prefetch] worker#$id GET bytes=$from-$to');
        try {
          response = await fetch(
            url: url,
            headers: headers,
            start: from,
            end: to,
            cancelToken: token,
          );
        } catch (error) {
          if (_closed) return;
          debugPrint('[prefetch] worker#$id connect failed: $error');
          scheduler.finishRun(id, newBytes: 0);
          continue;
        }
        if (!_acceptWorkerResponse(id, response, from)) {
          scheduler.finishRun(id, newBytes: 0);
          continue;
        }
      }
      await _pumpUpstream(id, response, token);
    }
  }

  /// 校验 worker 响应确实从认领起点开始，否则写入会错位。
  bool _acceptWorkerResponse(int id, UpstreamResponse response, int from) {
    if (response.statusCode == HttpStatus.partialContent) {
      final start = parseContentRangeStart(response.contentRange);
      final total = parseContentRangeTotal(response.contentRange);
      if (start == null || start != from || (total != null && total != _size)) {
        debugPrint(
          '[prefetch] worker#$id bad range ${response.contentRange} '
          'want=$from',
        );
        return false;
      }
      return true;
    }
    // 200 表示整文件，body 从 0 开始，由 _pumpUpstream 跳过前缀。
    return response.statusCode == HttpStatus.ok;
  }

  Future<void> _pumpUpstream(
    int id,
    UpstreamResponse response,
    CancelToken token,
  ) async {
    final scheduler = _scheduler!;
    final runStart = scheduler.runStartOf(id);
    final runEnd = scheduler.runEndOf(id);
    if (runStart == null || runEnd == null) return;
    var position = scheduler.tileStart(runStart);
    final end = scheduler.tileEnd(runEnd);
    var skip = response.statusCode == HttpStatus.ok ? position : 0;
    var newBytes = 0;
    try {
      await for (final chunk in response.stream) {
        if (_closed || position >= end) break;
        var data = chunk;
        if (skip > 0) {
          if (data.length <= skip) {
            skip -= data.length;
            continue;
          }
          data = data.sublist(skip);
          skip = 0;
        }
        final take = min(data.length, end - position);
        if (take <= 0) break;
        await store.write(
          position,
          take == data.length ? data : data.sublist(0, take),
        );
        scheduler.recordBytes(id, take);
        newBytes += scheduler.markWritten(position, take);
        position += take;
      }
    } on FileSystemException catch (error) {
      // 临时文件被清掉等：整条会话作废，让 mpv 重试。
      if (!_storeDead) {
        _storeDead = true;
        debugPrint('[prefetch] store dead: $error');
      }
    } catch (_) {
      // 连接中断，按未完成处理。
    } finally {
      if (!token.isCancelled) token.cancel();
      if (identical(_workerTokens[id], token)) _workerTokens.remove(id);
    }
    if (_closed) return;
    if (position >= end) {
      scheduler.completeRun(id);
    } else {
      scheduler.finishRun(id, newBytes: newBytes);
    }
  }

  Future<void> _handleSegmented(HttpRequest request, RangeSpec? spec) async {
    final resolved = resolveRange(spec, _size);
    final response = request.response;
    if (resolved is UnsatisfiableRange) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */$_size',
      );
      response.contentLength = 0;
      await response.close();
      _touchIdle();
      return;
    }
    final scheduler = _scheduler;
    if (scheduler == null) {
      await _reply(request, HttpStatus.badGateway, 'not started');
      return;
    }
    final start = resolved is PartialRange ? resolved.start : 0;
    final end = resolved is PartialRange ? resolved.end : _size - 1;

    final readerId = ++_readerSeq;
    scheduler.addReader(readerId, start);
    var cancelled = false;
    unawaited(
      response.done.then<void>(
        (_) => cancelled = true,
        onError: (Object _) => cancelled = true,
      ),
    );

    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, _contentType ?? _defaultContentType);
    if (resolved is PartialRange) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$_size',
      );
    }
    response
      ..contentLength = end - start + 1
      ..bufferOutput = false;

    try {
      await response.flush();
      var position = start;
      while (position <= end && !cancelled && !_closed && !_storeDead) {
        final blockEnd = min(position + kPrefetchBlockBytes, end + 1);
        final wait = scheduler.waitRange(position, blockEnd);
        if (wait != null) await wait;
        final data = await store.read(position, blockEnd - position);
        response.add(data);
        await response.flush();
        position = blockEnd;
      }
      await response.close();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    } finally {
      scheduler.removeReader(readerId);
      _touchIdle();
    }
  }

  Future<void> _handlePassthrough(
    HttpRequest request,
    int start,
    int? end,
  ) async {
    final token = _newToken();
    final response = request.response;
    try {
      final upstream = await fetch(
        url: url,
        headers: headers,
        start: start,
        end: end,
        cancelToken: token,
      );
      response.statusCode = upstream.statusCode;
      if (upstream.contentType != null) {
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          upstream.contentType!,
        );
      }
      if (upstream.contentRange != null) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          upstream.contentRange!,
        );
      }
      response.bufferOutput = false;
      await for (final chunk in upstream.stream) {
        response.add(chunk);
        await response.flush();
      }
      await response.close();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    } finally {
      if (!token.isCancelled) token.cancel();
      _touchIdle();
    }
  }

  Future<void> _reply(HttpRequest request, int status, String body) async {
    request.response
      ..statusCode = status
      ..headers.set(HttpHeaders.contentTypeHeader, 'text/plain')
      ..write(body)
      ..close();
    try {
      await request.response.done;
    } catch (_) {}
  }

  CancelToken _newToken() {
    final token = CancelToken();
    _tokens.add(token);
    return token;
  }

  void _touchIdle() {
    _idleTimer?.cancel();
    if (_closed) return;
    _idleTimer = Timer(const Duration(seconds: 30), () => onIdle(this));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _idleTimer?.cancel();
    _ticker?.cancel();
    _scheduler?.close();
    for (final token in _tokens) {
      if (!token.isCancelled) token.cancel();
    }
    _tokens.clear();
    await Future.wait(_workers).timeout(
      const Duration(seconds: 2),
      onTimeout: () => const [],
    );
    await store.close(delete: true);
  }
}
