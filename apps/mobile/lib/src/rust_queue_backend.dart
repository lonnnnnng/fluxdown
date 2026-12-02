import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pointycastle/digests/sha256.dart';

import 'download_task.dart';
import 'core_bridge.dart';
import 'ffi/fluxdown_ffi.dart';
import 'native_queue_snapshot.dart';
import 'native_maintenance.dart';
import 'native_queue_worker.dart';

/// Rust 队列异步运行的统一结果，保留核心报告或错误供控制器决定回退策略。
class RustQueueRunResult {
  const RustQueueRunResult({required this.state, this.report, this.error});

  final String state;
  final Map<String, Object?>? report;
  final String? error;

  bool get finished => state == 'finished';
  bool get failed => state == 'failed';
}

/// 移动端 Rust 队列的迁移适配层。
///
/// Flutter 队列仍负责承载 handedOff 等移动端专属状态；可由 Rust 执行的任务
/// 会通过完整字段导入 native queue.json，再以任务 ID 幂等对齐，避免重启后重复入队。
class RustQueueBackend {
  RustQueueBackend({
    required this.core,
    required this.storePath,
    NativeQueueWorker? worker,
  }) : _worker = worker ?? NativeQueueWorker(core.libraryPath);

  final FluxDownCoreFfi core;
  final String storePath;
  String? _knownHosts;
  final _persisted = <String, String>{};
  final _snapshot = NativeQueueSnapshot();
  final _removedIds = <String>{};
  List<FluxDownCoreTask> _changedTasks = [];
  bool _didChange = false;
  final NativeQueueWorker _worker;
  int _readGeneration = 0;
  int _pollers = 0;
  Future<void>? _refreshing;

  Set<String> takeRemovedTaskIds() {
    final removed = Set<String>.of(_removedIds);
    _removedIds.clear();
    return removed;
  }

  final _acknowledgedDeletes = <String>{};

  void resetDeletionAcknowledgements() => _acknowledgedDeletes.clear();

  void synchronizeDeletions(Iterable<String> ids) {
    _readGeneration++;
    final pending = ids
        .where((id) => !_acknowledgedDeletes.contains(id))
        .toList();
    if (pending.isEmpty) return;
    final confirmed = core.queueRemoveMany(storePath, pending);
    _acknowledgedDeletes.addAll(confirmed);
    for (final id in confirmed) {
      _persisted.remove(id);
    }
  }

  @visibleForTesting
  int get rememberedTaskCount => _persisted.length;

  String _fingerprint(Map<String, Object?> payload) => SHA256Digest()
      .process(utf8.encode(jsonEncode(payload)))
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  void setSftpKnownHosts(String? content) {
    _knownHosts = content?.trim().isNotEmpty == true ? content!.trim() : null;
  }

  Future<Directory?> _knownHostsSnapshot() async {
    final content = _knownHosts;
    if (content == null) return null;
    // 作者: long
    // FFI 接受 OpenSSH 文件路径而非正文；每个句柄保留独立快照直到终态，避免设置修改覆盖正在认证的连接。
    final parent = Directory(
      '${File(storePath).parent.path}/.connection-policy',
    );
    await parent.create(recursive: true);
    final directory = await parent.createTemp('run-');
    await File(
      '${directory.path}/known_hosts',
    ).writeAsString('$content\n', flush: true);
    return directory;
  }

  bool supportsTask(DownloadTask task) {
    // 作者: long
    // Rust 队列覆盖 HTTP/WebDAV 家族、HLS VOD，以及已经完成 metadata 选择的
    // Torrent/Magnet。metadata 预览统一由 Rust FFI 提供；native 不可用或解析失败时新建任务直接报错。
    return switch (task.protocol) {
      'http' ||
      'https' ||
      'webdav' ||
      'webdavs' ||
      'ftp' ||
      'ftps' ||
      'sftp' ||
      'smb' ||
      'm3u8' => true,
      'torrent' || 'magnet' => task.torrentFiles.isNotEmpty,
      _ => false,
    };
  }

  FluxDownCoreTask enqueue(DownloadTask task) {
    _readGeneration++;
    final added = core.queueAdd(storePath, _requestFor(task));
    _acknowledgedDeletes.remove(task.id);
    _remember(added);
    return added;
  }

