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
    this.contentLength,
    this.retryAfter,
  });

  final int statusCode;
  final Stream<List<int>> stream;
  final String? contentRange;
  final String? contentType;
  final int? contentLength;
  final String? retryAfter;
}

typedef UpstreamFetch = Future<UpstreamResponse> Function({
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
    this.onDead,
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

  /// 存储不可用（临时文件被删/磁盘满）时通知外部销毁本会话。
  final void Function(PrefetchSession session)? onDead;

  bool _started = false;
  bool _passthrough = false;
  bool _closed = false;
  bool _storeDead = false;
  bool _deadNotified = false;
  bool _storeOpened = false;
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

  /// 探测完成但还没有下游请求时不放 worker，避免从 0 白下载一大段。
  bool _spawnPending = false;
  UpstreamResponse? _heldInitial;
  CancelToken? _heldToken;
  int _heldStart = 0;

  bool get closed => _closed;

  bool get passthrough => _passthrough;

  int get size => _size;

  PrefetchScheduler? get scheduler => _scheduler;

  /// 预热：提前跑一次上游探测，省掉首帧前的连接往返。
  ///
  /// 失败不能污染会话，否则首个真实请求会一直拿到预热的错误码。
  Future<void> warmUp() async {
    if (_started || _closed) return;
    try {
      await _ensureStarted(0);
    } catch (_) {
      if (!_started && !_closed) _startError = null;
    }
  }

  /// 第一个下游请求到达时才真正开始预取。
  void _flushSpawn() {
    if (!_spawnPending || _closed) return;
    _spawnPending = false;
    final initial = _heldInitial;
    final token = _heldToken;
    final start = _heldStart;
    _heldInitial = null;
    _heldToken = null;
    _spawnWorkers(initial: initial, initialToken: token, initialStart: start);
  }

  String get _defaultContentType =>
      kind == MediaKind.audio ? 'audio/mp4' : 'video/mp4';

  Future<void> handle(HttpRequest request) async {
    _idleTimer?.cancel();
    if (_closed) {
      await _reply(request, HttpStatus.gone, 'session closed');
      return;
    }
    final spec = parseRangeHeader(
      request.headers.value(HttpHeaders.rangeHeader),
    );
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
    if (_closed) {
      // 启动期间被关闭：必须给在途请求一个终态，否则客户端会一直挂着。
      await _reply(request, HttpStatus.gone, 'session closed');
      return;
    }
    if (_startError case final status?) {
      await _reply(request, status, 'upstream $status');
      _touchIdle();
      return;
    }
    _flushSpawn();
    if (_passthrough) {
      var passStart = start;
      int? passEnd = switch (spec) {
        ByteRange(:final end) => end,
        _ => null,
      };
      // 后缀区间要按总长换算，否则透传会把整文件发回去。
      if (spec is SuffixRange && _size > 0) {
        passStart = (_size - spec.length).clamp(0, _size - 1);
        passEnd = _size - 1;
      }
      await _handlePassthrough(request, passStart, passEnd);
      return;
    }
    await _handleSegmented(request, spec);
  }

  Future<void> _handleHead(HttpRequest request) async {
    try {
      await _ensureStarted(0);
    } catch (error) {
      // 探测失败不能当成 0 字节文件回空 200，否则客户端会把失败当成功。
      debugPrint('[prefetch] HEAD start failed: $error');
      _startError ??= HttpStatus.badGateway;
    }
    final response = request.response;
    if (_closed) {
      // 探测期间被关闭：与 GET 一样给终态，别回一个已经作废的 200。
      response.statusCode = HttpStatus.gone;
      await response.close();
      return;
    }
    if (_startError case final status?) {
      response.statusCode = status;
      await response.close();
      return;
    }
    if (_passthrough) {
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        _contentType ?? _defaultContentType,
      );
      // 探测已经拿到总长时（如临时文件打不开而退化透传）仍要如实报长度。
      if (_size > 0) {
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        response.contentLength = _size;
      }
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
    _startError = null;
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
        // 先记下总长与类型：即使随后退化为透传，HEAD 也能如实报出元数据。
        _size = total;
        _contentType = response.contentType;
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
        if (!_acceptStartResponse(response, aligned)) {
          token.cancel();
          _startError = HttpStatus.badGateway;
          debugPrint(
            '[prefetch] invalid initial response range '
            '${response.contentRange} want=$aligned',
          );
          return;
        }
        debugPrint(
          '[prefetch/${kind.name}] start size=$total threads=${config.threads} '
          'tile=$tile minChunk=${config.minChunkBytes}',
        );
        if (!_storeOpened) {
          _storeOpened = true;
          if (!await _openStore(total, token)) return;
        }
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
          prefetchWindowBytes: config.windowBytes,
          nowMs: nowMs,
        );
        _scheduler = scheduler;
        _started = true;
        _spawnPending = true;
        _heldInitial = response;
        _heldToken = token;
        _heldStart = aligned;
        return;
      }
    }
    if (response.statusCode == HttpStatus.ok) {
      // 不支持分段：丢掉这次响应，后续每个请求各自直连上游。
      debugPrint('[prefetch] upstream ignores Range -> passthrough');
      // 200 也带总长时记下来，后缀区间和 HEAD 都要用。
      _size = response.contentLength ?? 0;
      _contentType = response.contentType ?? _contentType;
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
        // 首个请求越界时上游只回了总长，仍要建调度器，否则后续请求没有分片可读。
        if (total > 0) {
          if (!_storeOpened) {
            _storeOpened = true;
            if (!await _openStore(total, token)) return;
          }
          if (_closed) {
            await store.close(delete: true);
            return;
          }
          _scheduler = PrefetchScheduler(
            totalSize: total,
            tileBytes: config.tileFor(total),
            minChunkBytes: config.minChunkBytes,
            maxWorkers: config.threads,
            minSpeedBytesPerSec: config.minSpeedBytesPerSec,
            cooldownMs: config.cooldownMs,
            prefetchWindowBytes: config.windowBytes,
            nowMs: nowMs,
          );
          _spawnPending = true;
        }
        return;
      }
    }
    token.cancel();
    _startError = response.statusCode >= 400
        ? response.statusCode
        : HttpStatus.badGateway;
    debugPrint('[prefetch] start failed status=${response.statusCode}');
  }

  /// 打开临时文件；失败时整条会话退化为透传，避免 502 循环。
  Future<bool> _openStore(int total, CancelToken token) async {
    try {
      await store.open(total);
      return true;
    } catch (error) {
      debugPrint('[prefetch] store open failed: $error -> passthrough');
      token.cancel();
      _passthrough = true;
      _started = true;
      return false;
    }
  }

  void _spawnWorkers({
    UpstreamResponse? initial,
    CancelToken? initialToken,
    int initialStart = 0,
  }) {
    final scheduler = _scheduler!;
    for (var id = 0; id < scheduler.effectiveMaxWorkers; id++) {
      _workers.add(
        _workerLoop(
          id,
          initial: id == 0 ? initial : null,
          initialToken: id == 0 ? initialToken : null,
          initialStart: initialStart,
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
    if (kDebugMode) {
      debugPrint(
        '[prefetch/${kind.name}] tick head=${scheduler.frontier} '
        'active=${_workerTokens.length}',
      );
    }
    for (final id in scheduler.tick()) {
      debugPrint(
        '[prefetch/${kind.name}] preempt worker#$id '
        'head=${scheduler.frontier}',
      );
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
      debugPrint('[prefetch/${kind.name}] worker#$id abort (slow)');
      token.cancel();
    }
  }

  Future<void> _workerLoop(
    int id, {
    UpstreamResponse? initial,
    CancelToken? initialToken,
    int initialStart = 0,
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
        final claimed = scheduler.claim(id);
        // 预热响应从 initialStart 开始；认领到的不是那一片就不能直接写，
        // 否则数据会落到错位的偏移上。
        if (claimed == null ||
            scheduler.runFromOf(id) != initialStart) {
          if (claimed != null) scheduler.abandonRun(id);
          token.cancel();
          pending = null;
          pendingToken = null;
          continue;
        }
      } else {
        // 冷却分段睡：seek 把冷却提前放开时能立刻回来，不用等满整段。
        var wait = scheduler.cooldownLeft(id);
        while (wait > 0) {
          await Future<void>.delayed(
            Duration(milliseconds: wait < 200 ? wait : 200),
          );
          if (_closed) return;
          wait = scheduler.cooldownLeft(id);
        }
        if (scheduler.claim(id) == null) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        final runEnd = scheduler.runEndOf(id)!;
        final from = scheduler.runFromOf(id)!;
        // tileEnd 是排他末位，HTTP Range 要的是闭区间末位。
        final to = scheduler.tileEnd(runEnd) - 1;
        token = _newToken();
        _workerTokens[id] = token;
        debugPrint('[prefetch/${kind.name}] worker#$id GET bytes=$from-$to');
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
          debugPrint('[prefetch/${kind.name}] worker#$id connect failed: $error');
          // 不取消的话这个 token 会一直留在 _tokens 里，连续失败会无界增长。
          token.cancel();
          if (identical(_workerTokens[id], token)) _workerTokens.remove(id);
          scheduler.finishRun(id, newBytes: 0);
          continue;
        }
        if (response.statusCode == HttpStatus.tooManyRequests) {
          final wait = _retryAfterMs(response.retryAfter);
          debugPrint('[prefetch/${kind.name}] worker#$id 429 wait=${wait}ms');
          // 丢弃响应前先断开，否则重复 429 会一直占着上游连接。
          token.cancel();
          scheduler.finishRun(id, newBytes: 0, retryAfterMs: wait);
          continue;
        }
        if (!_acceptWorkerResponse(id, response, from)) {
          token.cancel();
          scheduler.finishRun(id, newBytes: 0);
          continue;
        }
      }
      await _pumpUpstream(id, response, token);
    }
  }

  static const int _maxRetryAfterMs = 30000;

  /// 下游写入/上游静默的容忍上限，用来发现已经断开的客户端。
  /// 上下游空闲上限。mpv 暂停或切后台时下游 flush 会阻塞，取值要大于
  /// 常见的暂停时长；超时后硬断连接而不是干净关闭。
  static const Duration _idleTimeout = Duration(minutes: 5);

  /// 等待分片写入的上限。超过说明没人再写这段，别让读端无限挂住。
  static const Duration _waitTimeout = Duration(seconds: 30);

  /// 中途失败时硬断连接。干净 close 会让客户端把截断当成正常 EOF，
  /// mpv 会把这条流标记成播完，之后再也不出画面（音频流另开，仍正常）。
  Future<void> _abortResponse(HttpResponse response) async {
    try {
      final socket = await response.detachSocket(writeHeaders: false);
      socket.destroy();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  int? _retryAfterMs(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null) {
      return (seconds * 1000).clamp(0, _maxRetryAfterMs);
    }
    try {
      final at = HttpDate.parse(value);
      final delta = at.difference(DateTime.now()).inMilliseconds;
      return delta.clamp(0, _maxRetryAfterMs);
    } catch (_) {
      return null;
    }
  }

  /// 校验启动阶段的响应确实能从对齐后的片首开始写入。
  bool _acceptStartResponse(UpstreamResponse response, int from) {
    if (response.statusCode == HttpStatus.partialContent) {
      final start = parseContentRangeStart(response.contentRange);
      final total = parseContentRangeTotal(response.contentRange);
      return start == from && total == _size;
    }
    if (response.statusCode == HttpStatus.ok) {
      final length = response.contentLength;
      return length == null || length == _size;
    }
    return false;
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
    if (response.statusCode != HttpStatus.ok) return false;
    final length = response.contentLength;
    if (length != null && length != _size) {
      debugPrint('[prefetch/${kind.name}] worker#$id 200 length=$length want=$_size');
      return false;
    }
    return true;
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
    var position = scheduler.runFromOf(id) ?? scheduler.tileStart(runStart);
    final end = scheduler.tileEnd(runEnd);
    var skip = response.statusCode == HttpStatus.ok ? position : 0;
    var newBytes = 0;
    final t0 = DateTime.now();
    var first = true;
    try {
      await for (final chunk in response.stream) {
        if (_closed || position >= end) break;
        if (first) {
          first = false;
          debugPrint(
            '[prefetch/${kind.name}] worker#$id first byte '
            '+${DateTime.now().difference(t0).inMilliseconds}ms',
          );
        }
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
        _notifyDead();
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
    final start = resolved is PartialRange ? resolved.start : 0;
    final end = resolved is PartialRange ? resolved.end : _size - 1;
    final scheduler = _scheduler;
    if (scheduler == null) {
      // 零字节文件没有分片可读：带 Range 回 416，不带 Range 回空 200。
      // 其余情况（首个请求越界后会话没有调度器）本次直接透传，避免永久 502。
      if (_size == 0) {
        if (spec == null) {
          response.statusCode = HttpStatus.ok;
        } else {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */0');
        }
        response.contentLength = 0;
        await response.close();
        _touchIdle();
        return;
      }
      await _handlePassthrough(request, start, end);
      return;
    }

    final readerId = ++_readerSeq;
    final before = scheduler.frontier;
    scheduler.addReader(readerId, start);
    debugPrint(
      '[prefetch/${kind.name}] reader#$readerId open start=$start '
      'frontier=${scheduler.frontier}',
    );
    // seek 跳得远时立刻抢占，别等下一次 tick，首帧能早一个 tick 出来。
    if ((scheduler.frontier - before).abs() > scheduler.windowBytes ~/ 2) {
      _onTick();
    }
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

    var position = start;
    try {
      await response.flush().timeout(_idleTimeout);
      while (position <= end && !cancelled && !_closed && !_storeDead) {
        final blockEnd = min(position + kPrefetchBlockBytes, end + 1);
        final wait = scheduler.waitRange(position, blockEnd);
        if (wait != null) {
          await wait.timeout(_waitTimeout, onTimeout: () {
            throw const PrefetchFailed();
          });
        }
        var data = await store.read(position, blockEnd - position);
        // 少发字节会让响应短于 Content-Length，客户端会把截断当成 EOF。
        var tries = 0;
        while (data.length < blockEnd - position && tries++ < 5) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          data = await store.read(position, blockEnd - position);
        }
        if (data.length < blockEnd - position) {
          throw const FileSystemException('short store read');
        }
        response.add(data);
        await response.flush().timeout(_idleTimeout);
        position = blockEnd;
        // 让 frontier 跟着读取位置走，预取窗口才能跟着播放推进。
        scheduler.updateReader(readerId, position);
      }
      await response.close().timeout(_idleTimeout);
    } on PrefetchFailed {
      // 放弃的片重新排队，让 worker 再试，避免会话余下生命周期永久读不出。
      debugPrint('[prefetch/${kind.name}] reader#$readerId failed');
      scheduler.reviveFailed();
      await _abortResponse(response);
    } catch (error) {
      debugPrint('[prefetch/${kind.name}] reader#$readerId error $error');
      // 临时文件被清掉时读会抛 FileSystemException：整条会话作废，让下一个
      // 请求重建，否则会一直读同一个已删除的文件。
      if (error is FileSystemException && !_storeDead) {
        _storeDead = true;
        debugPrint('[prefetch] store read failed: $error');
        _notifyDead();
      }
      await _abortResponse(response);
    } finally {
      debugPrint(
        '[prefetch/${kind.name}] reader#$readerId close '
        'at=$position/$end cancelled=$cancelled size=$_size',
      );
      scheduler.removeReader(readerId);
      if (_storeDead) {
        _notifyDead();
      } else {
        _touchIdle();
      }
    }
  }

  Future<void> _handlePassthrough(
    HttpRequest request,
    int start,
    int? end,
  ) async {
    final token = _newToken();
    final response = request.response;
    // 下游断开（seek/切源）时上游 fetch 可能还卡在建连阶段，这里主动取消。
    unawaited(
      response.done.then<void>(
        (_) => token.cancel(),
        onError: (Object _) => token.cancel(),
      ),
    );
    try {
      final upstream = await fetch(
        url: url,
        headers: headers,
        start: start,
        end: end,
        cancelToken: token,
      );
      if (upstream.contentType != null) {
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          upstream.contentType!,
        );
      }
      // 上游忽略 Range 回了 200 时，按请求区间自己裁，别把整文件塞给 mpv。
      final total = upstream.contentLength ?? (_size > 0 ? _size : null);
      var skip = 0;
      int? limit;
      if (upstream.statusCode == HttpStatus.ok && (start > 0 || end != null)) {
        if (total != null) {
          if (_size == 0) _size = total;
          if (start >= total) {
            response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes */$total',
            );
            await response.close().timeout(_idleTimeout);
            return;
          }
          final last = end == null || end >= total ? total - 1 : end;
          response.statusCode = HttpStatus.partialContent;
          response.headers
            ..set(HttpHeaders.contentRangeHeader, 'bytes $start-$last/$total')
            ..set(HttpHeaders.acceptRangesHeader, 'bytes');
          response.contentLength = last - start + 1;
          skip = start;
          limit = last - start + 1;
        } else {
          // 总长未知（chunked）：给不出 Content-Range，只能仍回 200，
          // 但请求区间是明确的，至少把前后多余的部分裁掉。
          skip = start;
          if (end != null) limit = end - start + 1;
        }
      } else {
        response.statusCode = upstream.statusCode;
        if (upstream.contentRange != null) {
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            upstream.contentRange!,
          );
        }
        if (upstream.contentLength != null) {
          response.contentLength = upstream.contentLength!;
        }
      }
      response.bufferOutput = false;
      // 下游断开后 socket 被销毁，写入会被静默丢弃、flush 永不完成，
      // 而 response.done 要等 close() 才触发，只能靠超时发现。
      await for (final chunk in upstream.stream.timeout(_idleTimeout)) {
        var data = chunk;
        if (skip > 0) {
          if (data.length <= skip) {
            skip -= data.length;
            continue;
          }
          data = data.sublist(skip);
          skip = 0;
        }
        if (limit != null) {
          if (data.length >= limit) {
            data = data.sublist(0, limit);
            limit = 0;
          } else {
            limit -= data.length;
          }
        }
        response.add(data);
        await response.flush().timeout(_idleTimeout);
        if (limit == 0) break;
      }
      await response.close().timeout(_idleTimeout);
    } catch (_) {
      // 已经发过 headers 的响应不能干净关闭，否则客户端把截断当成 EOF。
      await _abortResponse(response);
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
    _tokens.removeWhere((token) => token.isCancelled);
    final token = CancelToken();
    _tokens.add(token);
    return token;
  }

  /// 无读端多久后销毁。切后台时 mpv 会断开连接，但回来时要重载同一地址：
  /// 留够时间，重载就能复用会话和临时文件，不必从空缓存重新下载。
  static const Duration _idleClose = Duration(minutes: 10);

  void _touchIdle() {
    _idleTimer?.cancel();
    if (_closed) return;
    _idleTimer = Timer(_idleClose, () {
      // 下游还连着（暂停、卡顿等待中）就别销毁，否则恢复时要从头重新拉。
      if (_scheduler?.hasReaders ?? false) {
        _touchIdle();
        return;
      }
      onIdle(this);
    });
  }

  void _notifyDead() {
    if (_deadNotified || _closed) return;
    _deadNotified = true;
    onDead?.call(this);
  }

  Future<void>? _closing;

  /// 幂等：重复调用等待同一次关闭，避免调用方在 worker 退出前就继续。
  Future<void> close() => _closing ??= _doClose();

  Future<void> _doClose() async {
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
