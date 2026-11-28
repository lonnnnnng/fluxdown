import 'dart:async';
import 'dart:io';

import 'package:dart_smb2/dart_smb2.dart';

import 'download_failure.dart';
import 'download_task.dart';
import 'transfer_metrics.dart';
import 'safe_download_output.dart';
import 'connection_guard.dart';

class SmbDownloadCancelled implements Exception {
  const SmbDownloadCancelled();
}

class SmbTransferSpec {
  const SmbTransferSpec({
    required this.host,
    required this.share,
    required this.remotePath,
    required this.fileName,
    this.username,
    this.password,
    this.domain,
    this.seal = false,
    this.signing = false,
  });

  factory SmbTransferSpec.fromUri(Uri uri, {String? fileName}) {
    if (uri.scheme != 'smb') {
      throw FormatException('Expected smb:// URL, got ${uri.scheme}.');
    }
    if (uri.host.isEmpty) {
      throw const FormatException('SMB URL must include a host.');
    }

    final segments = uri.pathSegments
        .map(Uri.decodeComponent)
        .where((part) => part.trim().isNotEmpty)
        .toList(growable: false);
    if (segments.length < 2) {
      throw const FormatException(
        'SMB URL must include a share and file path.',
      );
    }

    return SmbTransferSpec(
      host: uri.host,
      share: segments.first,
      remotePath: segments.skip(1).join('/'),
      fileName: fileName?.trim().isNotEmpty == true
          ? fileName!.trim()
          : segments.last,
      username: uri.userInfo.isEmpty
          ? null
          : Uri.decodeComponent(uri.userInfo.split(':').first),
      password: uri.userInfo.contains(':')
          ? Uri.decodeComponent(uri.userInfo.split(':').skip(1).join(':'))
          : null,
      domain: uri.queryParameters['domain'],
      seal: uri.queryParameters['seal'] == 'true',
      signing: uri.queryParameters['signing'] == 'true',
    );
  }

  final String host;
  final String share;
  final String remotePath;
  final String fileName;
  final String? username;
  final String? password;
  final String? domain;
  final bool seal;
  final bool signing;
}

class MobileSmbClient {
  MobileSmbClient(this._pool);

  final Smb2Pool _pool;

  static Future<MobileSmbClient> connect(SmbTransferSpec spec) async {
    final pool = await Smb2Pool.connect(
      host: spec.host,
      share: spec.share,
      user: spec.username,
      password: spec.password,
      domain: spec.domain,
      workers: 1,
      seal: spec.seal,
      signing: spec.signing,
    );
    return MobileSmbClient(pool);
  }

  Future<int> download({
    required String remotePath,
    required File outputFile,
    required bool Function() isCancelled,
    FutureOr<void> Function(int byteCount)? throttleBytes,
    required FutureOr<void> Function(int downloaded, int total) onProgress,
    required ConnectionGuard guard,
  }) async {
    final sink = outputFile.openWrite();
    var downloaded = 0;
    var total = 0;
    try {
      final chunks = StreamIterator(
        _pool.streamFile(
          remotePath,
          chunkSize: 64 * 1024,
          onProgress: (_, remoteTotal) => total = remoteTotal,
          isCanceled: isCancelled,
        ),
      );
      guard.own(() => unawaited(chunks.cancel()));
      while (await guard.wait(chunks.moveNext())) {
        final chunk = chunks.current;
        if (isCancelled()) {
          throw const SmbDownloadCancelled();
        }
        await throttleBytes?.call(chunk.length);
        if (isCancelled()) {
          throw const SmbDownloadCancelled();
        }
        sink.add(chunk);
        downloaded += chunk.length;
        await onProgress(downloaded, total);
      }
      return downloaded;
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  Future<void> close() => _pool.disconnect();
}

Future<DownloadTask> downloadSmbTask(
  DownloadTask task, {
  int speedLimitKbps = 0,
  required FutureOr<void> Function(DownloadTask task) onProgress,
  required bool Function() isCancelled,
}) async {
  final spec = SmbTransferSpec.fromUri(
    Uri.parse(task.source),
    fileName: task.fileName,
  );
  // 作者: long。先保护目标，再连接共享；失败或暂停只留下暂存数据，不能截断用户已有文件。
  final output = await SafeDownloadOutput.claim(task);
  final guard = ConnectionGuard(isCancelled);
  final speedLimiter = DownloadSpeedLimiter.fromKbps(speedLimitKbps);

  var current = task.copyWith(
    state: DownloadState.running,
    downloadedBytes: 0,
    totalBytes: null,
    clearTotalBytes: true,
    clearError: true,
  );
  final speedSampler = TransferSpeedSampler();

  try {
    final client = await guard.wait<MobileSmbClient>(
      MobileSmbClient.connect(spec),
      disposeLate: (lateClient) => unawaited(lateClient.close()),
    );
    final connectedClient = client;
    guard.own(
      () => unawaited(connectedClient.close().catchError((Object _) {})),
    );
    await onProgress(current);
    final downloaded = await client.download(
      remotePath: spec.remotePath,
      outputFile: output.staging,
      isCancelled: isCancelled,
      guard: guard,
      throttleBytes: (bytes) =>
          speedLimiter.throttle(bytes, isCancelled: isCancelled),
      onProgress: (bytes, total) async {
        current = current.copyWith(
          downloadedBytes: bytes,
          totalBytes: total > 0 ? total : null,
          clearTotalBytes: total <= 0,
          currentSpeedBytesPerSecond: speedSampler.sample(bytes),
        );
        await onProgress(current);
      },
    );
    final expectedBytes = current.totalBytes;
    if (expectedBytes != null && downloaded != expectedBytes) {
      // 作者: long
      // SMB 流可能在连接断开时提前结束；远端总大小已知时必须核对，不能把半截文件显示为已完成。
      throw IncompleteTransferException(
        protocol: task.protocol,
        expectedBytes: expectedBytes,
        actualBytes: downloaded,
      );
    }
    if (isCancelled()) throw const SmbDownloadCancelled();
    await output.publish();
    return current.copyWith(
      state: DownloadState.finished,
      downloadedBytes: downloaded,
      totalBytes: expectedBytes,
      clearTotalBytes: expectedBytes == null,
      clearError: true,
    );
  } on Smb2Exception catch (error) {
    if (error.message.toLowerCase().contains('cancel')) {
      throw const SmbDownloadCancelled();
    }
    rethrow;
  } on Object {
    if (isCancelled()) throw const SmbDownloadCancelled();
    rethrow;
  } finally {
    guard.close();
    await output.close();
  }
}
