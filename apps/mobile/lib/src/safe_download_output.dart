import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';
import 'download_task.dart';
import 'output_file_lock.dart';

class SafeDownloadOutput {
  SafeDownloadOutput._(this.target, this.directory, this.guard, this.key);
  final File target;
  final Directory directory;
  final OutputFileLock guard;
  final String key;
  static final _active = <String>{};
  File get staging => File(p.join(directory.path, 'payload'));

  static Future<SafeDownloadOutput> claim(DownloadTask task) async {
    final target = File(p.join(task.outputFolder, task.fileName));
    await target.parent.create(recursive: true);
    final key = p.join(
      await target.parent.resolveSymbolicLinks(),
      p.basename(target.path),
    );
    if (!_active.add(key)) throw const FileSystemException('其他任务正在写入同名文件');
    OutputFileLock? guard;
    try {
      final type = await FileSystemEntity.type(target.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw const FileSystemException('下载目标不是普通文件');
      }
      final owner = File(
        p.join(
          target.parent.path,
          '.${p.basename(target.path)}.fluxdown-owner',
        ),
      );
      if (await FileSystemEntity.type(owner.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FileSystemException('下载归属标记无效');
      }
      if (!await owner.exists()) {
        try {
          await owner.create(exclusive: true);
        } on FileSystemException {
          if (!await owner.exists()) rethrow;
        }
      }
      // 作者: long。身份读取和写入都在输出锁内，不能先读旧归属再等待另一个任务写完。
      guard = await OutputFileLock.acquire(owner);
      final lockedType = await FileSystemEntity.type(
        target.path,
        followLinks: false,
      );
      if (lockedType != FileSystemEntityType.notFound &&
          lockedType != FileSystemEntityType.file) {
        throw const FileSystemException('下载目标不是普通文件');
      }
      final identity =
          task.outputOwner ??
          SHA256Digest()
              .process(
                Uint8List.fromList(
                  utf8.encode(
                    '${task.id}\n${task.outputIdentitySource ?? task.source}',
                  ),
                ),
              )
              .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
              .join();
      final previous = await guard.readIdentity(owner);
      if (previous.isNotEmpty) {
        if (previous != identity) {
          throw const FileSystemException('同名文件属于其他任务');
        }
      } else {
        if (lockedType != FileSystemEntityType.notFound) {
          throw const FileSystemException('同名文件已存在，请修改文件名');
        }
        await guard.writeIdentity(owner, identity);
      }
      return SafeDownloadOutput._(
        target,
        await target.parent.createTemp('.fluxdown-transfer-'),
        guard,
        key,
      );
    } catch (_) {
      await guard?.close();
      _active.remove(key);
      rethrow;
    }
  }

  Future<void> publish() async {
    // 作者: long。无法证明 FTP/SFTP 片段身份时完整下载到独立文件，完成后原子替换，不能拼接旧资源或跟随目标链接。
    await staging.rename(target.path);
  }

  Future<void> close() async {
    try {
      await directory.delete(recursive: true);
    } finally {
      await guard.close();
      _active.remove(key);
    }
  }
}
