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

final _entryPattern = RegExp(r'^%(\d+)%(https?://[^,;]+)(.*)$');

bool isEdl(String source) => source.startsWith(_edlPrefix);

List<EdlEntry> parseEdl(String source) {
  final body = source.substring(_edlPrefix.length);
  final entries = <EdlEntry>[];
  for (final part in body.split(';')) {
    final match = _entryPattern.firstMatch(part);
    if (match == null) {
      entries.add(EdlEntry(part, null));
    } else {
      entries.add(EdlEntry(match.group(2)!, match.group(3)!));
    }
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
