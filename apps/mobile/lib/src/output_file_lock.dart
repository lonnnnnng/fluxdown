import 'dart:ffi';
import 'dart:convert';
import 'dart:io';
import 'package:ffi/ffi.dart';

class OutputFileLock {
  OutputFileLock._(this._fd, this._file);
  final int? _fd;
  final RandomAccessFile? _file;
  static final _libc = Platform.isAndroid
      ? DynamicLibrary.open('libc.so')
      : DynamicLibrary.process();
  static final _open = _libc
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Int32),
        int Function(Pointer<Utf8>, int)
      >('open');
  static final _flock = _libc
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'flock',
      );
  static final _close = _libc
      .lookupFunction<Int32 Function(Int32), int Function(int)>('close');

  static Future<OutputFileLock> acquire(File owner) async {
    if (Platform.isWindows) {
      final file = await owner.open(mode: FileMode.append);
      try {
        await file.lock(FileLock.exclusive);
        return OutputFileLock._(null, file);
      } catch (_) {
        await file.close();
        rethrow;
      }
    }
    // 作者: long。Dart 的 fcntl 锁与 Rust flock 不互斥；Unix 两套引擎必须使用同一种系统锁。
    // O_NOFOLLOW 值分别来自 Apple/Android SDK 头文件，阻止锁文件被替换为符号链接。
    final path = owner.path.toNativeUtf8();
    final int fd;
    try {
      fd = _open(
        path,
        2 | ((Platform.isMacOS || Platform.isIOS) ? 0x100 : 0x20000),
      );
    } finally {
      calloc.free(path);
    }
    if (fd < 0) throw FileSystemException('无法安全打开下载归属标记', owner.path);
    if (_flock(fd, 2 | 4) != 0) {
      _close(fd);
      throw FileSystemException('其他任务正在写入同名文件', owner.path);
    }
    return OutputFileLock._(fd, null);
  }

  Future<void> close() async {
    if (_fd != null) _close(_fd);
    await _file?.close();
  }

  Future<String> readIdentity(File owner) async {
    if (_file == null) return owner.readAsString();
    await _file.setPosition(0);
    return utf8.decode(await _file.read(await _file.length()));
  }

  Future<void> writeIdentity(File owner, String identity) async {
    if (_file == null) {
      await owner.writeAsString(identity, flush: true);
    } else {
      await _file.setPosition(0);
      await _file.truncate(0);
      await _file.writeString(identity);
      await _file.flush();
    }
  }
}
