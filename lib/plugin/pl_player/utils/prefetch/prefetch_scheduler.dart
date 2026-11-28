import 'dart:async';
import 'dart:math' show min;

/// 分片状态。
const int _pending = 0;
const int _claimed = 1;
const int _written = 2;
const int _failed = 3;

/// 下游等待的粒度。比片小，首字节不必等满一片。
const int kPrefetchBlockBytes = 0x10000;

/// 判速宽限的下限与上限，避开 TCP 慢启动又不至于等太久。
const int kPrefetchSpeedGraceMinMs = 800;
const int kPrefetchSpeedGraceMaxMs = 3000;

/// 判速间隔。
const int kPrefetchSpeedIntervalMs = 500;

/// 连续多少次零字节后放弃该片。
const int kPrefetchMaxZeroStreak = 8;

class PrefetchAborted implements Exception {
  const PrefetchAborted();
}

class PrefetchFailed implements Exception {
  const PrefetchFailed();
}

/// 分片调度器。全部方法同步，内部没有 `await`，因此认领不会被打断。
class PrefetchScheduler {
  PrefetchScheduler({
    required this.totalSize,
    required this.tileBytes,
    required this.minChunkBytes,
    required this.maxWorkers,
    required this.minSpeedBytesPerSec,
    required this.cooldownMs,
    required this.nowMs,
  }) : tileCount = (totalSize + tileBytes - 1) ~/ tileBytes,
       blockCount = (totalSize + kPrefetchBlockBytes - 1) ~/ kPrefetchBlockBytes,
       _state = List<int>.filled(
         (totalSize + tileBytes - 1) ~/ tileBytes,
         _pending,
       ),
       _blockWritten = List<int>.filled(
         (totalSize + kPrefetchBlockBytes - 1) ~/ kPrefetchBlockBytes,
         0,
       ),
       _blockWaiters = List<Completer<void>?>.filled(
         (totalSize + kPrefetchBlockBytes - 1) ~/ kPrefetchBlockBytes,
         null,
       ),
       _tileWritten = List<int>.filled(
         (totalSize + tileBytes - 1) ~/ tileBytes,
         0,
       ) {
    // 整段比最小分片还小时只开一个 worker，避免 1KB 也并发。
    effectiveMaxWorkers = totalSize < minChunkBytes ? 1 : maxWorkers;
    // 宽限取「跑完一片预期耗时的三分之一」，片小/阈值高时也能真正判速。
    final expectedMs = minSpeedBytesPerSec > 0
        ? tileBytes * 1000 ~/ minSpeedBytesPerSec
        : kPrefetchSpeedGraceMaxMs;
    speedGraceMs = (expectedMs ~/ 3).clamp(
      kPrefetchSpeedGraceMinMs,
      kPrefetchSpeedGraceMaxMs,
    );
    for (var i = 0; i < effectiveMaxWorkers; i++) {
      // 首批连接不受冷却限制。
      _nextConnectAt[i] = 0;
    }
  }

  final int totalSize;
  final int tileBytes;
  final int minChunkBytes;
  final int maxWorkers;
  final int minSpeedBytesPerSec;
  final int cooldownMs;
  final int Function() nowMs;

  final int tileCount;
  final int blockCount;
  late final int effectiveMaxWorkers;
  late final int speedGraceMs;

  final List<int> _state;
  final List<int> _blockWritten;
  final List<Completer<void>?> _blockWaiters;
  final List<int> _tileWritten;

  final Map<int, int> _nextConnectAt = {};
  final Map<int, int> _connectAt = {};
  final Map<int, int> _windowBytes = {};
  final Map<int, int> _lastCheckAt = {};
  final Map<int, int> _zeroStreak = {};
  final Map<int, int> _runStart = {};
  final Map<int, int> _runEnd = {};
  final Map<int, int> _readers = {};

  bool _closed = false;

  bool get closed => _closed;

  int get frontier {
    if (_readers.isEmpty) return 0;
    // 跟着最近在动的那条 reader 走：seek 后旧连接还挂着时，取最小偏移会把
    // 预取钉在旧位置，只能顺序读到位。
    final active = _activeReader;
    if (active != null) {
      final offset = _readers[active];
      if (offset != null) return offset;
    }
    var value = totalSize;
    for (final offset in _readers.values) {
      if (offset < value) value = offset;
    }
    return value;
  }

  int? _activeReader;

  int tileStart(int tile) => tile * tileBytes;

  int tileEnd(int tile) => min((tile + 1) * tileBytes, totalSize);

  int tileLength(int tile) => tileEnd(tile) - tileStart(tile);