  void ensureTasks(Iterable<DownloadTask> tasks) {
    final existing = list().map((task) => task.id).toSet();
    for (final task in tasks) {
      if (supportsTask(task) && !existing.contains(task.id)) {
        core.queueUpsert(storePath, _taskPayload(task));
      }
    }
  }

  /// 将冲突合并后的完整快照写回 Rust 队列。
  ///
  /// `ensureTasks` 只负责补齐缺失任务，不能覆盖 native 中较旧的同 ID 快照；
  /// 迁移事务需要显式 upsert，才能把 Flutter 侧较新的设置、状态和进度同步回去。
  List<FluxDownCoreTask> upsertTasks(Iterable<DownloadTask> tasks) {
    _readGeneration++;
    final payloads = <Map<String, Object?>>[];
    for (final task in tasks) {
      if (supportsTask(task)) {
        final payload = _taskPayload(task);
        if (_persisted[task.id] == _fingerprint(payload)) continue;
        payloads.add(payload);
      }
    }
    if (payloads.isEmpty) return const [];
    final saved = core.queueUpsertMany(storePath, payloads);
    for (final task in saved) {
      _remember(task);
    }
    return saved;
  }

  void _remember(FluxDownCoreTask task) {
    final projected = task.toDownloadTask();
    if (projected != null) {
      // 作者: long。去重仍比较完整内容，但只驻留固定长度摘要，避免重复保存大型 Torrent 文件清单。
      _persisted[task.id] = _fingerprint(_taskPayload(projected));
    }
  }

  List<FluxDownCoreTask> list() {
    _refresh();
    return _snapshot.cursor == null ? _changedTasks : _snapshot.tasks;
  }

  void _refresh() {
    _readGeneration++;
    final delta = core.queueDelta(storePath, _snapshot.cursor);
    _applyRefresh(delta, delta == null ? core.queueList(storePath) : null);
  }

  Future<void> _refreshAsync() async {
    final inFlight = _refreshing;
    if (inFlight != null) return inFlight;
    final operation = () async {
      while (true) {
        final generation = _readGeneration;
        final delta = await _worker.call('delta', storePath, _snapshot.cursor);
        final full = delta == null
            ? (await _worker.call('list', storePath, null) as List)
                  .cast<FluxDownCoreTask>()
            : null;
        // 作者: long。同步读取或用户操作已推进快照时，旧 reset 的缺席项不是删除，必须重新取最新结果。
        if (generation != _readGeneration) continue;
        _applyRefresh((delta as Map?)?.cast<String, Object?>(), full);
        _readGeneration++;
        break;
      }
    }();
    _refreshing = operation;
    try {
      await operation;
    } finally {
      _refreshing = null;
    }
  }

  @visibleForTesting
  Future<void> refreshOffThread() => _refreshAsync();

  void closeWorker() => _worker.close();

  Future<List<FluxDownCoreTask>> listOffThread() async {
    await _refreshAsync();
    return _snapshot.cursor == null ? _changedTasks : _snapshot.tasks;
  }

  Future<int> restoreMixedBackup({
    required Map<String, Object?> backup,
    required Iterable<DownloadTask> nativeTasks,
    required Iterable<DownloadTask> mobileTasks,
    required String mobileQueuePath,
    String? outputDir,
  }) async {
    _readGeneration++;
    try {
      return ((await nativeMaintenance(core.libraryPath, storePath, {
                'action': 'importMixed',
                'backup': backup,
                'nativeTasks': nativeTasks.map(_requestFor).toList(),
                'mobileTasks': mobileTasks
                    .map((task) => task.toJson())
                    .toList(),
                'mobileQueuePath': mobileQueuePath,
                'outputDir': outputDir,
              }))['imported']
              as num)
          .toInt();
    } finally {
      // 作者: long。恢复前发出的 delta 不能遮住刚导入任务；在途读取会发现代次改变并重查。
      _readGeneration++;
    }
  }

  Future<void> recoverMixedBackup() async {
    if (!await File('$storePath.restore-pending.json').exists()) return;
    await nativeMaintenance(core.libraryPath, storePath, {
      'action': 'recoverRestore',
    });
  }

