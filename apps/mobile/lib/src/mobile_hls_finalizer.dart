import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'download_task.dart';
import 'hls_ts_remuxer.dart';
import 'mobile_downloader.dart' show DownloadCancelled;
import 'safe_download_output.dart';
import 'output_file_lock.dart';

typedef HlsRemux =
    Future<void> Function(File source, File output, String operationId);

class MobileHlsFinalizer {
  MobileHlsFinalizer({HlsRemux? remux}) : _remux = remux;

  static const _channel = MethodChannel('dev.fluxdown.mobile/media');
  final HlsRemux? _remux;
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
    SafeDownloadOutput? output;
    final inputGuards = <OutputFileLock>[];
    void checkActive() {
      if (_cancelled.contains(operation) || !stillActive()) {
        throw const DownloadCancelled();
      }
    }

    try {
      checkActive();
      // 作者: long。Rust 传输结束后释放锁，平台收尾必须重新核对归属并持锁到发布，不能与同名下载竞争。
      output = await SafeDownloadOutput.claim(
        task.copyWith(fileName: p.basename(destination.path)),
      );
      if (!await source.exists() || await source.length() == 0) {
        throw const FormatException('HLS 下载产物缺失，请重新下载。');
      }
      if (await FileSystemEntity.type(source.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('媒体产物不是普通文件');
      }
      final bundle = p.extension(source.path).toLowerCase() == '.hlsbundle';
      final needsRemux = p.extension(source.path).toLowerCase() != '.mp4';
      final temporary = output.staging;
      if (needsRemux) {
        try {
          if (bundle) {
            if (!Platform.isAndroid) {
              throw const FormatException('当前平台尚不支持外置音轨合并，原始媒体已保留');
            }
            if (await source.length() > 65536) {
              throw const FormatException('媒体清单过大');
            }
            final manifest = jsonDecode(await source.readAsString()) as Map;
            if (manifest['version'] != 1) {
              throw const FormatException('不支持的媒体清单版本');
            }
            final root = await Directory(
              task.outputFolder,
            ).resolveSymbolicLinks();
            final tracksName =
                '.${p.basenameWithoutExtension(destination.path)}.hls-tracks';
            final tracks = p.join(root, tracksName);
            if (await FileSystemEntity.type(tracks, followLinks: false) !=
                FileSystemEntityType.directory) {
              throw const FormatException('媒体目录无效');
            }
            final marker = File(p.join(root, '.$tracksName.fluxdown-owner'));
            if (await FileSystemEntity.type(marker.path, followLinks: false) !=
                FileSystemEntityType.file) {
              throw const FormatException('媒体归属标记无效');
            }
            final inputGuard = await OutputFileLock.acquire(marker);
            inputGuards.add(inputGuard);
            // 作者: long。平台收尾期间同时持轨道目录锁，避免清理或另一执行器改写输入；拒绝清单中的链接和目录外路径。
            final outputMarker = File(
              p.join(
                destination.parent.path,
                '.${p.basename(destination.path)}.fluxdown-owner',
              ),
            );
            if (await inputGuard.readIdentity(marker) !=
                await output.guard.readIdentity(outputMarker)) {
              throw const FormatException('媒体不属于当前任务');
            }
            Future<String> checkedPath(Object? relative) async {
              if (relative is! String ||
                  p.isAbsolute(relative) ||
                  p.split(relative).contains('..')) {
                throw const FormatException('无效媒体路径');
              }
              final path = p.normalize(p.join(root, relative));
              if (p.dirname(path) != tracks ||
                  ![
                    'video.ts',
                    'audio.ts',
                    'video.mp4',
                    'audio.mp4',
                  ].contains(p.basename(path))) {
                throw const FormatException('媒体路径超出保存目录');
              }
              if (await FileSystemEntity.type(path, followLinks: false) !=
                      FileSystemEntityType.file ||
                  !p.isWithin(root, await File(path).resolveSymbolicLinks())) {
                throw const FormatException('媒体文件是链接或缺失');
              }
              return path;
            }

            await _channel.invokeMethod<void>('mergeAudioVideo', {
              'sourcePath': await checkedPath(manifest['video']),
              'audioPath': await checkedPath(manifest['audio']),
              'outputPath': temporary.path,
              'operationId': operation,
            });
          } else {
            await (_remux ?? _remuxFile)(source, temporary, operation);
          }
        } on TsRemuxCancelled {
          throw const DownloadCancelled();
        }
      }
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
        outputFolder: candidate.parent.path,
        downloadedBytes: size,
        totalBytes: size,
      );
      final mismatch = await verify(ready);
      if (mismatch != null) throw FormatException(mismatch);
      checkActive();
      // 作者: long
      // 每轮只写独立临时产物，校验和用户状态都通过后才发布；迟到回调不会覆盖重新下载或已删除任务。
      if (needsRemux) {
        await output.publish();
      }
      return task.copyWith(
        fileName: p.basename(destination.path),
        completedOutputPath: p.basename(destination.path),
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
      await output?.close();
      for (final guard in inputGuards) {
        await guard.close();
      }
    }
  }

  Future<void> _remuxFile(File source, File output, String operation) async {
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
      await remuxTsFileToFragmentedMp4(
        sourceTs: source,
        outputMp4: output,
        isCancelled: () => _cancelled.contains(operation),
      );
    }
  }
}