  int blockLength(int block) =>
      min((block + 1) * kPrefetchBlockBytes, totalSize) -
      block * kPrefetchBlockBytes;

  bool isTileWritten(int tile) => _state[tile] == _written;

  bool isTileFailed(int tile) => _state[tile] == _failed;

  /// 距离该 worker 允许再次连接还有多少毫秒。
  int cooldownLeft(int workerId) {
    final left = (_nextConnectAt[workerId] ?? 0) - nowMs();
    return left > 0 ? left : 0;
  }

  int? runStartOf(int workerId) => _runStart[workerId];

  int? runEndOf(int workerId) => _runEnd[workerId];

  void addReader(int readerId, int offset) {
    _readers[readerId] = offset;
    _activeReader = readerId;
  }

  void updateReader(int readerId, int offset) {
    _readers[readerId] = offset;
    _activeReader = readerId;
  }

  void removeReader(int readerId) {
    _readers.remove(readerId);
    if (_activeReader == readerId) _activeReader = null;
  }

  bool get hasReaders => _readers.isNotEmpty;

  /// 认领一段连续空闲片。返回起始片号；被冷却挡住或没有可认领的片时返回 null。
  int? claim(int workerId) {
    if (_closed) return null;
    final now = nowMs();
    if (now < (_nextConnectAt[workerId] ?? 0)) return null;

    final from = frontier;
    var tile = from ~/ tileBytes;
    while (tile < tileCount && _state[tile] != _pending) {
      tile++;
    }
    if (tile >= tileCount) return null;

    final windowEnd = from + windowBytes;
    var end = tile;
    while (end + 1 < tileCount &&
        _state[end + 1] == _pending &&
        tileStart(end + 1) < windowEnd &&
        tileStart(end + 1) - tileStart(tile) < tileBytes * 4) {
      end++;
    }
    // 尾部不足一片时并进这一段，避免末尾再开一条连接。只并入仍空闲的片，
    // 否则会把别的 worker 已认领/已写完的片重新置为 claimed。
    if (totalSize - tileEnd(end) < minChunkBytes) {
      while (end + 1 < tileCount && _state[end + 1] == _pending) {
        end++;
      }
    }
    if (tileEnd(end) - tileStart(tile) < minChunkBytes && tileEnd(end) < totalSize) {
      return null;
    }

    for (var i = tile; i <= end; i++) {
      _state[i] = _claimed;
    }
    _runStart[workerId] = tile;
    _runEnd[workerId] = end;
    _connectAt[workerId] = now;
    _lastCheckAt[workerId] = now;
    _windowBytes[workerId] = 0;
    return tile;
  }

  int get windowBytes => effectiveMaxWorkers * tileBytes;

  /// 连接结束（正常或异常）。[newBytes] 为 0 时累计无进展次数。
  /// [retryAfterMs] 可覆盖本次冷却（上游 429 的 Retry-After）。
  void finishRun(int workerId, {required int newBytes, int? retryAfterMs}) {
    final start = _runStart.remove(workerId);
    final end = _runEnd.remove(workerId);
    if (start != null && end != null) {
      for (var i = start; i <= end; i++) {
        if (_state[i] == _claimed) _state[i] = _pending;
      }
    }
    _windowBytes[workerId] = 0;
    final wait = retryAfterMs != null && retryAfterMs > cooldownMs
        ? retryAfterMs
        : cooldownMs;
    _nextConnectAt[workerId] = nowMs() + wait;
    if (newBytes > 0) {
      _zeroStreak[workerId] = 0;
    } else {
      final streak = (_zeroStreak[workerId] ?? 0) + 1;
      _zeroStreak[workerId] = streak;
      if (streak >= kPrefetchMaxZeroStreak && start != null && end != null) {
        for (var i = start; i <= end; i++) {
          if (_state[i] == _pending) _state[i] = _failed;
        }
        _failWaiters(start, end);
      }
    }
  }

  /// 正常跑完一段。
  void completeRun(int workerId) {
    final start = _runStart.remove(workerId);
    final end = _runEnd.remove(workerId);
    if (start != null && end != null) {
      for (var i = start; i <= end; i++) {
        if (_state[i] == _claimed) _state[i] = _written;
      }
    }
    _windowBytes[workerId] = 0;
    _nextConnectAt[workerId] = nowMs() + cooldownMs;
    _zeroStreak[workerId] = 0;
  }

  void recordBytes(int workerId, int bytes) {
    _windowBytes[workerId] = (_windowBytes[workerId] ?? 0) + bytes;
  }