  void _applyRefresh(
    Map<String, Object?>? delta,
    List<FluxDownCoreTask>? full,
  ) {
    if (delta != null) {
      try {
        _snapshot.apply(delta);
      } on FluxDownCoreException {
        _snapshot.apply(core.queueDelta(storePath, null)!);
      }
      _changedTasks = _snapshot.changed;
      _didChange = _snapshot.didChange;
      _removedIds.addAll(_snapshot.removed);
      for (final id in _snapshot.removed) {
        _persisted.remove(id);
      }
      for (final task in _changedTasks) {
        _removedIds.remove(task.id);
        _remember(task);
      }
      return;
    }
    final tasks = full!;
    final ids = tasks.map((task) => task.id).toSet();
    _removedIds.addAll(_persisted.keys.where((id) => !ids.contains(id)));
    _persisted.removeWhere((id, _) => !ids.contains(id));
    _changedTasks = tasks;
    _didChange = true;
    for (final task in tasks) {
      _remember(task);
    }
  }

  FluxDownCoreTask pause(String taskId) {
    _readGeneration++;
    return core.queuePause(storePath, taskId);
  }

  List<FluxDownCoreTask> operateMany(List<String> ids, String action) {
    _readGeneration++;
    return core.queueOperateMany(storePath, ids, action);
  }

  FluxDownCoreTask resume(String taskId) {
    _readGeneration++;
    return core.queueResume(storePath, taskId);
  }

  void remove(String taskId) {
    synchronizeDeletions([taskId]);
  }

  FluxDownCoreTask reset(String taskId) {
    _readGeneration++;
    return core.queueReset(storePath, taskId);
  }

  Future<FluxDownCoreTask> editTask(Map<String, Object?> edit) async {
    _readGeneration++;
    final task = FluxDownCoreTask.fromJson(
      await nativeMaintenance(core.libraryPath, storePath, {
        'action': 'editTask',
        'edit': edit,
      }),
    );
    // 作者: long。异步保存期间可能有轮询返回，提交后的代次再次递增，迟到快照不能回退编辑结果。
    _readGeneration++;
    _remember(task);
    return task;
  }

  Future<RustQueueRunResult> runQueued({
    List<String>? taskIds,
    int concurrency = 5,
    int threadCount = 16,
    int retryAttempts = 3,
    int speedLimitKbps = 0,
    Map<String, Map<String, String>> runtimeCredentials = const {},
    Duration pollInterval = const Duration(milliseconds: 200),
    FutureOr<void> Function(List<FluxDownCoreTask> tasks)? onProgress,
  }) async {
    final policy = await _knownHostsSnapshot();
    var safeToClean = true;
    try {
      final handle = core.queueRunQueuedAsync(storePath, {
        'taskIds': ?taskIds,
        'includeTaskReports': false,
        'concurrency': concurrency,
        'threadCount': threadCount,
        'retryAttempts': retryAttempts,
        'speedLimitKbps': speedLimitKbps,
        'runtimeCredentials': runtimeCredentials,
        if (policy != null) 'sftpKnownHosts': '${policy.path}/known_hosts',
        'hlsNativeFinalize': true,
      });
      final runId = handle['runId'];
      if (runId is! String || runId.isEmpty) {
        throw const FluxDownCoreException('Rust 队列未返回运行句柄');
      }
      safeToClean = false;
      final result = await _pollRun(
        runId,
        pollInterval: pollInterval,
        onProgress: onProgress,
      );
      safeToClean = true;
      return result;
    } finally {
      // 作者: long。句柄终态前路径必须有效；进程异常退出留下的策略文件不会被后续运行复用。
      if (safeToClean && policy != null) await policy.delete(recursive: true);
    }
  }

  Future<RustQueueRunResult> runTask(
    String taskId, {
    bool respectSchedule = false,
    int concurrency = 5,
    int threadCount = 16,
    int retryAttempts = 3,
    int speedLimitKbps = 0,
    Map<String, String>? runtimeCredential,
    Duration pollInterval = const Duration(milliseconds: 200),
    FutureOr<void> Function(List<FluxDownCoreTask> tasks)? onProgress,
  }) async {
    final policy = await _knownHostsSnapshot();
    var safeToClean = true;
    try {
      final handle = core.queueRunWithOptionsAsync(storePath, taskId, {
        'respectSchedule': respectSchedule,
        'concurrency': concurrency,
        'threadCount': threadCount,
        'retryAttempts': retryAttempts,
        'speedLimitKbps': speedLimitKbps,
        if (policy != null) 'sftpKnownHosts': '${policy.path}/known_hosts',
        'hlsNativeFinalize': true,
        if (runtimeCredential != null)
          'runtimeCredentials': {taskId: runtimeCredential},
      });
      final runId = handle['runId'];
      if (runId is! String || runId.isEmpty) {
        throw const FluxDownCoreException('Rust 单任务未返回运行句柄');
      }
      safeToClean = false;
      final result = await _pollRun(
        runId,
        pollInterval: pollInterval,
        onProgress: onProgress,
      );
      safeToClean = true;
      return result;
    } finally {
      if (safeToClean && policy != null) await policy.delete(recursive: true);
    }
  }

