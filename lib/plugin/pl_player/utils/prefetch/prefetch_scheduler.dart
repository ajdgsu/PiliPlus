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
    required this.prefetchWindowBytes,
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
       ),
       _tileFrom = List<int>.filled(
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

  /// 前沿之后还要预取多少字节。要大于 mpv 的 demuxer 缓存，否则 mpv 读一停
  /// 预取就跟着停。
  final int prefetchWindowBytes;

  final int Function() nowMs;

  final int tileCount;
  final int blockCount;
  late final int effectiveMaxWorkers;
  late final int speedGraceMs;

  final List<int> _state;
  final List<int> _blockWritten;
  final List<Completer<void>?> _blockWaiters;
  final List<int> _tileWritten;
  /// 片内仍缺的前缀长度。seek 落在片中间时，worker 从播放位置起拉，
  /// 片首那段要等后续认领补回来。
  final List<int> _tileFrom;
  final Map<int, int> _runFrom = {};

  final Map<int, int> _nextConnectAt = {};
  final Map<int, int> _connectAt = {};
  final Map<int, int> _windowBytes = {};
  final Map<int, int> _lastCheckAt = {};
  final Map<int, int> _zeroStreak = {};
  final Map<int, int> _runStart = {};
  final Map<int, int> _runEnd = {};
  final Map<int, int> _readers = {};
  /// 因播放位置跳走而被主动断开的 worker，重连不该吃冷却。
  final Set<int> _preempted = {};

  bool _closed = false;

  bool get closed => _closed;

  /// 播放位置（字节）。只跟着「最近新开的 reader」走。
  ///
  /// 不取所有 reader 的最小偏移：seek 后旧连接还挂着时会被钉在旧位置。
  /// 也不能让任意 reader 的每次读取都抢走位置：mpv 会同时开着读文件头的
  /// 那条连接，它每 64KB 更新一次，抢过去就等于没有 seek。
  int get frontier => _playhead.clamp(0, totalSize);

  int _playhead = 0;
  int? _lastHead;
  int? _activeReader;
  int _readerTick = 0;
  final Map<int, int> _readerTicks = {};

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

  /// 本次认领的实际起始字节（可能落在片中间）。
  int? runFromOf(int workerId) => _runFrom[workerId];

  int? runEndOf(int workerId) => _runEnd[workerId];

  void addReader(int readerId, int offset) {
    _readers[readerId] = offset;
    _readerTicks[readerId] = ++_readerTick;
    _activeReader = readerId;
    _playhead = offset;
  }

  void updateReader(int readerId, int offset) {
    _readers[readerId] = offset;
    _readerTicks[readerId] = ++_readerTick;
    if (readerId == _activeReader) _playhead = offset;
  }

  void removeReader(int readerId) {
    _readers.remove(readerId);
    _readerTicks.remove(readerId);
    if (_activeReader != readerId) return;
    _activeReader = null;
    // 当前 reader 关掉后交给最近还在读的那条，别把位置甩回 0。
    int? best;
    var bestTick = -1;
    for (final entry in _readerTicks.entries) {
      if (entry.value > bestTick) {
        bestTick = entry.value;
        best = entry.key;
      }
    }
    if (best != null) {
      _activeReader = best;
      _playhead = _readers[best] ?? _playhead;
    }
  }

  bool get hasReaders => _readers.isNotEmpty;

  /// 认领一段连续空闲片。返回起始片号；被冷却挡住或没有可认领的片时返回 null。
  int? claim(int workerId) {
    if (_closed) return null;
    final now = nowMs();
    if (now < (_nextConnectAt[workerId] ?? 0)) return null;

    final head = frontier;
    final ahead = head + prefetchWindowBytes;
    // seek 回退后旧位置可能还有没写完的片，向后留一点余量。
    final behind = head - prefetchWindowBytes ~/ 4;
    final tile = _nearestPendingTile(head, behind < 0 ? 0 : behind, ahead);
    if (tile == null) return null;

    // 从最近的片往后并成一段，避免一条连接只搬一片；上限两片，
    // 让连接尽快回到池子里去认领更靠前的位置。
    var end = tile;
    while (end + 1 < tileCount &&
        _state[end + 1] == _pending &&
        tileStart(end + 1) < ahead &&
        tileEnd(end + 1) - tileStart(tile) <= tileBytes * 2) {
      end++;
    }
    // 尾部不足一片时并进这一段，避免末尾再开一条连接。只并入仍空闲的片，
    // 否则会把别的 worker 已认领/已写完的片重新置为 claimed。
    if (totalSize - tileEnd(end) < minChunkBytes) {
      while (end + 1 < tileCount && _state[end + 1] == _pending) {
        end++;
      }
    }

    // 首片从播放位置开始拉：否则 seek 落在片尾时，读端要等整片下载完
    // 才拿到第一个字节。起点必须对齐到 block，读端是按 block 等数据的，
    // 从 block 中间开始会让那个 block 永远凑不满。
    final headOffset = frontier ~/ kPrefetchBlockBytes * kPrefetchBlockBytes;
    var from = headOffset > tileStart(tile) && headOffset < tileEnd(tile)
        ? headOffset
        : tileStart(tile);
    // 片首还缺一段时必须从片首补起：否则每次都从播放位置重新起拉，片首
    // 永远补不上，整片也就永远完不成。
    if (_tileFrom[tile] > 0) from = tileStart(tile);
    final rel = from - tileStart(tile);
    // 起点不在已写区间里（首次片内认领、或 seek 跳到片内更后面）时必须挪
    // base 并清零：已写长度是从 base 连续算的，否则中间没写的那段会被当成
    // 已写，读出来就是稀疏文件的零字节。
    if (rel < _tileFrom[tile] || rel > _tileFrom[tile] + _tileWritten[tile]) {
      _tileFrom[tile] = rel;
      _tileWritten[tile] = 0;
    }
    _runFrom[workerId] = from;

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

  int get windowBytes => prefetchWindowBytes;

  /// 找离 [head] 最近的可认领片：先向前（播放推进方向），再向后。
  ///
  /// 从前沿顺序向后扫会在 seek 之后白等：worker 守着旧的远端片不放，
  /// 播放位置附近的片没人认领，首帧要等一整片下载完。
  int? _nearestPendingTile(int head, int behind, int ahead) {
    final from = head ~/ tileBytes;
    for (var d = 0; from + d < tileCount; d++) {
      final tile = from + d;
      if (tileStart(tile) >= ahead) break;
      if (_state[tile] == _pending) return tile;
    }
    for (var tile = from - 1; tile >= 0; tile--) {
      if (tileEnd(tile) <= behind) break;
      if (_state[tile] == _pending) return tile;
    }
    return null;
  }

  /// 连接结束（正常或异常）。[newBytes] 为 0 时累计无进展次数。
  /// [retryAfterMs] 可覆盖本次冷却（上游 429 的 Retry-After）。
  void finishRun(int workerId, {required int newBytes, int? retryAfterMs}) {
    final start = _runStart.remove(workerId);
    final end = _runEnd.remove(workerId);
    _runFrom.remove(workerId);
    if (start != null && end != null) {
      for (var i = start; i <= end; i++) {
        if (_state[i] == _claimed) _state[i] = _pending;
      }
    }
    _windowBytes[workerId] = 0;
    // seek 换位置导致的断开不是网络故障：立刻重连，也别算进放弃计数。
    if (_preempted.remove(workerId)) {
      _nextConnectAt[workerId] = nowMs();
      _zeroStreak[workerId] = 0;
      return;
    }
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

  /// 放弃本次认领但不算失败：预热响应与认领位置对不上时用，重连不吃冷却。
  void abandonRun(int workerId) {
    final start = _runStart.remove(workerId);
    final end = _runEnd.remove(workerId);
    _runFrom.remove(workerId);
    if (start != null && end != null) {
      for (var i = start; i <= end; i++) {
        if (_state[i] == _claimed) _state[i] = _pending;
      }
    }
    _windowBytes[workerId] = 0;
    _nextConnectAt[workerId] = nowMs();
  }

  /// 正常跑完一段。
  void completeRun(int workerId) {
    final start = _runStart.remove(workerId);
    final end = _runEnd.remove(workerId);
    _runFrom.remove(workerId);
    if (start != null && end != null) {
      for (var i = start; i <= end; i++) {
        if (_state[i] != _claimed) continue;
        // 只有整片（含片首前缀）都真正写进去了才算完成，
        // 否则读端会永远等一个没人再认领的洞。
        _state[i] = _tileFrom[i] == 0 && _tileWritten[i] >= tileLength(i)
            ? _written
            : _pending;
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
    final head = frontier;
    final aheadLimit = head + prefetchWindowBytes;
    final behindLimit = head - prefetchWindowBytes ~/ 4;
    // 位置大幅跳走（seek/重载）后，空闲 worker 的冷却已经没有意义：它们要等
    // 满冷却才回来，新位置就白等一整个冷却。跳变时统一放开。
    final lastHead = _lastHead;
    if (lastHead != null &&
        (head - lastHead).abs() > prefetchWindowBytes ~/ 2) {
      for (final workerId in _nextConnectAt.keys.toList()) {
        _nextConnectAt[workerId] = now;
      }
    }
    _lastHead = head;
    for (final workerId in _runStart.keys.toList()) {
      // 播放位置跳走后，落在窗口外的任务不再有用：立刻断开，让 worker
      // 去认领新位置，重载才不用等旧片跑完。
      final runStart = tileStart(_runStart[workerId]!);
      final runEnd = tileEnd(_runEnd[workerId]!);
      if (runEnd <= behindLimit || runStart >= aheadLimit) {
        _preempted.add(workerId);
        abort.add(workerId);
        continue;
      }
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
      final base = tileStart(tile) + _tileFrom[tile];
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
      // 片末要按片本身的边界算：base 已经被前缀偏移挪过了。
      final take = min(min(end, blockEnd), tileEnd(tile)) - pos;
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
