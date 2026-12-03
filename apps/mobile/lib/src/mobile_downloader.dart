import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';

import 'download_defaults.dart';
import 'download_failure.dart';
import 'download_task.dart';
import 'hls_ts_remuxer.dart';
import 'mobile_ed2k.dart';
import 'mobile_credential_store.dart';
import 'mobile_ftp.dart';
import 'mobile_sftp.dart';
import 'mobile_smb.dart';
import 'mobile_torrent.dart';
import 'transfer_metrics.dart';
import 'safe_download_output.dart';

class DownloadCancelled implements Exception {
  const DownloadCancelled();
}

const _mediaChannel = MethodChannel('dev.fluxdown.mobile/media');

// 作者: long
// 极小文件拆成过多 Range 分片会放大移动端并发文件句柄和临时文件开销，
// 甚至在真实设备的 Release 沙盒中出现落盘失败；每个分片至少保留 1 KiB，
// 大文件仍会按照用户配置使用多线程下载。
const _minimumRangePartBytes = 1024;

class MobileDownloadRunner {
  MobileDownloadRunner({http.Client? client})
    : this.withLauncher(client: client);

  MobileDownloadRunner.withLauncher({
    http.Client? client,
    Ed2kLauncher? ed2kLauncher,
  }) : _client = client ?? http.Client(),
       _ed2kLauncher = ed2kLauncher ?? launchEd2kUri {
    _torrentRunner = MobileTorrentRunner(client: _client);
  }

  final http.Client _client;
  final Ed2kLauncher _ed2kLauncher;
  late final MobileTorrentRunner _torrentRunner;
  final _cancelled = <String>{};
  final _httpAborts = <String, Completer<void>>{};
  String? _sftpKnownHosts;

  // 作者: long
  /// 设置当前应用会话的 SFTP 主机身份策略，不写入任务本身。
  void setSftpKnownHosts(String? content) {
    final normalized = content?.trim();
    _sftpKnownHosts = normalized == null || normalized.isEmpty
        ? null
        : normalized;
  }

  void cancel(String taskId) {
    _cancelled.add(taskId);
    final abort = _httpAborts[taskId];
    if (abort != null && !abort.isCompleted) abort.complete();
  }

