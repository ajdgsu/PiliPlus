import 'dart:io';
import 'dart:typed_data';

import 'package:synchronized/synchronized.dart';

/// 预取数据的落盘/读取抽象。
abstract interface class TileStore {
  Future<void> open(int size);

  Future<void> write(int offset, List<int> bytes);

  Future<Uint8List> read(int offset, int length);

  Future<void> close({required bool delete});
}

/// 稀疏临时文件。写入串行化，读取用独立句柄。
class FileTileStore implements TileStore {
  FileTileStore(this.path);

  final String path;

  RandomAccessFile? _writer;
  RandomAccessFile? _reader;
  final _writeLock = Lock();
  final _readLock = Lock();

  @override
  Future<void> open(int size) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    _writer = await file.open(mode: FileMode.write);
    _reader = await file.open(mode: FileMode.read);
  }

  @override
  Future<void> write(int offset, List<int> bytes) => _writeLock.synchronized(() async {
    final writer = _writer;
    if (writer == null) throw const FileSystemException('store closed');
    await writer.setPosition(offset);
    await writer.writeFrom(bytes);
  });

  @override
  Future<Uint8List> read(int offset, int length) => _readLock.synchronized(() async {
    final reader = _reader;
    if (reader == null) throw const FileSystemException('store closed');
    await reader.setPosition(offset);
    return reader.read(length);
  });

  @override
  Future<void> close({required bool delete}) async {
    final writer = _writer;
    final reader = _reader;
    _writer = null;
    _reader = null;
    try {
      await writer?.close();
    } catch (_) {}
    try {
      await reader?.close();
    } catch (_) {}
    if (delete) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }
}

/// 内存实现，供单测使用。
class MemoryTileStore implements TileStore {
  Uint8List _buffer = Uint8List(0);

  @override
  Future<void> open(int size) async {
    _buffer = Uint8List(size);
  }

  @override
  Future<void> write(int offset, List<int> bytes) async {
    _buffer.setRange(offset, offset + bytes.length, bytes);
  }

  @override
  Future<Uint8List> read(int offset, int length) async =>
      Uint8List.sublistView(_buffer, offset, offset + length);

  @override
  Future<void> close({required bool delete}) async {}
}
