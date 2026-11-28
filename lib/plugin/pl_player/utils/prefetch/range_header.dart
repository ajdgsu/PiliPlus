/// 解析与归一化 HTTP `Range` 请求头。
///
/// 只支持单区间（`bytes=a-b`、`bytes=a-`、`bytes=-n`）；多区间与无法解析的
/// 形式一律当作整文件请求，由调用方回 200。
sealed class RangeSpec {
  const RangeSpec();
}

class ByteRange extends RangeSpec {
  const ByteRange(this.start, this.end);

  final int start;
  final int? end;
}

class SuffixRange extends RangeSpec {
  const SuffixRange(this.length);

  final int length;
}

RangeSpec? parseRangeHeader(String? value) {
  if (value == null) return null;
  final raw = value.trim();
  final eq = raw.indexOf('=');
  if (eq < 0 || raw.substring(0, eq).trim().toLowerCase() != 'bytes') {
    return null;
  }
  final spec = raw.substring(eq + 1).trim();
  if (spec.isEmpty || spec.contains(',')) return null;
  final dash = spec.indexOf('-');
  if (dash < 0) return null;
  final startText = spec.substring(0, dash).trim();
  final endText = spec.substring(dash + 1).trim();
  if (startText.isEmpty) {
    final length = int.tryParse(endText);
    if (length == null || length <= 0) return null;
    return SuffixRange(length);
  }
  final start = int.tryParse(startText);
  if (start == null || start < 0) return null;
  if (endText.isEmpty) return ByteRange(start, null);
  final end = int.tryParse(endText);
  if (end == null || end < start) return null;
  return ByteRange(start, end);
}

sealed class ResolvedRange {
  const ResolvedRange();
}

class FullRange extends ResolvedRange {
  const FullRange();
}

class PartialRange extends ResolvedRange {
  const PartialRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start + 1;
}

class UnsatisfiableRange extends ResolvedRange {
  const UnsatisfiableRange();
}

ResolvedRange resolveRange(RangeSpec? spec, int size) {
  if (size <= 0) return const FullRange();
  switch (spec) {
    case null:
      return const FullRange();
    case SuffixRange(:final length):
      final start = size - length;
      if (start <= 0) return PartialRange(0, size - 1);
      return PartialRange(start, size - 1);
    case ByteRange(:final start, :final end):
      if (start >= size) return const UnsatisfiableRange();
      final last = end == null || end >= size ? size - 1 : end;
      return PartialRange(start, last);
  }
}
