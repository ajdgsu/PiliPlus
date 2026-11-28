/// mpv `edl://` 串的解析与重建。
///
/// 点播在 `durl.length > 1` 时会把多段拼成
/// `edl://!no_chapters;%<len>%<url>,length=<ms>;...`，改写 URL 后必须重算
/// `%<len>%` 前缀，否则 mpv 会按错误的长度切分。
class EdlEntry {
  const EdlEntry(this.url, this.suffix);

  final String url;

  /// 紧跟 URL 的剩余部分（如 `,length=10.0`），非 URL 段为 null。
  final String? suffix;

  bool get isUrl => suffix != null;
}

const _edlPrefix = 'edl://';

bool isEdl(String source) => source.startsWith(_edlPrefix);

/// 按 `%<len>%` 前缀取 URL，而不是按 `,` / `;` 切。
///
/// mpv 的 EDL 用长度前缀界定 URL，所以 URL 里带 `,` 或 `;` 本身是合法的；
/// 按分隔符切会把这类 URL 截断，重写后再按截断长度写回，mpv 就解析不出来了。
List<EdlEntry> parseEdl(String source) {
  final body = source.substring(_edlPrefix.length);
  final entries = <EdlEntry>[];
  var i = 0;
  while (i < body.length) {
    if (body[i] == ';') {
      i++;
      continue;
    }
    if (body[i] == '%') {
      final close = body.indexOf('%', i + 1);
      final length = close > i + 1
          ? int.tryParse(body.substring(i + 1, close))
          : null;
      if (length != null && close + 1 + length <= body.length) {
        final start = close + 1;
        final stop = start + length;
        final end = body.indexOf(';', stop);
        entries.add(
          EdlEntry(
            body.substring(start, stop),
            end < 0 ? body.substring(stop) : body.substring(stop, end),
          ),
        );
        i = end < 0 ? body.length : end + 1;
        continue;
      }
    }
    // 非 URL 段（`!no_chapters` 之类）：读到下一个 `;`。
    final end = body.indexOf(';', i);
    entries.add(
      EdlEntry(end < 0 ? body.substring(i) : body.substring(i, end), null),
    );
    i = end < 0 ? body.length : end + 1;
  }
  return entries;
}

String buildEdl(List<EdlEntry> entries) {
  final buffer = StringBuffer(_edlPrefix);
  for (var i = 0; i < entries.length; i++) {
    if (i > 0) buffer.write(';');
    final entry = entries[i];
    if (entry.suffix == null) {
      buffer.write(entry.url);
    } else {
      buffer
        ..write('%')
        ..write(entry.url.length)
        ..write('%')
        ..write(entry.url)
        ..write(entry.suffix);
    }
  }
  return buffer.toString();
}

/// 对串中每个 URL 段做替换；非 URL 段原样保留。
String rewriteEdl(String source, String Function(String url) rewrite) {
  final entries = parseEdl(source);
  return buildEdl([
    for (final entry in entries)
      entry.isUrl ? EdlEntry(rewrite(entry.url), entry.suffix) : entry,
  ]);
}
