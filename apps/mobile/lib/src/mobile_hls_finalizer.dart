import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'download_task.dart';
import 'hls_ts_remuxer.dart';
import 'mobile_downloader.dart' show DownloadCancelled;

typedef HlsRemux =
    Future<void> Function(File source, File output, String operationId);

class MobileHlsFinalizer {
  MobileHlsFinalizer({HlsRemux? remux}) : _remux = remux ?? _remuxFile;

  static const _channel = MethodChannel('dev.fluxdown.mobile/media');
  final HlsRemux _remux;
  final Map<String, String> _operations = {};
  final Set<String> _cancelled = {};

  void cancel(String taskId) {
    final operation = _operations[taskId];
    if (operation == null) return;
    _cancelled.add(operation);
    if (Platform.isAndroid) {
      _channel
          .invokeMethod<void>('cancelRemux', {'operationId': operation})
          .catchError((Object _) {});
    }
  }

  Future<DownloadTask> finish(
    DownloadTask task, {
    required Future<String?> Function(DownloadTask) verify,
    required bool Function() stillActive,
  }) async {
    final operation = const Uuid().v4();
    _operations[task.id] = operation;
    final source = File(p.join(task.outputFolder, task.fileName));
    final destination = File(p.setExtension(source.path, '.mp4'));
    final temporary = File(
      p.join(
        task.outputFolder,
        '.${p.basenameWithoutExtension(task.fileName)}.$operation.mp4',
      ),
    );
    void checkActive() {
      if (_cancelled.contains(operation) || !stillActive()) {
        throw const DownloadCancelled();
      }
    }

    try {
      checkActive();
      if (!await source.exists() || await source.length() == 0) {
        throw const FormatException('HLS 下载产物缺失，请重新下载。');
      }
      final needsRemux = p.extension(source.path).toLowerCase() != '.mp4';
      if (needsRemux) await _remux(source, temporary, operation);
      checkActive();
      final candidate = needsRemux ? temporary : source;
      final input = await candidate.open();
      late final List<int> header;
      try {
        header = await input.read(12);
      } finally {
        await input.close();
      }
      if (header.length < 8 ||
          String.fromCharCodes(header.sublist(4, 8)) != 'ftyp') {
        throw const FormatException('HLS 转封装没有生成有效 MP4，已保留原文件，可重试。');
      }
      final size = await candidate.length();
      final ready = task.copyWith(
        fileName: p.basename(candidate.path),
        downloadedBytes: size,
        totalBytes: size,
      );
      final mismatch = await verify(ready);
      if (mismatch != null) throw FormatException(mismatch);
      checkActive();
      // 作者: long
      // 每轮只写独立临时产物，校验和用户状态都通过后才发布；迟到回调不会覆盖重新下载或已删除任务。
      if (needsRemux) {
        // 作者: long。跨端下载收尾仍要保护同名 MP4，不能把另一个已完成任务的产物替换掉。
        if (await destination.exists()) {
          throw const FormatException('同名 MP4 已存在，请修改文件名后重试；原始下载文件已保留。');
        }
        await temporary.rename(destination.path);
      }
      return task.copyWith(
        fileName: p.basename(destination.path),
        downloadedBytes: size,
        totalBytes: size,
        hlsPendingFinalize: false,
        state: DownloadState.finished,
        finishedAt: DateTime.now().toUtc(),
        clearPausedAt: true,
        clearError: true,
        currentSpeedBytesPerSecond: 0,
      );
    } finally {
      _operations.remove(task.id);
      _cancelled.remove(operation);
      if (await temporary.exists()) await temporary.delete();
    }
  }

  static Future<void> _remuxFile(
    File source,
    File output,
    String operation,
  ) async {
    if (Platform.isAndroid) {
      // 作者: long
      // Android 用系统逐样本搬运，避免整个长视频加载到 Dart 堆；接口返回前必须完成 muxer.stop。
      await _channel.invokeMethod<Object?>('remuxTsToMp4', {
        'sourcePath': source.path,
        'outputPath': output.path,
        'operationId': operation,
      });
    } else {
      // 作者: long
      // iOS 本地 TS 导出有平台限制，沿用现有 Dart remuxer；不向远端 playlist 重发下载请求。
      await remuxTsFileToFragmentedMp4(sourceTs: source, outputMp4: output);
    }
  }
}