  /// 返回需要断开的 worker。冷却到期后仍在重连的 worker 也会被断开重连。
  List<int> tick() {
    if (_closed) return const [];
    final now = nowMs();
    final abort = <int>[];
    for (final workerId in _runStart.keys.toList()) {
      final connectAt = _connectAt[workerId] ?? now;
      final lastCheck = _lastCheckAt[workerId] ?? now;
      final elapsed = now - lastCheck;
      if (elapsed < kPrefetchSpeedIntervalMs) continue;
      final bytes = _windowBytes[workerId] ?? 0;
      _windowBytes[workerId] = 0;
      _lastCheckAt[workerId] = now;
      if (minSpeedBytesPerSec > 0 &&
          now - connectAt >= speedGraceMs &&
          bytes * 1000 ~/ elapsed < minSpeedBytesPerSec) {
        abort.add(workerId);
      }
    }
    return abort;
  }

  /// 记录已写入的字节并唤醒等待者，返回其中真正新增的字节数。
  ///
  /// 重连后 worker 会从片首重写已写过的前缀，这里按片内已写长度去重，
  /// 否则重复前缀会被当成进展，永远触发不了放弃。
  int markWritten(int offset, int length) {
    var pos = offset;
    final end = offset + length;
    var fresh = 0;
    while (pos < end) {
      final tile = pos ~/ tileBytes;
      final base = tileStart(tile);
      final covered = _tileWritten[tile];
      final relative = pos - base;
      if (relative < covered) {
        pos = min(end, base + covered);
        continue;
      }
      final block = pos ~/ kPrefetchBlockBytes;
      final blockEnd = block * kPrefetchBlockBytes + blockLength(block);
      // 同时按片末截断：一段可以跨片，若不截断，前一片的已写长度会越过片长，
      // 下一片的开头就不会被计入，重试时还会重复计数。
      final take = min(min(end, blockEnd), base + tileLength(tile)) - pos;
      _blockWritten[block] += take;
      _tileWritten[tile] = relative + take;
      fresh += take;
      pos += take;
      if (_blockWritten[block] >= blockLength(block)) {
        final waiter = _blockWaiters[block];
        if (waiter != null && !waiter.isCompleted) waiter.complete();
        _blockWaiters[block] = null;
      }
    }
    return fresh;
  }

  /// 等待 [start, end) 全部写完。已写完时返回 null；落在已放弃的片上直接报错。
  Future<void>? waitRange(int start, int end) {
    final futures = <Future<void>>[];
    for (var block = start ~/ kPrefetchBlockBytes;
        block <= (end - 1) ~/ kPrefetchBlockBytes;
        block++) {
      if (_blockWritten[block] >= blockLength(block)) continue;
      // 一个 block 可能跨两个片（tileBytes 不是 block 的整数倍），
      // 必须检查它覆盖到的所有片，否则后一个片已失败时这里会永久等待。
      final firstTile = block * kPrefetchBlockBytes ~/ tileBytes;
      final lastTile =
          (block * kPrefetchBlockBytes + blockLength(block) - 1) ~/ tileBytes;
      for (var tile = firstTile; tile <= lastTile; tile++) {
        if (_state[tile] == _failed) {
          return Future.error(const PrefetchFailed());
        }
      }
      futures.add((_blockWaiters[block] ??= Completer<void>()).future);
    }
    if (futures.isEmpty) return null;
    return Future.wait(futures);
  }

  void _failWaiters(int startTile, int endTile) {
    final first = tileStart(startTile) ~/ kPrefetchBlockBytes;
    final last = (tileEnd(endTile) - 1) ~/ kPrefetchBlockBytes;
    for (var block = first; block <= last; block++) {
      final waiter = _blockWaiters[block];
      if (waiter != null && !waiter.isCompleted) {
        waiter.completeError(const PrefetchFailed());
      }
      _blockWaiters[block] = null;
    }
  }

  /// 把已放弃的片重新排队，让 worker 再试一次。
  ///
  /// 放弃的片不会再被认领，若不复活，一次持续 8 轮的网络抖动就会让该区域
  /// 在会话余下的生命周期里永久读不出来。
  void reviveFailed() {
    if (_closed) return;
    for (var i = 0; i < tileCount; i++) {
      if (_state[i] == _failed) _state[i] = _pending;
    }
    _zeroStreak.clear();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (var block = 0; block < blockCount; block++) {
      final waiter = _blockWaiters[block];
      if (waiter != null && !waiter.isCompleted) {
        waiter.completeError(const PrefetchAborted());
      }
      _blockWaiters[block] = null;
    }
  }
}