  void discardTorrent(String taskId) {
    _torrentRunner.discard(taskId);
  }

  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) {
    if (task.protocol == 'ftp' || task.protocol == 'ftps') {
      return downloadFtp(
        task,
        speedLimitKbps: speedLimitKbps,
        onProgress: onProgress,
      );
    }

    if (task.protocol == 'sftp') {
      return downloadSftp(
        task,
        speedLimitKbps: speedLimitKbps,
        knownHosts: _sftpKnownHosts,
        credential: sftpCredential,
        onProgress: onProgress,
      );
    }

    if (task.protocol == 'm3u8') {
      return downloadM3u8(
        task,
        speedLimitKbps: speedLimitKbps,
        threadCount: threadCount,
        onProgress: onProgress,
      );
    }

    if (task.protocol == 'torrent' || task.protocol == 'magnet') {
      return downloadTorrent(
        task,
        speedLimitKbps: speedLimitKbps,
        onProgress: onProgress,
        onMetadata: onTorrentMetadata,
      );
    }

    if (task.protocol == 'smb') {
      return downloadSmb(
        task,
        speedLimitKbps: speedLimitKbps,
        onProgress: onProgress,
      );
    }

    if (task.protocol == 'ed2k') {
      return handOffEd2kTask(
        task,
        onProgress: onProgress,
        launcher: _ed2kLauncher,
      );
    }

    return downloadHttp(
      task,
      speedLimitKbps: speedLimitKbps,
      threadCount: threadCount,
      onProgress: onProgress,
    );
  }

  Future<DownloadTask> downloadHttp(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    _cancelled.remove(task.id);
    final limiter = DownloadSpeedLimiter.fromKbps(speedLimitKbps);
    final output = File(p.join(task.outputFolder, task.fileName));
    final abort = Completer<void>();
    _httpAborts[task.id] = abort;
    final checkpoint = File('${output.path}.http-resume.json');
    final source = _downloadUri(task.source);
    final sourceHash = _digestText(task.source);
    final client = _clientFor(source);
    SafeDownloadOutput? lease;
    Map<String, dynamic>? saved;
    var prefix = 0;
    try {
      lease = await SafeDownloadOutput.claim(task);
      final stagingDirectory = lease.directory;
      final stagedOutput = lease.staging;
      try {
        saved =
            jsonDecode(await checkpoint.readAsString()) as Map<String, dynamic>;
        final count = saved['bytes'] as int;
        if (!task.restartPending &&
            saved['sourceHash'] == sourceHash &&
            _httpValidator({'etag': saved['validator'] as String? ?? ''}) !=
                null &&
            count >= 0 &&
            count <= await output.length() &&
            saved['sha256'] == await _httpDigest(output, count, task.id)) {
          prefix = count;
        }
      } on DownloadCancelled {
        rethrow;
      } on Object {
        saved = null;
      }
      if (prefix == 0 && threadCount > 1) {
        final ranged = await _downloadHttpWithRanges(
          task,
          sourceUri: source,
          outputFile: stagedOutput,
          client: client,
          speedLimiter: limiter,
          threadCount: threadCount,
          onProgress: onProgress,
        );
        if (ranged != null) {
          await stagedOutput.rename(output.path);
          return ranged;
        }
      }
      var request = http.Request('GET', source);
      if (prefix > 0) {
        request.headers['Range'] = 'bytes=$prefix-';
        request.headers['If-Range'] = saved!['validator'] as String;
      }
      var response = await _sendHttp(task.id, client, request);
      if (response.statusCode == 416) {
        // 作者: long。416 不以同长度推断完成；重新获取完整实体，避免旧内容被误报成功。
        await response.stream.listen((_) {}).cancel();
        prefix = 0;
        response = await _sendHttp(
          task.id,
          client,
          http.Request('GET', source),
        );
      }
      final validator = _httpValidator(response.headers);
      final finalUrlHash = _digestText(
        (response.request?.url ?? source).toString(),
      );
      final append = prefix > 0 && response.statusCode == 206;
      int? total;
      if (response.statusCode == 206) {
        final range = _httpRange(response.headers['content-range']);
        if (!append ||
            range == null ||
            range.$1 != prefix ||
            range.$2 + 1 != range.$3 ||
            validator != saved?['validator'] ||
            finalUrlHash != saved?['finalUrlHash'] ||
            (saved?['total'] != null && saved!['total'] != range.$3) ||
            (response.contentLength != null &&
                response.contentLength != range.$3 - prefix)) {
          throw const HttpException('续传实体或 Content-Range 与断点不一致');
        }
        total = range.$3;
      } else if (response.statusCode == 200) {
        prefix = 0;
        total = response.contentLength;
      } else {
        throw HttpException('HTTP ${response.statusCode}', uri: source);
      }
      // 作者: long。先写独立临时文件再原子替换，避免目标在检查后变为符号链接时改写目录外文件。
      final file = await stagedOutput.open(mode: FileMode.write);
      final digest = SHA256Digest();
      try {
        if (append) {
          await for (final chunk in output.openRead(0, prefix)) {
            if (_cancelled.contains(task.id)) throw const DownloadCancelled();
            await file.writeFrom(chunk);
            final bytes = Uint8List.fromList(chunk);
            digest.update(bytes, 0, bytes.length);
          }
        }
      } catch (_) {
        await file.close();
        rethrow;
      }
      var downloaded = prefix;
      final sampler = TransferSpeedSampler(initialBytes: prefix);
      var current = task.copyWith(
        state: DownloadState.running,
        downloadedBytes: prefix,
        totalBytes: total,
        clearTotalBytes: total == null,
        clearError: true,
      );
      try {
        await onProgress(current);
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 30),
          onTimeout: (sink) {
            if (!abort.isCompleted) abort.complete();
            sink.addError(TimeoutException('下载等待超时'));
            sink.close();
          },
        )) {
          if (_cancelled.contains(task.id)) throw const DownloadCancelled();
          if (total != null && downloaded + chunk.length > total) {
            throw const HttpException('响应正文超过声明长度');
          }
          await limiter.throttle(
            chunk.length,
            isCancelled: () => _cancelled.contains(task.id),
          );
          if (_cancelled.contains(task.id)) throw const DownloadCancelled();
          await file.writeFrom(chunk);
          final bytes = Uint8List.fromList(chunk);
          digest.update(bytes, 0, bytes.length);
          downloaded += chunk.length;
          current = current.copyWith(
            downloadedBytes: downloaded,
            currentSpeedBytesPerSecond: sampler.sample(downloaded),
          );
          await onProgress(current);
        }
      } finally {
        await file.flush();
        await file.close();
        await stagedOutput.rename(output.path);
        // 作者: long。暂停和网络中断也保存可信前缀；异常进程退出没有新检查点时安全完整重下。
        final temporary = File(p.join(stagingDirectory.path, 'checkpoint'));
        final hash = Uint8List(32);
        digest.doFinal(hash, 0);
        await temporary.writeAsString(
          jsonEncode({
            'sourceHash': sourceHash,
            'finalUrlHash': finalUrlHash,
            'validator': validator,
            'total': total,
            'bytes': downloaded,
            'sha256': hash
                .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
                .join(),
          }),
          flush: true,
        );
        await temporary.rename(checkpoint.path);
      }
      _ensureTransferComplete(task.protocol, downloaded, total);
      _ensureTransferComplete(task.protocol, await output.length(), total);
      if (await output.length() != downloaded) {
        throw const HttpException('落盘长度与下载进度不一致');
      }
      return current.copyWith(
        state: DownloadState.finished,
        downloadedBytes: downloaded,
        currentSpeedBytesPerSecond: 0,
        clearError: true,
      );
    } on http.RequestAbortedException {
      if (_cancelled.contains(task.id)) throw const DownloadCancelled();
      rethrow;
    } finally {
      if (!abort.isCompleted) abort.complete();
      _httpAborts.remove(task.id);
      await lease?.close();
      if (!identical(client, _client)) client.close();
    }
  }

  String? _httpValidator(Map<String, String> headers) {
    final etag = headers['etag'];
    if (etag != null && etag.startsWith('"') && etag.endsWith('"')) return etag;
    // 作者: long。修改时间相同不能证明资源未换版，与 Rust 一样只对强 ETag 开启续传/分段。
    return null;
  }

  (int, int, int)? _httpRange(String? value) {
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(value ?? '');
    if (match == null) return null;
    final start = int.parse(match[1]!);
    final end = int.parse(match[2]!);
    final total = int.parse(match[3]!);
    return start <= end && end < total ? (start, end, total) : null;
  }

  String _digestText(String value) => SHA256Digest()
      .process(Uint8List.fromList(utf8.encode(value)))
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  Future<String> _httpDigest(File file, int length, String taskId) async {
    final digest = SHA256Digest();
    await for (final chunk in file.openRead(0, length)) {
      if (_cancelled.contains(taskId)) throw const DownloadCancelled();
      final bytes = Uint8List.fromList(chunk);
      digest.update(bytes, 0, bytes.length);
    }
    final result = Uint8List(32);
    digest.doFinal(result, 0);
    return result.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<http.StreamedResponse> _sendHttp(
    String id,
    http.Client client,
    http.Request source,
  ) async {
    final abort = _httpAborts[id]!;
    var uri = source.url;
    final headers = Map<String, String>.of(source.headers);
    for (var redirects = 0; redirects <= 10; redirects++) {
      final request =
          http.AbortableRequest(source.method, uri, abortTrigger: abort.future)
            ..followRedirects = false
            ..headers.addAll(headers);
      final response = await client
          .send(request)
          .timeout(
            const Duration(seconds: 30),
            onTimeout: () {
              if (!abort.isCompleted) abort.complete();
              throw TimeoutException('连接或响应等待超时');
            },
          );
      if ([301, 302, 303, 307, 308].contains(response.statusCode)) {
        await response.stream.listen((_) {}).cancel();
        final location = response.headers['location'];
        if (location == null) throw const HttpException('重定向缺少地址');
        final next = uri.resolve(location);
        if (!['http', 'https'].contains(next.scheme)) {
          throw const HttpException('重定向协议不支持');
        }
        if (next.origin != uri.origin) headers.remove('authorization');
        uri = next;
        continue;
      }
      return http.StreamedResponse(
        response.stream,
        response.statusCode,
        contentLength: response.contentLength,
        headers: response.headers,
        request: request,
      );
    }
    throw const HttpException('重定向次数过多');
  }

  Future<DownloadTask?> _downloadHttpWithRanges(
    DownloadTask task, {
    required Uri sourceUri,
    required File outputFile,
    required http.Client client,
    required DownloadSpeedLimiter speedLimiter,
    required int threadCount,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    final headResponse = await _sendHttp(
      task.id,
      client,
      http.Request('HEAD', sourceUri),
    );
    await headResponse.stream.listen((_) {}).cancel();
    if (headResponse.statusCode < HttpStatus.ok ||
        headResponse.statusCode >= HttpStatus.multipleChoices) {
      return null;
    }

    final totalBytes =
        headResponse.contentLength ??
        int.tryParse(
          headResponse.headers[HttpHeaders.contentLengthHeader] ?? '',
        );
    final acceptRanges =
        headResponse.headers[HttpHeaders.acceptRangesHeader]?.toLowerCase() ??
        '';
    final validator = _httpValidator(headResponse.headers);
    if (validator == null ||
        totalBytes == null ||
        totalBytes <= 0 ||
        !acceptRanges.contains('bytes')) {
      return null;
    }

    final maxThreadsForPayload = (totalBytes ~/ _minimumRangePartBytes)
        .clamp(1, threadCount)
        .toInt();
    final effectiveThreadCount = maxThreadsForPayload;
    if (effectiveThreadCount <= 1) {
      return null;
    }

    final partFiles = List.generate(
      effectiveThreadCount,
      (index) => File('${outputFile.path}.part$index'),
    );
    for (final partFile in partFiles) {
      if (await partFile.exists()) {
        await partFile.delete();
      }
    }

    var current = task.copyWith(
      state: DownloadState.running,
      downloadedBytes: 0,
      totalBytes: totalBytes,
      clearError: true,
    );
    await onProgress(current);

    final partDownloadedBytes = List<int>.filled(effectiveThreadCount, 0);
    var lastEmit = DateTime.now();
    final speedSampler = TransferSpeedSampler();
    final chunkSize = (totalBytes / effectiveThreadCount).ceil();
    var rangeFailed = false;

    int displayedDownloadedBytes() =>
        partDownloadedBytes.fold<int>(0, (total, bytes) => total + bytes);

    Future<void> downloadPart(int index) async {
      final start = index * chunkSize;
      final end = (start + chunkSize - 1).clamp(0, totalBytes - 1).toInt();
      if (start > end) return;

      const maxPartAttempts = 3;
      final expectedPartBytes = end - start + 1;
      for (var attempt = 0; attempt < maxPartAttempts; attempt += 1) {
        if (rangeFailed || _cancelled.contains(task.id)) {
          throw const DownloadCancelled();
        }

        var partBytesThisAttempt = 0;
        final request = http.Request('GET', sourceUri)
          ..headers['Range'] = 'bytes=$start-$end'
          ..headers['If-Range'] = validator;
        try {
          final response = await _sendHttp(task.id, client, request);
          if (response.statusCode != HttpStatus.partialContent) {
            throw HttpException('HTTP ${response.statusCode}', uri: sourceUri);
          }
          if (_httpRange(response.headers['content-range']) !=
                  (start, end, totalBytes) ||
              _httpValidator(response.headers) != validator) {
            throw const HttpException('分片实体或 Content-Range 不一致');
          }
          if (response.request?.url != headResponse.request?.url) {
            throw const HttpException('分片响应来源不一致');
          }

          final sink = partFiles[index].openWrite(mode: FileMode.write);
          try {
            await for (final chunk in response.stream.timeout(
              const Duration(seconds: 30),
            )) {
              if (rangeFailed || _cancelled.contains(task.id)) {
                throw const DownloadCancelled();
              }

              await speedLimiter.throttle(
                chunk.length,
                isCancelled: () => rangeFailed || _cancelled.contains(task.id),
              );
              if (rangeFailed || _cancelled.contains(task.id)) {
                throw const DownloadCancelled();
              }

              sink.add(chunk);
              partBytesThisAttempt += chunk.length;
              if (partBytesThisAttempt > partDownloadedBytes[index]) {
                partDownloadedBytes[index] = partBytesThisAttempt;
              }
              final downloaded = displayedDownloadedBytes();
              final now = DateTime.now();
              if (now.difference(lastEmit).inMilliseconds >= 250 ||
                  downloaded == totalBytes) {
                current = current.copyWith(
                  downloadedBytes: downloaded,
                  totalBytes: totalBytes,
                  currentSpeedBytesPerSecond: speedSampler.sample(downloaded),
                );
                await onProgress(current);
                lastEmit = now;
              }
            }
          } finally {
            await sink.flush();
            await sink.close();
          }

          if (partBytesThisAttempt != expectedPartBytes) {
            throw IncompleteTransferException(
              protocol: task.protocol,
              expectedBytes: expectedPartBytes,
              actualBytes: partBytesThisAttempt,
            );
          }

          return;
        } on DownloadCancelled {
          rethrow;
        } on Object catch (error) {
          final retryable = describeDownloadFailure(
            error,
            source: task.source,
            protocol: task.protocol,
          ).retryable;
          if (!retryable || attempt == maxPartAttempts - 1) {
            rangeFailed = true;
            final abort = _httpAborts[task.id];
            if (abort != null && !abort.isCompleted) abort.complete();
            rethrow;
          }
          await _waitForRangeRetry(
            task.id,
            Duration(milliseconds: 200 * (attempt + 1)),
            isRangeFailed: () => rangeFailed,
          );
        }
      }
    }

    try {
      await Future.wait(
        List.generate(effectiveThreadCount, (index) => downloadPart(index)),
      );
      if (_cancelled.contains(task.id)) {
        throw const DownloadCancelled();
      }

      final sink = outputFile.openWrite(mode: FileMode.write);
      try {
        for (final partFile in partFiles) {
          await sink.addStream(partFile.openRead());
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      for (final partFile in partFiles) {
        if (await partFile.exists()) {
          await partFile.delete();
        }
      }

      _cancelled.remove(task.id);
      return current.copyWith(
        state: DownloadState.finished,
        downloadedBytes: totalBytes,
        totalBytes: totalBytes,
        currentSpeedBytesPerSecond: 0,
        clearError: true,
      );
    } catch (_) {
      for (final partFile in partFiles) {
        if (await partFile.exists()) {
          await partFile.delete();
        }
      }
      rethrow;
    }
  }

  Future<void> _waitForRangeRetry(
    String taskId,
    Duration duration, {
    required bool Function() isRangeFailed,
  }) async {
    final deadline = DateTime.now().add(duration);
    while (DateTime.now().isBefore(deadline)) {
      if (_cancelled.contains(taskId) || isRangeFailed()) {
        throw const DownloadCancelled();
      }
      final remaining = deadline.difference(DateTime.now());
      await Future<void>.delayed(
        remaining > const Duration(milliseconds: 25)
            ? const Duration(milliseconds: 25)
            : remaining,
      );
    }
  }

  Future<DownloadTask> downloadFtp(
    DownloadTask task, {
    int speedLimitKbps = 0,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    _cancelled.remove(task.id);
    final speedLimiter = DownloadSpeedLimiter.fromKbps(speedLimitKbps);
    final spec = FtpTransferSpec.fromUri(
      Uri.parse(task.source),
      fileName: task.fileName,
    );
    final output = await SafeDownloadOutput.claim(task);
    final outputFile = output.staging;
    const partialBytes = 0;
    MobileFtpClient? connected;
    try {
      final ftp = await MobileFtpClient.connect(
        spec,
        isCancelled: () => _cancelled.contains(task.id),
      );
      connected = ftp;
      await ftp.login(spec);
      await ftp.binary();
      await ftp.protectDataConnections();
      final totalBytes = await ftp.size(spec.remotePath);
      if (partialBytes > 0) {
        await ftp.resume(partialBytes);
      }

      var current = task.copyWith(
        state: DownloadState.running,
        downloadedBytes: partialBytes,
        totalBytes: totalBytes,
        clearError: true,
      );
      await onProgress(current);

      final dataSocket = await ftp.openPassiveDataSocket();
      await ftp.beginRetrieve(spec.remotePath);
      final sink = outputFile.openWrite(
        mode: partialBytes > 0 ? FileMode.append : FileMode.write,
      );
      var downloaded = partialBytes;
      final speedSampler = TransferSpeedSampler(initialBytes: partialBytes);
      try {
        downloaded = await pipeFtpData(
          dataSocket: dataSocket,
          sink: sink,
          startingBytes: partialBytes,
          isCancelled: () => _cancelled.contains(task.id),
          throttleBytes: (bytes) => speedLimiter.throttle(
            bytes,
            isCancelled: () => _cancelled.contains(task.id),
          ),
          onProgress: (bytes) async {
            current = current.copyWith(
              downloadedBytes: bytes,
              totalBytes: totalBytes,
              currentSpeedBytesPerSecond: speedSampler.sample(bytes),
            );
            await onProgress(current);
          },
        );
      } on FtpException catch (error) {
        if (error.message.contains('cancelled')) {
          throw const DownloadCancelled();
        }
        rethrow;
      } finally {
        await sink.flush();
        await sink.close();
      }
      await ftp.completeRetrieve();
      _ensureTransferComplete(task.protocol, downloaded, totalBytes);
      if (_cancelled.contains(task.id)) throw const DownloadCancelled();
      await output.publish();
      _cancelled.remove(task.id);
      return current.copyWith(
        state: DownloadState.finished,
        downloadedBytes: downloaded,
        totalBytes: totalBytes,
        clearTotalBytes: totalBytes == null,
        clearError: true,
      );
    } catch (_) {
      if (_cancelled.contains(task.id)) throw const DownloadCancelled();
      rethrow;
    } finally {
      await connected?.close();
      await output.close();
    }
  }

  Future<DownloadTask> downloadM3u8(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    _cancelled.remove(task.id);
    final speedLimiter = DownloadSpeedLimiter.fromKbps(speedLimitKbps);
    final outputDir = Directory(task.outputFolder);
    await outputDir.create(recursive: true);
    final playlistUri = Uri.parse(task.source);
    final playlistText = await _readText(playlistUri);
    final mediaPlaylistUri = await _mediaPlaylistUri(
      playlistUri,
      playlistText,
      variantIndex: task.hlsVariantIndex,
    );
    final mediaText = mediaPlaylistUri == playlistUri
        ? playlistText
        : await _readText(mediaPlaylistUri);
    final hlsParts = _hlsSegments(mediaPlaylistUri, mediaText);
    // 作者: long
    // 只有 MPEG-TS 播放列表适合“保留 TS”；fMP4 已经是 MP4 容器，不能仅因开关状态把扩展名伪装成 .ts。
    final keepTransportStream =
        task.hlsKeepTransportStream && hlsParts.initSegment == null;
    final outputName = _hlsOutputFileName(task.fileName, keepTransportStream);
    final lease = await SafeDownloadOutput.claim(
      task.copyWith(fileName: outputName),
    );
    SafeDownloadOutput? transportLease;
    try {
      if (!keepTransportStream && hlsParts.initSegment == null) {
        transportLease = await SafeDownloadOutput.claim(
          task.copyWith(fileName: p.setExtension(outputName, '.ts')),
        );
      }
      final outputFile = lease.staging;
      final tempTsFile = File(p.join(lease.directory.path, 'transport.ts'));
      final segmentDir = Directory('${tempTsFile.path}.segments');
      final segments = hlsParts.segments;
      if (segments.isEmpty) {
        throw const FormatException(
          'm3u8 playlist has no downloadable segments.',
        );
      }

      var current = task.copyWith(
        state: DownloadState.running,
        downloadedBytes: 0,
        totalBytes: null,
        clearTotalBytes: true,
        clearError: true,
      );
      await onProgress(current);

      if (await outputFile.exists()) {
        await outputFile.delete();
      }
      if (await tempTsFile.exists()) {
        await tempTsFile.delete();
      }
      await segmentDir.create(recursive: true);

      var downloaded = 0;
      var completedSegments = 0;
      var lastEmit = DateTime.now();
      final speedSampler = TransferSpeedSampler();
      final keyCache = <Uri, Future<Uint8List>>{};
      final segmentFiles = List.generate(
        segments.length,
        (index) => File(
          p.join(segmentDir.path, '${index.toString().padLeft(6, '0')}.ts'),
        ),
      );
      final workerCount = threadCount
          .clamp(1, segments.length)
          .clamp(1, 2)
          .toInt();
      var nextSegmentIndex = 0;

      Future<void> reportProgress({bool force = false}) async {
        final now = DateTime.now();
        if (!force &&
            now.difference(lastEmit).inMilliseconds < 250 &&
            completedSegments < segments.length) {
          return;
        }
        current = current.copyWith(
          downloadedBytes: downloaded,
          totalBytes: null,
          clearTotalBytes: true,
          currentSpeedBytesPerSecond: speedSampler.sample(downloaded),
        );
        await onProgress(current);
        lastEmit = now;
      }

      Future<void> downloadSegment(int index) async {
        final segment = segments[index];
        if (_cancelled.contains(task.id)) {
          throw const DownloadCancelled();
        }
        final cachedFile = segmentFiles[index];
        final cachedLength = await cachedFile.exists()
            ? await cachedFile.length()
            : 0;
        if (cachedLength > 0) {
          downloaded += cachedLength;
          completedSegments += 1;
          await reportProgress(force: completedSegments == segments.length);
          return;
        }
        final bytes = await _readHlsResourceBytes(
          uri: segment.uri,
          byteRange: segment.byteRange,
          speedLimiter: speedLimiter,
          taskId: task.id,
        );
        if (_cancelled.contains(task.id)) {
          throw const DownloadCancelled();
        }
        final segmentBytes = await _decodeHlsSegment(segment, bytes, keyCache);
        await cachedFile.writeAsBytes(segmentBytes);
        downloaded += segmentBytes.length;
        completedSegments += 1;
        await reportProgress(force: completedSegments == segments.length);
      }

      Future<void> worker() async {
        while (true) {
          if (_cancelled.contains(task.id)) {
            throw const DownloadCancelled();
          }
          final index = nextSegmentIndex;
          nextSegmentIndex += 1;
          if (index >= segments.length) {
            return;
          }
          await downloadSegment(index);
        }
      }

      int? fragmentedOutputBytes;
      try {
        await Future.wait(
          List.generate(workerCount, (_) => worker()),
          eagerError: false,
        );
        if (_cancelled.contains(task.id)) {
          throw const DownloadCancelled();
        }

        if (hlsParts.initSegment == null) {
          final sink = tempTsFile.openWrite(mode: FileMode.write);
          try {
            for (final segmentFile in segmentFiles) {
              await sink.addStream(segmentFile.openRead());
            }
          } finally {
            await sink.flush();
            await sink.close();
          }
        } else {
          fragmentedOutputBytes = await _writeFragmentedMp4Output(
            initSegment: hlsParts.initSegment!,
            segmentFiles: segmentFiles,
            outputMp4: outputFile,
            speedLimiter: speedLimiter,
            taskId: task.id,
            onInitBytes: (bytes) async {
              downloaded += bytes;
              await reportProgress(force: true);
            },
          );
        }
      } catch (_) {
        if (await tempTsFile.exists()) {
          await tempTsFile.delete();
        }
        rethrow;
      }

      late final int outputBytes;
      try {
        outputBytes =
            fragmentedOutputBytes ??
            (keepTransportStream
                ? await tempTsFile
                      .rename(outputFile.path)
                      .then((_) => outputFile.length())
                : await _remuxHlsTransportStream(
                    sourceTs: tempTsFile,
                    outputMp4: outputFile,
                    playlistUri: mediaPlaylistUri,
                    taskId: task.id,
                  ));
      } on FormatException catch (error) {
        // 作者: long。格式错误或不支持的轨道不能宣称封装成功；保留原始 TS 与失败阶段，供检查或重试。
        if (transportLease == null) rethrow;
        if (_cancelled.contains(task.id)) throw const DownloadCancelled();
        await tempTsFile.rename(transportLease.staging.path);
        final bytes = await transportLease.staging.length();
        await transportLease.publish();
        return current.copyWith(
          fileName: p.basename(transportLease.target.path),
          downloadedBytes: bytes,
          totalBytes: bytes,
          state: DownloadState.failed,
          hlsPendingFinalize: true,
          error: error.message,
          currentSpeedBytesPerSecond: 0,
        );
      }
      try {
        if (await tempTsFile.exists()) {
          await tempTsFile.delete();
        }
      } catch (_) {
        // Leaving a hidden temporary TS is safer than failing a completed MP4.
      }
      if (await segmentDir.exists()) {
        await segmentDir.delete(recursive: true);
      }

      if (_cancelled.contains(task.id)) throw const DownloadCancelled();
      await lease.publish();
      _cancelled.remove(task.id);
      return current.copyWith(
        state: DownloadState.finished,
        fileName: outputName,
        downloadedBytes: outputBytes,
        totalBytes: outputBytes,
        clearError: true,
      );
    } finally {
      try {
        await transportLease?.close();
      } finally {
        await lease.close();
      }
    }
  }

  Future<DownloadTask> downloadSftp(
    DownloadTask task, {
    int speedLimitKbps = 0,
    String? knownHosts,
    MobileCredential? credential,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    _cancelled.remove(task.id);
    final speedLimiter = DownloadSpeedLimiter.fromKbps(speedLimitKbps);
    final spec = SftpTransferSpec.fromUri(
      Uri.parse(task.source),
      fileName: task.fileName,
    );
    final output = await SafeDownloadOutput.claim(task);
    final outputFile = output.staging;
    const partialBytes = 0;
    MobileSftpClient? connected;
    try {
      final sftp = await MobileSftpClient.connect(
        spec,
        knownHosts: knownHosts,
        credential: credential,
        isCancelled: () => _cancelled.contains(task.id),
      );
      connected = sftp;
      final totalBytes = await sftp.size(spec.remotePath);
      var current = task.copyWith(
        state: DownloadState.running,
        downloadedBytes: partialBytes,
        totalBytes: totalBytes,
        clearError: true,
      );
      await onProgress(current);

      final sink = outputFile.openWrite(
        mode: partialBytes > 0 ? FileMode.append : FileMode.write,
      );
      var downloaded = partialBytes;
      final speedSampler = TransferSpeedSampler(initialBytes: partialBytes);
      try {
        downloaded = await sftp.download(
          remotePath: spec.remotePath,
          sink: sink,
          startingBytes: partialBytes,
          isCancelled: () => _cancelled.contains(task.id),
          throttleBytes: (bytes) => speedLimiter.throttle(
            bytes,
            isCancelled: () => _cancelled.contains(task.id),
          ),
          onProgress: (bytes) async {
            current = current.copyWith(
              downloadedBytes: bytes,
              totalBytes: totalBytes,
              currentSpeedBytesPerSecond: speedSampler.sample(bytes),
            );
            await onProgress(current);
          },
        );
      } on SftpDownloadCancelled {
        throw const DownloadCancelled();
      } finally {
        await sink.flush();
        await sink.close();
      }

      _ensureTransferComplete(task.protocol, downloaded, totalBytes);
      if (_cancelled.contains(task.id)) throw const DownloadCancelled();
      await output.publish();
      _cancelled.remove(task.id);
      return current.copyWith(
        state: DownloadState.finished,
        downloadedBytes: downloaded,
        totalBytes: totalBytes,
        clearTotalBytes: totalBytes == null,
        clearError: true,
      );
    } catch (_) {
      if (_cancelled.contains(task.id)) throw const DownloadCancelled();
      rethrow;
    } finally {
      await connected?.close();
      await output.close();
    }
  }

  Future<DownloadTask> downloadTorrent(
    DownloadTask task, {
    int speedLimitKbps = 0,
    required FutureOr<void> Function(DownloadTask task) onProgress,
    TorrentMetadataSelector? onMetadata,
  }) async {
    _cancelled.remove(task.id);
    try {
      final finished = await _torrentRunner.download(
        task,
        speedLimitKbps: speedLimitKbps,
        onProgress: onProgress,
        isCancelled: () => _cancelled.contains(task.id),
        onMetadata: onMetadata,
      );
      _cancelled.remove(task.id);
      return finished;
    } on TorrentDownloadCancelled {
      throw const DownloadCancelled();
    } on TorrentMetadataSelectionCancelled {
      throw const DownloadCancelled();
    }
  }

  Future<DownloadTask> downloadSmb(
    DownloadTask task, {
    int speedLimitKbps = 0,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    _cancelled.remove(task.id);
    try {
      final finished = await downloadSmbTask(
        task,
        speedLimitKbps: speedLimitKbps,
        onProgress: onProgress,
        isCancelled: () => _cancelled.contains(task.id),
      );
      _cancelled.remove(task.id);
      return finished;
    } on SmbDownloadCancelled {
      throw const DownloadCancelled();
    }
  }

  Future<String> _readText(Uri uri) async {
    return utf8.decode(await _readSmallResponse(uri, 8 * 1024 * 1024));
  }

  Future<Uint8List> _readSmallResponse(Uri uri, int maximum) async {
    final response = await _client
        .send(http.Request('GET', uri))
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('HTTP ${response.statusCode}', uri: uri);
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 30),
    )) {
      if (bytes.length + chunk.length > maximum) {
        throw const FormatException('HLS 元数据超过安全大小限制');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<Uint8List> _readResponseBytes(
    http.StreamedResponse response, {
    required DownloadSpeedLimiter speedLimiter,
    required String taskId,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 30),
    )) {
      if (_cancelled.contains(taskId)) {
        throw const DownloadCancelled();
      }
      await speedLimiter.throttle(
        chunk.length,
        isCancelled: () => _cancelled.contains(taskId),
      );
      if (_cancelled.contains(taskId)) {
        throw const DownloadCancelled();
      }
      if (builder.length + chunk.length > 32 * 1024 * 1024) {
        throw const FormatException('HLS 资源超过内存安全上限');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<Uri> _mediaPlaylistUri(
    Uri playlistUri,
    String playlistText, {
    int? variantIndex,
  }) async {
    final lines = _playlistLines(playlistText);
    final variants = <int, Uri>{};
    var trackIndex = 0;
    for (var index = 0; index < lines.length; index += 1) {
      if (lines[index].startsWith('#EXT-X-MEDIA:')) {
        final attrs = _parseHlsAttributes(
          lines[index].substring('#EXT-X-MEDIA:'.length),
        );
        if (attrs['TYPE'] == 'AUDIO' && attrs.containsKey('URI')) {
          throw const FormatException('当前回退引擎不支持外置 HLS 音轨');
        }
      }
      if (lines[index].startsWith('#EXT-X-I-FRAME-STREAM-INF:')) {
        // 作者: long。保留与 Rust 预览相同的清单下标，关键帧轨占位但不能下载。
        trackIndex++;
      } else if (lines[index].startsWith('#EXT-X-STREAM-INF:')) {
        final originalIndex = trackIndex++;
        for (var next = index + 1; next < lines.length; next += 1) {
          if (!lines[next].startsWith('#')) {
            variants[originalIndex] = playlistUri.resolve(lines[next]);
            break;
          }
        }
      }
    }
    if (trackIndex != 0) {
      if (variants.isEmpty) throw const FormatException('没有可下载的 HLS 正片轨道');
      final uri = variants[variantIndex ?? variants.keys.first];
      if (uri == null) throw const FormatException('所选 HLS 清晰度不可用于完整下载');
      return uri;
    }
    return playlistUri;
  }

  HlsPlaylistParts _hlsSegments(Uri playlistUri, String playlistText) {
    final lines = _playlistLines(playlistText);
    if (!lines.contains('#EXT-X-ENDLIST')) {
      throw const FormatException('HLS 播放列表尚未结束，不能作为完整文件下载。');
    }
    final segments = <HlsSegment>[];
    HlsKey? currentKey;
    HlsMap? initSegment;
    _PendingHlsByteRange? pendingByteRange;
    int? nextImplicitByteRangeOffset;
    Uri? previousByteRangeUri;
    var mediaSequence = 0;
    var segmentIndex = 0;

    for (final line in lines) {
      if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        mediaSequence =
            int.tryParse(line.substring('#EXT-X-MEDIA-SEQUENCE:'.length)) ?? 0;
      } else if (line.startsWith('#EXT-X-KEY:')) {
        currentKey = _parseHlsKey(playlistUri, line);
      } else if (line.startsWith('#EXT-X-MAP:')) {
        // 作者: long。回退引擎尚未处理加密 MAP 和多 MAP，明确拒绝以免把密文或缺段视频标为完成。
        if (currentKey != null || initSegment != null) {
          throw const FormatException('此 HLS 初始化段需要 Rust 引擎处理');
        }
        final attrs = _parseHlsAttributes(line.substring('#EXT-X-MAP:'.length));
        final uri = attrs['URI'];
        if (uri == null || uri.isEmpty) {
          throw const FormatException('HLS map is missing URI.');
        }
        initSegment = HlsMap(
          uri: playlistUri.resolve(uri),
          byteRange: attrs['BYTERANGE'] == null
              ? null
              : _parseHlsMapByteRange(attrs['BYTERANGE']!),
        );
      } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
        pendingByteRange = _parseHlsByteRange(
          line.substring('#EXT-X-BYTERANGE:'.length),
        );
      } else if (!line.startsWith('#')) {
        final segmentUri = playlistUri.resolve(line);
        HlsByteRange? byteRange;
        final pending = pendingByteRange;
        if (pending != null) {
          final offset = pending.offset;
          if (offset == null) {
            // 作者: long
            // HLS 允许后续 BYTERANGE 省略 @offset，此时只能沿用同一个媒体资源的上一段结尾，换 URI 时必须拒绝以免拼出错误内容。
            if (nextImplicitByteRangeOffset == null ||
                previousByteRangeUri != segmentUri) {
              throw const FormatException(
                'HLS BYTERANGE without offset requires a previous byte range segment with the same URI.',
              );
            }
            byteRange = HlsByteRange(
              offset: nextImplicitByteRangeOffset,
              length: pending.length,
            );
          } else {
            byteRange = HlsByteRange(offset: offset, length: pending.length);
          }
          nextImplicitByteRangeOffset = byteRange.offset + byteRange.length;
          previousByteRangeUri = segmentUri;
          pendingByteRange = null;
        } else {
          nextImplicitByteRangeOffset = null;
          previousByteRangeUri = null;
        }

        segments.add(
          HlsSegment(
            uri: segmentUri,
            sequence: mediaSequence + segmentIndex,
            key: currentKey,
            byteRange: byteRange,
          ),
        );
        segmentIndex += 1;
      }
    }

    if (pendingByteRange != null) {
      throw const FormatException('HLS BYTERANGE is missing a media segment.');
    }

    return HlsPlaylistParts(initSegment: initSegment, segments: segments);
  }

  List<String> _playlistLines(String playlistText) {
    return playlistText
        .split(RegExp(r'\r?\n'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList(growable: false);
  }

  String _hlsOutputFileName(String fileName, bool keepTransportStream) {
    final extension = p.extension(fileName).toLowerCase();
    if (keepTransportStream) {
      return extension == '.ts'
          ? fileName
          : '${p.basenameWithoutExtension(fileName)}.ts';
    }
    if (extension == '.mp4') {
      return fileName;
    }
    return '${p.basenameWithoutExtension(fileName)}.mp4';
  }

  Future<Uint8List> _readHlsResourceBytes({
    required Uri uri,
    required HlsByteRange? byteRange,
    required DownloadSpeedLimiter speedLimiter,
    required String taskId,
  }) async {
    final request = http.Request('GET', uri);
    if (byteRange != null) {
      request.headers[HttpHeaders.rangeHeader] =
          'bytes=${byteRange.offset}-${byteRange.endInclusive}';
    }
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 30));
    final validStatus = byteRange == null
        ? response.statusCode == HttpStatus.ok
        : response.statusCode == HttpStatus.partialContent ||
              response.statusCode == HttpStatus.ok;
    if (!validStatus) {
      throw HttpException('HTTP ${response.statusCode}', uri: uri);
    }
    if (byteRange == null) {
      return _readResponseBytes(
        response,
        speedLimiter: speedLimiter,
        taskId: taskId,
      );
    }

    if (response.statusCode == HttpStatus.partialContent) {
      final match = RegExp(
        r'^bytes (\d+)-(\d+)/(\d+|\*)$',
      ).firstMatch(response.headers['content-range'] ?? '');
      if (match == null ||
          int.parse(match[1]!) != byteRange.offset ||
          int.parse(match[2]!) != byteRange.endInclusive) {
        throw const FormatException('HLS 响应范围与请求不一致');
      }
    }
    if (byteRange.length > 32 * 1024 * 1024) {
      throw const FormatException('HLS 分片超过内存安全上限');
    }
    final bytes = BytesBuilder(copy: false);
    var skip = response.statusCode == 200 ? byteRange.offset : 0;
    // 作者: long。源站忽略 Range 时逐块丢弃前缀，只保存目标区间，不能缓冲整个媒体对象。
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 30),
    )) {
      if (_cancelled.contains(taskId)) throw const DownloadCancelled();
      await speedLimiter.throttle(
        chunk.length,
        isCancelled: () => _cancelled.contains(taskId),
      );
      final discarded = skip.clamp(0, chunk.length);
      skip -= discarded;
      final keep = response.statusCode == 200
          ? (chunk.length - discarded).clamp(0, byteRange.length - bytes.length)
          : chunk.length;
      if (bytes.length + keep > byteRange.length) {
        throw const FormatException('HLS 响应超过请求范围');
      }
      bytes.add(chunk.sublist(discarded, discarded + keep));
      if (response.statusCode == 200 && bytes.length == byteRange.length) break;
    }
    if (skip != 0 || bytes.length != byteRange.length) {
      throw const FormatException('HLS 响应未达到请求范围');
    }
    return bytes.takeBytes();
  }

  Future<int> _remuxHlsTransportStream({
    required File sourceTs,
    required File outputMp4,
    required Uri playlistUri,
    required String taskId,
  }) async {
    try {
      // 作者: long
      // iOS 对本地 TS 使用 AVFoundation 转 MP4 有限制，先走 Dart；已确认的格式错误不能交给另一解析器绕过。
      return await remuxTsFileToFragmentedMp4(
        sourceTs: sourceTs,
        outputMp4: outputMp4,
        isCancelled: () => _cancelled.contains(taskId),
      );
    } on TsRemuxCancelled {
      throw const DownloadCancelled();
    } on TsRemuxLimit {
      if (!Platform.isAndroid) rethrow;
    } on TsRemuxInvalid {
      // 作者: long。明确损坏/多轨混写风险必须停止；其他编码支持缺口仍可交给平台尝试。
      rethrow;
    } catch (_) {
      if (await outputMp4.exists()) {
        await outputMp4.delete();
      }
    }

    Map<String, Object?>? result;
    try {
      result = await _mediaChannel
          .invokeMapMethod<String, Object?>('remuxTsToMp4', {
            'sourcePath': sourceTs.path,
            'outputPath': outputMp4.path,
            'playlistUrl': playlistUri.toString(),
          })
          .timeout(const Duration(minutes: 5));
    } on Object catch (error) {
      // 作者: long。平台兜底失败也回到保留 TS 的收尾分支，不能随临时目录一起删除已下载媒体。
      throw FormatException('TS 转封装失败，已保留原文件：$error');
    }
    final outputBytes = _readPlatformInt(result?['outputBytes']);
    final fileBytes = await outputMp4.exists() ? await outputMp4.length() : 0;
    final size = outputBytes ?? fileBytes;
    if (size <= 0) {
      throw const FormatException('HLS MP4 转封装产物为空，已保留原文件。');
    }
    return size;
  }

  Future<int> _writeFragmentedMp4Output({
    required HlsMap initSegment,
    required List<File> segmentFiles,
    required File outputMp4,
    required DownloadSpeedLimiter speedLimiter,
    required String taskId,
    required Future<void> Function(int bytes) onInitBytes,
  }) async {
    final initBytes = await _readHlsResourceBytes(
      uri: initSegment.uri,
      byteRange: initSegment.byteRange,
      speedLimiter: speedLimiter,
      taskId: taskId,
    );
    await onInitBytes(initBytes.length);
    if (await outputMp4.exists()) {
      await outputMp4.delete();
    }

    // 作者: long
    // fMP4 HLS 的 init segment 已包含 ftyp/moov，后续 m4s 分片按播放列表顺序拼接即可形成可校验的 fragmented MP4。
    final sink = outputMp4.openWrite(mode: FileMode.write);
    try {
      sink.add(initBytes);
      for (final segmentFile in segmentFiles) {
        await sink.addStream(segmentFile.openRead());
      }
    } finally {
      await sink.flush();
      await sink.close();
    }

    final outputBytes = await outputMp4.length();
    if (outputBytes <= 0) {
      throw StateError('HLS fragmented MP4 output was empty.');
    }
    return outputBytes;
  }

  _PendingHlsByteRange _parseHlsByteRange(String value) {
    final parts = value.trim().split('@');
    if (parts.isEmpty || parts.length > 2) {
      throw FormatException('Invalid HLS BYTERANGE: $value');
    }
    final length = int.tryParse(parts.first.trim());
    final offset = parts.length == 2 ? int.tryParse(parts[1].trim()) : null;
    if (length == null || length <= 0) {
      throw FormatException('Invalid HLS BYTERANGE length: $value');
    }
    if (parts.length == 2 && (offset == null || offset < 0)) {
      throw FormatException('Invalid HLS BYTERANGE offset: $value');
    }
    return _PendingHlsByteRange(length: length, offset: offset);
  }

  HlsByteRange _parseHlsMapByteRange(String value) {
    final pending = _parseHlsByteRange(value);
    return HlsByteRange(offset: pending.offset ?? 0, length: pending.length);
  }

  int? _readPlatformInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  HlsKey? _parseHlsKey(Uri playlistUri, String line) {
    final attrs = _parseHlsAttributes(line.substring('#EXT-X-KEY:'.length));
    final method = attrs['METHOD']?.toUpperCase();
    if (method == null) {
      throw const FormatException('HLS key is missing METHOD.');
    }
    if (method == 'NONE') {
      return null;
    }
    if (method != 'AES-128') {
      throw FormatException('Unsupported HLS key method: $method');
    }
    final keyFormat = attrs['KEYFORMAT'];
    if (keyFormat != null && keyFormat != 'identity') {
      throw FormatException('Unsupported HLS KEYFORMAT: $keyFormat');
    }
    final uri = attrs['URI'];
    if (uri == null || uri.isEmpty) {
      throw const FormatException('AES-128 HLS key is missing URI.');
    }

    return HlsKey(
      uri: playlistUri.resolve(uri),
      iv: attrs['IV'] == null ? null : _parseHlsIv(attrs['IV']!),
    );
  }

  Map<String, String> _parseHlsAttributes(String value) {
    final attributes = <String, String>{};
    final buffer = StringBuffer();
    final parts = <String>[];
    var quoted = false;

    for (var index = 0; index < value.length; index += 1) {
      final char = value[index];
      if (char == '"') {
        quoted = !quoted;
        continue;
      }
      if (char == ',' && !quoted) {
        parts.add(buffer.toString());
        buffer.clear();
      } else {
        buffer.write(char);
      }
    }
    if (buffer.isNotEmpty) {
      parts.add(buffer.toString());
    }

    for (final part in parts) {
      final equals = part.indexOf('=');
      if (equals <= 0) {
        continue;
      }
      attributes[part.substring(0, equals).trim()] = part
          .substring(equals + 1)
          .trim();
    }
    return attributes;
  }

  Future<Uint8List> _decodeHlsSegment(
    HlsSegment segment,
    Uint8List bytes,
    Map<Uri, Future<Uint8List>> keyCache,
  ) async {
    final key = segment.key;
    if (key == null) {
      // 作者: long。读取结果已是独立字节缓冲，明文不再复制，两个分片并发也只保留各自一份载荷。
      return bytes;
    }

    final keyBytes = await _hlsKeyBytes(key.uri, keyCache);
    final iv = key.iv ?? _hlsSequenceIv(segment.sequence);
    return _decryptAes128Cbc(bytes, keyBytes, iv);
  }

  Future<Uint8List> _hlsKeyBytes(
    Uri uri,
    Map<Uri, Future<Uint8List>> keyCache,
  ) {
    return keyCache.putIfAbsent(uri, () async {
      final bytes = await _readSmallResponse(uri, 16);
      if (bytes.length != 16) {
        throw FormatException(
          'AES-128 HLS key must be 16 bytes, got ${bytes.length}.',
        );
      }
      return bytes;
    });
  }

  Uint8List _parseHlsIv(String value) {
    final hex = value.startsWith('0x') || value.startsWith('0X')
        ? value.substring(2)
        : value;
    if (hex.length != 32) {
      throw FormatException(
        'HLS IV must be 16 bytes of hex, got ${hex.length} hex chars.',
      );
    }

    final bytes = Uint8List(16);
    for (var index = 0; index < 16; index += 1) {
      bytes[index] = int.parse(
        hex.substring(index * 2, index * 2 + 2),
        radix: 16,
      );
    }
    return bytes;
  }

  Uint8List _hlsSequenceIv(int sequence) {
    final iv = Uint8List(16);
    final byteData = ByteData.view(iv.buffer);
    byteData.setUint64(8, sequence);
    return iv;
  }

  Uint8List _decryptAes128Cbc(
    Uint8List ciphertext,
    Uint8List key,
    Uint8List iv,
  ) {
    final cipher = PaddedBlockCipher('AES/CBC/PKCS7')
      ..init(
        false,
        PaddedBlockCipherParameters<ParametersWithIV<KeyParameter>, Null>(
          ParametersWithIV<KeyParameter>(KeyParameter(key), iv),
          null,
        ),
      );
    return cipher.process(ciphertext);
  }

  Uri _downloadUri(String source) {
    final uri = Uri.parse(source);
    if (uri.scheme == 'webdav') {
      return uri.replace(scheme: 'http');
    }
    if (uri.scheme == 'webdavs') {
      return uri.replace(scheme: 'https');
    }
    return uri;
  }

  http.Client _clientFor(Uri uri) {
    if (uri.scheme == 'https' &&
        uri.queryParameters['allowBadCertificate'] == 'true') {
      final httpClient = HttpClient()
        ..badCertificateCallback = (_, _, _) => true;
      return IOClient(httpClient);
    }
    return _client;
  }
}

void _ensureTransferComplete(
  String protocol,
  int actualBytes,
  int? expectedBytes,
) {
  if (expectedBytes == null || actualBytes == expectedBytes) {
    return;
  }
  // 作者: long
  // FTP/SFTP/HTTP 流正常结束不代表远端声明的内容已完整到达；完成前核对长度，避免截断文件被写成 finished 和 100%。
  throw IncompleteTransferException(
    protocol: protocol,
    expectedBytes: expectedBytes,
    actualBytes: actualBytes,
  );
}

class HlsSegment {
  const HlsSegment({
    required this.uri,
    required this.sequence,
    required this.key,
    required this.byteRange,
  });

  final Uri uri;
  final int sequence;
  final HlsKey? key;
  final HlsByteRange? byteRange;
}

class HlsPlaylistParts {
  const HlsPlaylistParts({required this.initSegment, required this.segments});

  final HlsMap? initSegment;
  final List<HlsSegment> segments;
}

class HlsMap {
  const HlsMap({required this.uri, required this.byteRange});

  final Uri uri;
  final HlsByteRange? byteRange;
}

class HlsByteRange {
  const HlsByteRange({required this.offset, required this.length});

  final int offset;
  final int length;

  int get endInclusive => offset + length - 1;
}

class _PendingHlsByteRange {
  const _PendingHlsByteRange({required this.length, required this.offset});

  final int length;
  final int? offset;
}

class HlsKey {
  const HlsKey({required this.uri, required this.iv});

  final Uri uri;
  final Uint8List? iv;
}
