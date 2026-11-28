part of 'hls_ts_remuxer.dart';

// 作者: long。媒体载荷落磁盘，样本索引按固定批次外排；视频长度和时间戳逆序不会让内存随文件增长。
class _SampleSpool {
  _SampleSpool(this.directory, this.isCancelled)
    : payload = File(
        '${directory.path}/payload',
      ).openSync(mode: FileMode.write);

  final Directory directory;
  final bool Function() isCancelled;
  final RandomAccessFile payload;
  final _batch = <_SampleRecord>[];
  final _copyBuffer = Uint8List(64 * 1024);
  int videoCount = 0;
  int audioCount = 0;
  int? earliestPts90;
  int _fileId = 0;
  RandomAccessFile? _payloadReader;
  late File sortedIndex;

  void checkCancelled() {
    if (isCancelled()) throw const TsRemuxCancelled();
  }

  void add(int track, int pts, int dts, Uint8List data, bool keyframe) {
    final ordinal = videoCount + audioCount;
    if (track == 1) {
      videoCount++;
    } else {
      audioCount++;
    }
    earliestPts90 = math.min(earliestPts90 ?? dts, dts);
    _batch.add(
      _SampleRecord(
        track,
        payload.positionSync(),
        data.length,
        pts,
        dts,
        keyframe,
        ordinal,
      ),
    );
    payload.writeFromSync(data);
    if (_batch.length == 2048) _flushBatch();
  }

  File _newIndex() => File('${directory.path}/index-${_fileId++}');
  File _index(int id) => File('${directory.path}/index-$id');

  void _flushBatch() {
    checkCancelled();
    if (_batch.isEmpty) return;
    _batch.sort(_SampleRecord.compare);
    final run = _newIndex();
    final writer = _IndexWriter(run);
    try {
      for (final record in _batch) {
        writer.add(record);
      }
    } finally {
      writer.close();
    }
    _batch.clear();
  }

  Future<void> _merge(File left, File right, File result) async {
    _IndexReader? a;
    _IndexReader? b;
    _IndexWriter? writer;
    try {
      a = _IndexReader(left, 0, left.lengthSync() ~/ _SampleRecord.bytes);
      b = _IndexReader(right, 0, right.lengthSync() ~/ _SampleRecord.bytes);
      writer = _IndexWriter(result);
      var x = a.next();
      var y = b.next();
      while (x != null || y != null) {
        if (writer.written % 512 == 0) {
          await Future<void>.delayed(Duration.zero);
          checkCancelled();
        }
        if (x != null && (y == null || _SampleRecord.compare(x, y) <= 0)) {
          writer.add(x);
          x = a.next();
        } else {
          writer.add(y!);
          y = b.next();
        }
      }
    } finally {
      _closeRemuxHandles([
        () => a?.close(),
        () => b?.close(),
        () => writer?.close(),
      ]);
    }
    left.deleteSync();
    right.deleteSync();
  }

  Future<void> finish() async {
    _flushBatch();
    var start = 0;
    var count = _fileId;
    // 作者: long。段编号连续，只记录本轮起点/数量；每次两路归并，内存和打开句柄数量不随视频长度增加。
    while (count > 1) {
      final nextStart = _fileId;
      for (var index = 0; index < count; index += 2) {
        final result = _newIndex();
        if (index + 1 == count) {
          _index(start + index).renameSync(result.path);
        } else {
          await _merge(
            _index(start + index),
            _index(start + index + 1),
            result,
          );
        }
      }
      start = nextStart;
      count = (count + 1) ~/ 2;
    }
    sortedIndex = _index(start);
    payload.flushSync();
    _payloadReader = File('${directory.path}/payload').openSync();
  }

  void copyPayload(_SampleRecord sample, RandomAccessFile output) {
    final reader = _payloadReader!;
    reader.setPositionSync(sample.offset);
    var remaining = sample.length;
    while (remaining > 0) {
      final count = reader.readIntoSync(
        _copyBuffer,
        0,
        math.min(remaining, _copyBuffer.length),
      );
      if (count == 0) throw const FormatException('媒体样本暂存文件不完整');
      output.writeFromSync(_copyBuffer, 0, count);
      remaining -= count;
    }
  }

  void close() {
    _closeRemuxHandles([() => _payloadReader?.closeSync(), payload.closeSync]);
  }
}

class _SampleRecord {
  const _SampleRecord(
    this.track,
    this.offset,
    this.length,
    this.pts,
    this.dts,
    this.keyframe,
    this.ordinal,
  );
  static const bytes = 56;
  final int track, offset, length, pts, dts, ordinal;
  final bool keyframe;

  static int compare(_SampleRecord a, _SampleRecord b) {
    final track = a.track.compareTo(b.track);
    if (track != 0) return track;
    final time = a.dts.compareTo(b.dts);
    return time != 0 ? time : a.ordinal.compareTo(b.ordinal);
  }

  void write(ByteData data, int base) {
    data.setInt64(base, track);
    data.setInt64(base + 8, offset);
    data.setInt64(base + 16, length);
    data.setInt64(base + 24, pts);
    data.setInt64(base + 32, dts);
    data.setInt64(base + 40, keyframe ? 1 : 0);
    data.setInt64(base + 48, ordinal);
  }

  factory _SampleRecord.read(ByteData data, int base) => _SampleRecord(
    data.getInt64(base),
    data.getInt64(base + 8),
    data.getInt64(base + 16),
    data.getInt64(base + 24),
    data.getInt64(base + 32),
    data.getInt64(base + 40) == 1,
    data.getInt64(base + 48),
  );
}

class _IndexReader {
  _IndexReader(File source, int start, this.remaining)
    : file = source.openSync() {
    try {
      file.setPositionSync(start * _SampleRecord.bytes);
    } catch (_) {
      file.closeSync();
      rethrow;
    }
  }
  final RandomAccessFile file;
  final buffer = Uint8List(_SampleRecord.bytes * 512);
  int remaining;
  int _offset = 0;
  int _available = 0;

  _SampleRecord? next() {
    if (remaining == 0) return null;
    if (_offset == _available) {
      _offset = 0;
      _available = math.min(remaining, 512) * _SampleRecord.bytes;
      var read = 0;
      while (read < _available) {
        final count = file.readIntoSync(buffer, read, _available);
        if (count == 0) throw const FormatException('媒体样本索引不完整');
        read += count;
      }
    }
    final record = _SampleRecord.read(ByteData.sublistView(buffer), _offset);
    _offset += _SampleRecord.bytes;
    remaining--;
    return record;
  }

  void close() => file.closeSync();
}

class _IndexWriter {
  _IndexWriter(File destination)
    : file = destination.openSync(mode: FileMode.write);
  final RandomAccessFile file;
  final buffer = Uint8List(_SampleRecord.bytes * 512);
  int _used = 0;
  int written = 0;
  void add(_SampleRecord record) {
    written++;
    record.write(ByteData.sublistView(buffer), _used);
    _used += _SampleRecord.bytes;
    if (_used == buffer.length) _flush();
  }

  void _flush() {
    if (_used > 0) file.writeFromSync(buffer, 0, _used);
    _used = 0;
  }

  void close() {
    try {
      _flush();
    } finally {
      file.closeSync();
    }
  }
}
