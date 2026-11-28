import 'package:PiliPlus/utils/storage_pref.dart';

const int kPrefetchMinChunkFloor = 0x80000; // 0.5 MB
const int kPrefetchMinChunkCeil = 0x1000000; // 16 MB
const int kPrefetchTileCeil = 0x2000000; // 32 MB
const int kPrefetchThreadsCeil = 16;
const int kPrefetchMinSpeedCeil = 10000; // KB/s
const int kPrefetchCooldownCeil = 30; // s

/// 预取参数。所有值在构造时钳制，越界不会抛异常。
class PrefetchConfig {
  PrefetchConfig({
    required int threads,
    required int minSpeedKb,
    required int cooldownSeconds,
    required double minChunkMb,
  }) : threads = threads.clamp(1, kPrefetchThreadsCeil),
       minSpeedBytesPerSec =
           minSpeedKb.clamp(0, kPrefetchMinSpeedCeil) * 1024,
       cooldownMs = cooldownSeconds.clamp(0, kPrefetchCooldownCeil) * 1000,
       minChunkBytes = (minChunkMb * 0x100000)
           .round()
           .clamp(kPrefetchMinChunkFloor, kPrefetchMinChunkCeil) {
    // 冷却期内一个 worker 至少要能跑完一片，否则吞吐被冷却压到阈值以下。
    final cooldownBudget = minSpeedBytesPerSec * cooldownMs ~/ 1000;
    tileBytes = minChunkBytes > cooldownBudget
        ? minChunkBytes
        : (cooldownBudget > kPrefetchTileCeil ? kPrefetchTileCeil : cooldownBudget);
    windowBytes = threads * tileBytes;
  }

  factory PrefetchConfig.fromPrefs() => PrefetchConfig(
    threads: Pref.prefetchThreads,
    minSpeedKb: Pref.prefetchMinSpeed,
    cooldownSeconds: Pref.prefetchCooldown,
    minChunkMb: Pref.prefetchMinChunk,
  );

  final int threads;
  final int minSpeedBytesPerSec;
  final int cooldownMs;
  final int minChunkBytes;

  /// 单片字节数，不小于 [minChunkBytes]，也不小于冷却期内的速度预算。
  late final int tileBytes;

  /// 预取窗口，超出窗口的片暂不认领。
  late final int windowBytes;

  /// 按文件大小收敛片长：片太大时小文件会只剩一个 worker。
  int tileFor(int totalSize) {
    final byCount = (totalSize / (threads * 2)).ceil();
    var tile = byCount < tileBytes ? byCount : tileBytes;
    if (tile < minChunkBytes) tile = minChunkBytes;
    if (tile > kPrefetchTileCeil) tile = kPrefetchTileCeil;
    return tile;
  }

  bool get enabled => threads > 1;

  @override
  bool operator ==(Object other) =>
      other is PrefetchConfig &&
      other.threads == threads &&
      other.minSpeedBytesPerSec == minSpeedBytesPerSec &&
      other.cooldownMs == cooldownMs &&
      other.minChunkBytes == minChunkBytes;

  @override
  int get hashCode =>
      Object.hash(threads, minSpeedBytesPerSec, cooldownMs, minChunkBytes);
}