  Future<RustQueueRunResult> _pollRun(
    String runId, {
    required Duration pollInterval,
    FutureOr<void> Function(List<FluxDownCoreTask> tasks)? onProgress,
  }) async {
    _pollers++;
    try {
      var initial = true;
      while (true) {
        await _refreshAsync();
        if (initial || _didChange) {
          await onProgress?.call(
            initial && _snapshot.cursor != null
                ? _snapshot.tasks
                : _changedTasks,
          );
          initial = false;
        }
        final status = core.queueRunStatus(runId);
        final state = status['state'] as String? ?? 'failed';
        if (state == 'finished' || state == 'failed') {
          return RustQueueRunResult(
            state: state,
            report: (status['report'] as Map?)?.cast<String, Object?>(),
            error: status['error'] as String?,
          );
        }
        await Future<void>.delayed(pollInterval);
      }
    } finally {
      if (--_pollers == 0) _worker.close();
      // 作者: long
      // 只有终态句柄才能被 Rust 回收；异常时尝试回收，若仍在运行则保留句柄避免丢失可观测状态。
      try {
        core.queueRunForget(runId);
      } on Object {
        unawaited(releaseRunWhenFinished(core, runId));
      }
    }
  }

  Map<String, Object?> _requestFor(DownloadTask task) {
    return {
      'taskId': task.id,
      'source': task.source,
      'outputOwner': task.outputOwner,
      'scheduledAtMs': task.scheduledAt?.millisecondsSinceEpoch,
      'outputDir': task.outputFolder,
      'fileName': task.fileName,
      'completedOutputPath': task.completedOutputPath,
      'expectedSha256': task.expectedSha256,
      'credentialRef': task.credentialRef,
      'torrentFileIndices': task.selectedTorrentFileIndexes,
      'torrentName': task.torrentName,
      'torrentFiles': task.torrentFiles
          .map(
            (file) => {
              'index': file.index,
              'path': file.path,
              'name': file.name,
              'size': file.size,
              'isStreamable': file.isStreamable,
            },
          )
          .toList(growable: false),
      'hlsVariantIndex': task.hlsVariantIndex,
      'hlsAudioLanguage': task.hlsAudioLanguage,
      'hlsKeepTransportStream': task.hlsKeepTransportStream,
      'hlsPendingFinalize': task.hlsPendingFinalize,
      'restartPending': task.restartPending,
      'state': task.state.name,
      'downloadedBytes': task.downloadedBytes,
      'totalBytes': task.totalBytes,
      'currentSpeedBytesPerSecond': task.currentSpeedBytesPerSecond,
      'error': task.error,
      'speedLimitMbps': task.speedLimitMbps,
      'createdAtMs': task.createdAt.millisecondsSinceEpoch,
      'updatedAtMs': task.updatedAt.millisecondsSinceEpoch,
      'revision': task.revision,
      'queuePriority': task.queuePriority,
      'queueOrder': task.queueOrder,
      'queuedAtMs': task.queuedAt?.millisecondsSinceEpoch,
      'startedAtMs': task.startedAt?.millisecondsSinceEpoch,
      'finishedAtMs': task.finishedAt?.millisecondsSinceEpoch,
      'handoffBackend': task.handoffBackend,
      'handedOffAtMs': task.handedOffAt?.millisecondsSinceEpoch,
    };
  }

  Map<String, Object?> _taskPayload(DownloadTask task) => _requestFor(task);
  Future<int> restoreMobileTasks(
    Iterable<DownloadTask> tasks,
    String? outputDir,
  ) async =>
      ((await nativeMaintenance(core.libraryPath, storePath, {
                'action': 'importMobile',
                'tasks': tasks.map(_requestFor).toList(),
                'outputDir': outputDir,
              }))['imported']
              as num)
          .toInt();
}
