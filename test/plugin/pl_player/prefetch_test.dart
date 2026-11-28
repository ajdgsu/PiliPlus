import 'package:PiliPlus/plugin/pl_player/utils/prefetch/edl_rewriter.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_config.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/prefetch_scheduler.dart';
import 'package:PiliPlus/plugin/pl_player/utils/prefetch/range_header.dart';
import 'package:flutter_test/flutter_test.dart';

const int _mb = 0x100000;

class _Clock {
  int value = 0;

  int call() => value;

  void advance(int ms) => value += ms;
}

PrefetchScheduler _scheduler({
  required int total,
  required _Clock clock,
  int tileBytes = _mb,
  int minChunk = _mb,
  int threads = 4,
  int minSpeed = 200 * 1024,
  int cooldown = 5000,
  int window = 16 * _mb,
}) => PrefetchScheduler(
  totalSize: total,
  tileBytes: tileBytes,
  minChunkBytes: minChunk,
  maxWorkers: threads,
  minSpeedBytesPerSec: minSpeed,
  cooldownMs: cooldown,
  prefetchWindowBytes: window,
  nowMs: clock.call,
);

void main() {
  group('parseRangeHeader', () {
    test('open ended', () {
      final spec = parseRangeHeader('bytes=100-') as ByteRange;
      expect(spec.start, 100);
      expect(spec.end, isNull);
    });

    test('closed', () {
      final spec = parseRangeHeader('bytes=100-199') as ByteRange;
      expect(spec.start, 100);
      expect(spec.end, 199);
    });

    test('suffix', () {
      expect((parseRangeHeader('bytes=-500') as SuffixRange).length, 500);
    });

    test('unit is case and space insensitive', () {
      expect((parseRangeHeader('Bytes=100-199') as ByteRange).end, 199);
      expect((parseRangeHeader('BYTES=-500') as SuffixRange).length, 500);
      expect((parseRangeHeader('bytes = 100-199') as ByteRange).start, 100);
    });

    test('rejects malformed and multi range', () {
      expect(parseRangeHeader(null), isNull);
      expect(parseRangeHeader('items=0-1'), isNull);
      expect(parseRangeHeader('bytes=0-1,5-9'), isNull);
      expect(parseRangeHeader('bytes=abc'), isNull);
      expect(parseRangeHeader('bytes=5-3'), isNull);
      expect(parseRangeHeader('bytes=-0'), isNull);
    });
  });

  group('resolveRange', () {
    test('no spec is full', () {
      expect(resolveRange(null, 100), isA<FullRange>());
    });

    test('clamps end past eof', () {
      final range = resolveRange(const ByteRange(90, 500), 100) as PartialRange;
      expect(range.start, 90);
      expect(range.end, 99);
    });

    test('suffix larger than file starts at zero', () {
      final range = resolveRange(const SuffixRange(500), 100) as PartialRange;
      expect(range.start, 0);
      expect(range.end, 99);
    });

    test('start past eof is unsatisfiable', () {
      expect(resolveRange(const ByteRange(100, null), 100), isA<UnsatisfiableRange>());
    });
  });

  group('edl', () {
    test('rewrites urls and keeps length suffix', () {
      const source =
          'edl://!no_chapters;%23%https://a.example/x.m4s,length=10.0;'
          '%23%https://b.example/y.m4s,length=20.0;';
      final out = rewriteEdl(source, (url) => 'http://127.0.0.1:1/t/$url');
      expect(out, startsWith('edl://!no_chapters;'));
      expect(out, contains(',length=10.0;'));
      expect(out, contains(',length=20.0'));
      expect(out, contains('http://127.0.0.1:1/t/https://a.example/x.m4s'));
      final entries = parseEdl(out);
      expect(entries[1].url, 'http://127.0.0.1:1/t/https://a.example/x.m4s');
      expect(entries[1].suffix, ',length=10.0');
    });

    test('round trips a plain url', () {
      const source = 'edl://%23%https://a.example/x.m4s';
      expect(buildEdl(parseEdl(source)), source);
    });

    test('urls containing delimiters survive a rewrite', () {
      const url = 'https://a.example/x.m4s?part=a,b;c';
      const source = 'edl://%34%https://a.example/x.m4s?part=a,b;c,length=10.0;';
      final out = rewriteEdl(source, (u) => 'http://127.0.0.1:1/t/$u');
      final entries = parseEdl(out);
      expect(entries, hasLength(1));
      expect(entries.single.url, 'http://127.0.0.1:1/t/$url');
      expect(entries.single.suffix, ',length=10.0');
    });
  });

  group('PrefetchConfig', () {
    test('clamps out of range values', () {
      final config = PrefetchConfig(
        threads: 99,
        minSpeedKb: -5,
        cooldownSeconds: 99,
        minChunkMb: 0.1,
      );
      expect(config.threads, kPrefetchThreadsCeil);
      expect(config.minSpeedBytesPerSec, 0);
      expect(config.cooldownMs, kPrefetchCooldownCeil * 1000);
      expect(config.minChunkBytes, kPrefetchMinChunkFloor);
    });

    test('tile is at least the minimum chunk', () {
      final config = PrefetchConfig(
        threads: 4,
        minSpeedKb: 200,
        cooldownSeconds: 5,
        minChunkMb: 4,
      );
      expect(config.tileBytes, 4 * _mb);
      // 前沿覆盖线程数×片长的两倍，至少 16MB。
      expect(config.windowBytes, 4 * 4 * _mb * 2);
    });

    test('tile follows the cooldown budget when larger', () {
      final config = PrefetchConfig(
        threads: 4,
        minSpeedKb: 2000,
        cooldownSeconds: 10,
        minChunkMb: 0.5,
      );
      expect(config.tileBytes, 20480000);
    });

    test('tile shrinks for small files so workers stay busy', () {
      final config = PrefetchConfig(
        threads: 4,
        minSpeedKb: 10000,
        cooldownSeconds: 5,
        minChunkMb: 1,
      );
      expect(config.tileBytes, kPrefetchTileCeil);
      expect(config.tileFor(35 * _mb), (35 * _mb / 8).ceil());
      expect(config.tileFor(1000), _mb);
    });

    test('tile is capped for extreme settings', () {
      final config = PrefetchConfig(
        threads: 4,
        minSpeedKb: 2000,
        cooldownSeconds: 30,
        minChunkMb: 0.5,
      );
      expect(config.tileBytes, kPrefetchTileCeil);
    });
  });

  group('PrefetchScheduler', () {
    test('first batch connects without cooldown', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock);
      expect(scheduler.claim(0), 0);
      expect(scheduler.claim(1), isNotNull);
    });

    test('a finished worker waits for the cooldown', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock)
        ..claim(0)
        ..completeRun(0);
      expect(scheduler.cooldownLeft(0), 5000);
      expect(scheduler.claim(0), isNull);
      clock.advance(4999);
      expect(scheduler.claim(0), isNull);
      clock.advance(1);
      expect(scheduler.claim(0), isNotNull);
    });

    test('slow worker is aborted after the grace period', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock)..claim(0);
      clock.advance(1000);
      expect(scheduler.tick(), isEmpty);
      clock.advance(3000);
      expect(scheduler.tick(), [0]);
    });

    test('fast worker is not aborted', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock)..claim(0);
      clock.advance(3500);
      scheduler.recordBytes(0, 4 * _mb);
      expect(scheduler.tick(), isEmpty);
    });

    test('grace shrinks for small tiles and high thresholds', () {
      final clock = _Clock();
      final scheduler = _scheduler(
        total: 10 * _mb,
        clock: clock,
        tileBytes: 0x10000,
        minSpeed: 10 * _mb,
      );
      expect(scheduler.speedGraceMs, kPrefetchSpeedGraceMinMs);
    });

    test('speed check disabled when threshold is zero', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock, minSpeed: 0)
        ..claim(0);
      clock.advance(10_000);
      expect(scheduler.tick(), isEmpty);
    });

    test('file smaller than the minimum chunk uses one worker', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 1000, clock: clock);
      expect(scheduler.effectiveMaxWorkers, 1);
      expect(scheduler.claim(0), 0);
      expect(scheduler.claim(1), isNull);
    });

    test('short tail is merged into the previous run', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 2 * _mb + 1000, clock: clock);
      final start = scheduler.claim(0)!;
      expect(scheduler.tileEnd(scheduler.runEndOf(0)!), 2 * _mb + 1000);
      expect(start, 0);
    });

    test('tail merge skips tiles another worker already owns', () {
      final clock = _Clock();
      final scheduler = _scheduler(
        total: 4 * _mb + 1000,
        clock: clock,
        minChunk: 2 * _mb,
        threads: 2,
      )..addReader(1, 4 * _mb); // 读取位置先在文件尾部
      // 先让一个 worker 从文件尾部认领最后一片。
      expect(scheduler.claim(0), 4);
      expect(scheduler.runEndOf(0), 4);
      // 读取位置回到开头，后续认领从 0 开始。
      scheduler.updateReader(1, 0);
      expect(scheduler.claim(1), 0);
      expect(scheduler.claim(2), 2);
      // 片 2 的尾部合并不能吞掉已被 worker 0 认领的片 4。
      expect(scheduler.runEndOf(2), 3);
    });

    test('a block spanning two tiles sees the second tile failure', () async {
      final clock = _Clock();
      // tileBytes 不是 64 KiB 的整数倍，block 12 会跨 tile 0 和 tile 1。
      final scheduler = _scheduler(
        total: 10 * _mb,
        clock: clock,
        tileBytes: 0xC8000,
        minChunk: 0xC8000,
        cooldown: 0,
        threads: 1,
        window: 0xC8000,
      );
      expect(scheduler.claim(0), 0); // 占住 tile 0
      // 播放位置在 tile 1，认领才会落在窗口内。
      scheduler.addReader(9, 0xC8000);
      for (var i = 0; i < kPrefetchMaxZeroStreak; i++) {
        expect(scheduler.claim(1), 1);
        scheduler.finishRun(1, newBytes: 0);
      }
      expect(scheduler.isTileFailed(1), isTrue);
      await expectLater(
        scheduler.waitRange(12 * kPrefetchBlockBytes, 13 * kPrefetchBlockBytes)!,
        throwsA(isA<PrefetchFailed>()),
      );
    });

    test('a run starting mid tile leaves the prefix to a later claim', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock, cooldown: 0)
        ..addReader(1, _mb + kPrefetchBlockBytes);
      expect(scheduler.claim(0), 1);
      expect(scheduler.runFromOf(0), _mb + kPrefetchBlockBytes);
      // 只把片尾写满，片首那 64 KiB 没人写。
      scheduler
        ..markWritten(_mb + kPrefetchBlockBytes, _mb - kPrefetchBlockBytes)
        ..completeRun(0);
      // 片首还是洞，不能算完成。
      expect(scheduler.isTileWritten(1), isFalse);
      expect(scheduler.waitRange(_mb, _mb + kPrefetchBlockBytes), isNotNull);
      // 下一次认领必须回到片首补前缀，不能又从播放位置起拉。
      expect(scheduler.claim(0), 1);
      expect(scheduler.runFromOf(0), _mb);
      scheduler
        ..markWritten(_mb, _mb)
        ..completeRun(0);
      expect(scheduler.isTileWritten(1), isTrue);
      expect(scheduler.waitRange(_mb, _mb + kPrefetchBlockBytes), isNull);
    });

    test('a seek past the written part of a tile is not counted as written', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock, cooldown: 0)
        ..addReader(1, 0);
      expect(scheduler.claim(0), 0);
      scheduler
        ..markWritten(0, 200 * 1024)
        ..abandonRun(0)
        // 跳到片内更后面：中间那段还没写，不能算已写。
        ..addReader(2, 0xE0000)
        ..claim(0);
      expect(scheduler.runFromOf(0), 0xE0000);
      scheduler
        ..markWritten(0xE0000, _mb - 0xE0000)
        ..completeRun(0);
      expect(scheduler.isTileWritten(0), isFalse);
      // 下一次认领回到片首补那段。
      expect(scheduler.claim(0), 0);
      expect(scheduler.runFromOf(0), 0);
    });

    test('reviveFailed makes a failed tile claimable again', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock, cooldown: 0);
      for (var i = 0; i <= kPrefetchMaxZeroStreak; i++) {
        scheduler
          ..claim(0)
          ..finishRun(0, newBytes: 0);
      }
      expect(scheduler.isTileFailed(0), isTrue);
      scheduler.reviveFailed();
      expect(scheduler.isTileFailed(0), isFalse);
      expect(scheduler.claim(0), 0);
    });

    test('claims stay inside the window', () {
      final clock = _Clock();
      final scheduler = _scheduler(
        total: 100 * _mb,
        clock: clock,
        threads: 2,
        minChunk: 0x10000,
      )..claim(0);
      final end = scheduler.tileEnd(scheduler.runEndOf(0)!);
      expect(end, lessThanOrEqualTo(scheduler.windowBytes));
    });

    test('frontier follows the newest reader, not the smallest', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 100 * _mb, clock: clock)
        ..addReader(1, 50 * _mb)
        // seek 后新连接在更后面：旧连接还挂着也不能把预取钉在 50MB
        ..addReader(2, 80 * _mb);
      expect(scheduler.frontier, 80 * _mb);
      // 旧连接被关掉后跟着剩下的 reader 走
      scheduler.removeReader(2);
      expect(scheduler.frontier, 50 * _mb);
    });

    test('frontier follows a reader that seeks backwards', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 100 * _mb, clock: clock)
        ..addReader(1, 80 * _mb);
      expect(scheduler.frontier, 80 * _mb);
      scheduler.updateReader(1, 10 * _mb);
      expect(scheduler.frontier, 10 * _mb);
    });

    test('claims the tile nearest the playhead after a seek', () {
      final clock = _Clock();
      final scheduler = _scheduler(
        total: 100 * _mb,
        clock: clock,
        tileBytes: _mb,
        threads: 4,
      )..addReader(1, 0);
      expect(scheduler.claim(0), 0);
      // seek 到 60MB：不该再从 0 往后顺序认领
      scheduler.updateReader(1, 60 * _mb);
      expect(scheduler.claim(1), 60);
    });

    test('a seek clears the cooldown of idle workers', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 100 * _mb, clock: clock)
        ..addReader(1, 0)
        ..claim(0)
        ..completeRun(0)
        ..tick();
      expect(scheduler.cooldownLeft(0), 5000);
      // 大幅 seek 后不该再等冷却，否则新位置要白等一整段。
      scheduler
        ..updateReader(1, 60 * _mb)
        ..tick();
      expect(scheduler.cooldownLeft(0), 0);
      expect(scheduler.claim(0), 60);
    });

    test('a small move keeps the cooldown', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 100 * _mb, clock: clock)
        ..addReader(1, 0)
        ..claim(0)
        ..completeRun(0)
        ..tick();
      clock.advance(500);
      // 正常播放推进只有几百 KB，不该放开冷却。
      scheduler
        ..updateReader(1, _mb)
        ..tick();
      expect(scheduler.cooldownLeft(0), greaterThan(0));
    });

    test('aborts runs left behind by a seek', () {
      final clock = _Clock();
      final scheduler = _scheduler(
        total: 100 * _mb,
        clock: clock,
        tileBytes: _mb,
        threads: 2,
        window: 8 * _mb,
      )..addReader(1, 0);
      expect(scheduler.claim(0), 0);
      clock.advance(100);
      expect(scheduler.tick(), isEmpty);
      scheduler.updateReader(1, 60 * _mb);
      // 旧位置的任务落在窗口外，必须立刻断开去认领新位置
      expect(scheduler.tick(), contains(0));
      // seek 导致的断开不算网络故障：不吃冷却，立刻可以重新认领
      scheduler.finishRun(0, newBytes: 0);
      expect(scheduler.cooldownLeft(0), 0);
      expect(scheduler.claim(0), 60);
    });

    test('released tiles can be claimed again', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock);
      final first = scheduler.claim(0)!;
      scheduler.finishRun(0, newBytes: 1);
      clock.advance(5000);
      expect(scheduler.claim(1), first);
    });

    test('waitRange completes once the bytes are written', () async {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock);
      final wait = scheduler.waitRange(0, kPrefetchBlockBytes);
      expect(wait, isNotNull);
      scheduler.markWritten(0, kPrefetchBlockBytes);
      await wait;
      expect(scheduler.waitRange(0, kPrefetchBlockBytes), isNull);
    });

    test('close fails pending waiters', () async {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock);
      final wait = scheduler.waitRange(0, kPrefetchBlockBytes)!;
      scheduler.close();
      await expectLater(wait, throwsA(isA<PrefetchAborted>()));
    });

    test('a chunk crossing a tile boundary counts the next tile', () {
      final clock = _Clock();
      final scheduler = _scheduler(
        total: 10 * _mb,
        clock: clock,
        tileBytes: 0xC8000,
        minChunk: 0xC8000,
      );
      // 800000..830000 跨过 tile 0/1 的边界（819200）。
      expect(scheduler.markWritten(800000, 30000), 30000);
      // tile 1 的开头已经写过，不能再算一次。
      expect(scheduler.markWritten(0xC8000, 10800), 0);
    });

    test('markWritten only counts fresh bytes', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock);
      expect(scheduler.markWritten(0, 1000), 1000);
      expect(scheduler.markWritten(0, 1000), 0);
      expect(scheduler.markWritten(500, 1000), 500);
    });

    test('repeated partial runs without new bytes fail the tile', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock, cooldown: 0);
      for (var i = 0; i <= kPrefetchMaxZeroStreak; i++) {
        expect(scheduler.claim(0), isNotNull);
        final fresh = scheduler.markWritten(0, 1000);
        scheduler.finishRun(0, newBytes: fresh);
      }
      expect(scheduler.isTileFailed(0), isTrue);
    });

    test('a reader arriving after a tile failed gets an error', () async {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock, cooldown: 0);
      for (var i = 0; i <= kPrefetchMaxZeroStreak; i++) {
        scheduler
          ..claim(0)
          ..finishRun(0, newBytes: 0);
      }
      expect(scheduler.isTileFailed(0), isTrue);
      await expectLater(
        scheduler.waitRange(0, kPrefetchBlockBytes)!,
        throwsA(isA<PrefetchFailed>()),
      );
    });

    test('repeated zero byte runs fail the tile', () {
      final clock = _Clock();
      final scheduler = _scheduler(total: 10 * _mb, clock: clock, cooldown: 0);
      for (var i = 0; i < kPrefetchMaxZeroStreak; i++) {
        expect(scheduler.claim(0), isNotNull);
        scheduler.finishRun(0, newBytes: 0);
      }
      expect(scheduler.isTileFailed(0), isTrue);
    });
  });
}
