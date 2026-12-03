import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:pointycastle/digests/sha256.dart';

import 'download_defaults.dart';
import 'download_failure.dart';
import 'download_task.dart';
import 'ffi/fluxdown_ffi.dart';
import 'mobile_downloader.dart';
import 'mobile_hls_finalizer.dart';
import 'mobile_credential_store.dart';
import 'mobile_torrent.dart';
import 'protocol.dart';
import 'rust_queue_backend.dart';
import 'task_store.dart';
import 'transfer_metrics.dart';
import 'queue_order.dart';
import 'backup_codec.dart';
import 'native_maintenance.dart';

class MobileQueueRunReport {
  const MobileQueueRunReport({
    required this.totalQueued,
    required this.started,
    required this.finished,
    required this.failed,
  });

  final int totalQueued;
  final int started;
  final int finished;
  final int failed;
}

class DownloadController {
  DownloadController({
    TaskStore? store,
    MobileDownloadRunner? runner,
    RustQueueBackend? rustBackend,
    MobileCredentialVault? credentialVault,
    String? sftpKnownHosts,
    String? rustQueuePath,
    MobileHlsFinalizer? hlsFinalizer,
    Future<String?> Function(DownloadTask)? checksumVerifier,
    void Function()? onChanged,
    this.onRowProgress,
  }) : _store = store ?? TaskStore(),
       _runner = runner ?? MobileDownloadRunner(),
       _rustBackend = rustBackend,
       _hlsFinalizer = hlsFinalizer ?? MobileHlsFinalizer(),
       _checksumVerifier = checksumVerifier,
       _credentialVault = credentialVault ?? MobileCredentialStore(),
       _sftpKnownHosts = sftpKnownHosts,
       _rustQueuePath = rustQueuePath ?? rustBackend?.storePath,
       _onChanged = onChanged {
    _runner.setSftpKnownHosts(_sftpKnownHosts);
    _rustBackend?.setSftpKnownHosts(_sftpKnownHosts);
  }

  final TaskStore _store;
  final MobileDownloadRunner _runner;
  final MobileHlsFinalizer _hlsFinalizer;
  final Future<String?> Function(DownloadTask)? _checksumVerifier;
  final Map<String, Future<void>> _hlsFinalizations = {};
  final Set<String> _heldHlsFinalizations = {};
  final RustQueueBackend? _rustBackend;
  final MobileCredentialVault _credentialVault;
  String? _sftpKnownHosts;
  final String? _rustQueuePath;
  final void Function()? _onChanged;
  final void Function(List<DownloadTask>)? onRowProgress;
  final List<DownloadTask> _tasks = [];
  final Map<String, int> _deletedTaskIds = {};
  final Set<String> _activeTaskIds = {};
  final Map<String, int> _executionGenerations = {};
  final Map<String, _StartRequest> _pendingStarts = {};
  Future<void> _saveQueue = Future.value();
  bool _canonicalPersistenceReady = false;
  Future<MobileQueueRunReport>? _queueRun;
  _QueueRunRequest? _pendingQueueRun;
  bool _totalLimitConfigured = false;
  bool _restoringBackup = false;

  List<DownloadTask> get tasks => List.unmodifiable(_tasks);

  void configureTotalLimit(int kbps) {
    _totalLimitConfigured = true;
    final backend = _rustBackend;
    try {
      if (backend == null) throw StateError('无原生预算');
      backend.core.reserveBandwidth(backend.storePath, 0, kbps * 1024);
      DownloadSpeedLimiter.configureTotal(
        kbps * 1024,
        consume: kbps <= 0
            ? null
            : (bytes) => backend.core.reserveBandwidth(
                backend.storePath,
                bytes,
                kbps * 1024,
              ),
        updateNative: (limit) =>
            backend.core.reserveBandwidth(backend.storePath, 0, limit),
      );
    } on Object {
      DownloadSpeedLimiter.configureTotal(kbps * 1024);
    }
  }

  Future<Map<String, Object?>> taskStorage(
    String id, {
    bool delete = false,
    String? previewToken,
  }) async {
    final backend = _rustBackend;
    if (backend == null) throw StateError('下载引擎不可用，无法验证文件归属');
    return nativeMaintenance(backend.core.libraryPath, backend.storePath, {
      'action': delete ? 'deleteFiles' : 'storage',
      'id': id,
      'previewToken': previewToken,
    });
  }

  Future<Map<String, Object?>> exportBackup() async => {
    'format': 'fluxdown-mobile',
    'version': 1,
    'queue': _rustBackend == null
        ? null
        : await nativeMaintenance(
            _rustBackend.core.libraryPath,
            _rustBackend.storePath,
            {'action': 'export'},
          ),
    // 作者: long。原生任务已在 canonical 备份中完整保存，不再复制一份全队列与Torrent文件表，降低导出峰值内存。
    'mobileTasks': _tasks
        .where((task) => _rustBackend?.supportsTask(task) != true)
        .map((task) => task.toJson())
        .toList(),
  };

  Map<String, Object?> exportDiagnostics() => {
    'format': 'fluxdown-diagnostics',
    'taskCount': _tasks.length,
    'tasks': _tasks
        .map(
          (task) => {
            'protocol': task.protocol,
            'state': task.state.name,
            'downloadedBytes': task.downloadedBytes,
            'hasError': task.error != null,
          },
        )
        .toList(),
  };

  Future<Map<String, Object?>?> previewBackup(Object document) async {
    final backup =
        (document is PreparedBackup
                ? document
                : await PreparedBackup.fromValue(
                    document as Map<String, Object?>,
                  ))
            .data;
    final queue = backup['format'] == 'fluxdown-queue'
        ? backup
        : backup['queue'];
    final backend = _rustBackend;
    if (queue is! Map) return null;
    if (backend == null) throw StateError('恢复原生队列需要可用的 Rust 引擎');
    return nativeMaintenance(backend.core.libraryPath, backend.storePath, {
      'action': 'preview',
      'backup': queue,
    });
  }

  Future<int> restoreBackup(Object document, String? output) async {
    if (_restoringBackup) throw StateError('备份正在恢复，请稍候');
    _restoringBackup = true;
    try {
      await _saveQueue.catchError((_) {});
      return await _restoreBackup(document, output);
    } finally {
      _restoringBackup = false;
    }
  }

  Future<int> _restoreBackup(Object document, String? output) async {
    final backup =
        (document is PreparedBackup
                ? document
                : await PreparedBackup.fromValue(
                    document as Map<String, Object?>,
                  ))
            .data;
    if (_activeTaskIds.isNotEmpty ||
        _hlsFinalizations.isNotEmpty ||
        _queueRun != null) {
      throw StateError('请先暂停所有任务，等待传输停止后再恢复');
    }
    final nativeBackup = backup['format'] == 'fluxdown-queue'
        ? backup
        : backup['queue'];
    final raw = backup['mobileTasks'] ?? const [];
    if ((backup['version'] != 1 && backup['format'] != null) ||
        raw is! List ||
        raw.length > 10000) {
      throw const FormatException('备份格式不支持');
    }
    final candidates = await prepareRestoreTasks(raw);
    if (output?.isNotEmpty == true &&
        (!p.isAbsolute(output!) || !await Directory(output).exists())) {
      throw const FormatException('重定位目录必须是已有绝对目录');
    }
    var count = 0;
    final oldIds = _tasks.map((task) => task.id).toSet();
    final nativeIds = <String>{};
    final deletedIds = <String>{..._deletedTaskIds.keys};
    final backend = _rustBackend;
    if (backend != null) {
      if (nativeBackup is Map) {
        nativeIds.addAll(
          ((nativeBackup['tasks'] as List).cast<Map>()).map(
            (task) => task['id'] as String,
          ),
        );
      }
      final nativeCandidates = candidates
          .where(
            (task) =>
                backend.supportsTask(task) &&
                !oldIds.contains(task.id) &&
                !nativeIds.contains(task.id) &&
                !deletedIds.contains(task.id),
          )
          .toList();
      final mobileCandidates = candidates
          .where(
            (task) =>
                !backend.supportsTask(task) &&
                !oldIds.contains(task.id) &&
                !nativeIds.contains(task.id) &&
                !deletedIds.contains(task.id),
          )
          .map((task) => _restoredBackupTask(task, output))
          .toList();
      // 作者: long。不再先导入 native 再保存投影；两侧持久化在同一个可恢复事务中完成。
      count = await backend.restoreMixedBackup(
        backup: nativeBackup is Map
            ? Map<String, Object?>.from(nativeBackup)
            : {
                'format': 'fluxdown-queue',
                'version': 1,
                'tasks': const <Object?>[],
              },
        nativeTasks: nativeCandidates,
        mobileTasks: mobileCandidates,
        mobileQueuePath: (await _store.queueFile).path,
        outputDir: output,
      );
      try {
        final persisted = await _store.loadSnapshot();
        final native = await backend.listOffThread();
        _tasks
          ..clear()
          ..addAll(persisted.tasks);
        _deletedTaskIds
          ..clear()
          ..addAll(persisted.deletedTaskIds);
        final merged = _mergeRustTasks(native);
        _tasks
          ..clear()
          ..addAll(merged);
      } on Object catch (error) {
        throw StateError('队列已恢复，但列表刷新失败，请重新打开应用：$error');
      }
      _emit();
      return count;
    }
    if (nativeBackup is Map) throw StateError('恢复原生队列需要可用的 Rust 引擎');
    final snapshot = List<DownloadTask>.of(_tasks);
    for (final task in candidates) {
      if (oldIds.contains(task.id) ||
          deletedIds.contains(task.id) ||
          nativeIds.contains(task.id)) {
        continue;
      }
      _tasks.add(_restoredBackupTask(task, output));
      count++;
    }
    try {
      await _save();
    } on Object {
      _tasks
        ..clear()
        ..addAll(snapshot);
      _emit();
      rethrow;
    }
    _emit();
    return count;
  }

  DownloadTask _restoredBackupTask(DownloadTask task, String? output) =>
      task.copyWith(
        state: DownloadState.paused,
        outputFolder: output?.isNotEmpty == true ? output : null,
        currentSpeedBytesPerSecond: 0,
        hlsPendingFinalize: output?.isNotEmpty == true
            ? false
            : task.hlsPendingFinalize,
        downloadedBytes: output?.isNotEmpty == true ? 0 : task.downloadedBytes,
        clearTotalBytes: output?.isNotEmpty == true,
        clearCompletedOutputPath: output?.isNotEmpty == true,
        clearFinishedAt: output?.isNotEmpty == true,
        clearStartedAt: output?.isNotEmpty == true,
        clearError: true,
      );

  // 作者: long
  /// 设置移动端 SFTP 主机身份策略；内容只作为应用配置传给本次连接，任务 JSON
  /// 仍只保存源链接和凭据引用，避免把主机密钥配置复制到每个任务。
  void setSftpKnownHosts(String? content) {
    final normalized = content?.trim();
    _sftpKnownHosts = normalized == null || normalized.isEmpty
        ? null
        : normalized;
    _runner.setSftpKnownHosts(_sftpKnownHosts);
    _rustBackend?.setSftpKnownHosts(_sftpKnownHosts);
  }

  bool get hasRunnableTasks => _tasks.any((task) => task.canRun);

  Future<void> load() async {
    final backend = _rustBackend;
    _canonicalPersistenceReady = false;
    if (backend == null &&
        _rustQueuePath != null &&
        await File('$_rustQueuePath.restore-pending.json').exists()) {
      throw StateError('备份恢复尚未收尾，需要可用的 Rust 引擎恢复后再打开队列');
    }
    if (backend != null) await backend.recoverMixedBackup();
    if (backend != null) {
      try {
        // 作者: long
        // 先处理上次未提交的迁移事务，再读取 Flutter 队列；否则内存可能继续使用
        // 被中断事务写入的半套快照，导致恢复后的磁盘状态又被旧内存覆盖。
        await _store.recoverPendingMigration(rustQueuePath: backend.storePath);
      } on Object {
        // 恢复异常时不覆盖原始文件；后续 beginMigrationBackup 会再次建立保护边界。
      }
    }
    final flutterSnapshot = await _store.loadSnapshot();
    TaskQueueSnapshot? rustFallbackSnapshot;
    final rustQueuePath = _rustQueuePath;
    if (backend == null && rustQueuePath != null) {
      try {
        rustFallbackSnapshot = await _store.loadRustSnapshot(rustQueuePath);
      } on Object {
        // Rust 文件损坏或版本过新时保留 Flutter 侧快照，避免一次升级直接清空列表。
        rustFallbackSnapshot = null;
      }
    }
    final initialTasks = {
      for (final task in flutterSnapshot.tasks) task.id: task,
    };
    for (final native in rustFallbackSnapshot?.tasks ?? <DownloadTask>[]) {
      final local = initialTasks[native.id];
      if (local == null ||
          _nativeTaskWins(
            local,
            native,
            localWasInterrupted: local.state == DownloadState.running,
          )) {
        initialTasks[native.id] = native;
      }
    }
    _tasks
      ..clear()
      ..addAll(initialTasks.values);
    _deletedTaskIds
      ..clear()
      ..addAll(rustFallbackSnapshot?.deletedTaskIds ?? const {})
      ..addAll(flutterSnapshot.deletedTaskIds);
    backend?.resetDeletionAcknowledgements();
    _tasks.removeWhere((task) => _deletedTaskIds.containsKey(task.id));
    QueueMigrationBackup? migrationBackup;
    var migrationFailed = false;
    if (backend != null) {
      try {
        // 作者: long
        // Flutter/Rust 队列在迁移期间必须共享同一份可恢复快照；先建立事务 marker，
        // 再处理 running 恢复和双向合并，避免 App 在中途被杀后留下半套状态。
        migrationBackup = await _store.beginMigrationBackup(
          rustQueuePath: backend.storePath,
        );
      } on Object {
        // 备份失败时不触碰 native 队列，保留 Flutter 队列并让本次启动走 Dart 回退。
        migrationBackup = null;
      }
    }
    final interruptedAt = DateTime.now().toUtc();
    final interruptedTaskIds = <String>{
      for (final task in _tasks)
        if (task.state == DownloadState.running) task.id,
    };
    var recoveredInterruptedTask = false;
    // 作者: long
    // 先记录上次进程留下的 running，不立即把它改成 paused；否则 copyWith 会刷新
    // updatedAt，反而可能让 stale Flutter 快照压过 Rust 已经落盘的 finished 状态。
    // 双队列合并完成后，只对仍没有更可靠 native 终态的任务做中断恢复。
    if (backend == null || migrationBackup == null) {
      recoveredInterruptedTask = _recoverInterruptedTasks(
        interruptedTaskIds,
        interruptedAt,
      );
    }
    _tasks.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    var reconciledRustQueue = false;
    if (backend != null && migrationBackup != null) {
      try {
        _purgeRustTombstones(backend);
        // 作者: long
        // App 重新启动后，Rust 的 running 任务已没有可接管的 Flutter 运行句柄；
        // 先转为暂停，再按任务时间戳合并两份快照，避免旧 native 进度覆盖用户保存的队列。
        for (final native in backend.list()) {
          if (native.state == 'running') {
            backend.pause(native.id);
          }
        }
        final merged = _mergeRustTasks(
          backend.list(),
          interruptedTaskIds: interruptedTaskIds,
        );
        _tasks
          ..clear()
          ..addAll(merged);
        recoveredInterruptedTask = _recoverInterruptedTasks(
          interruptedTaskIds,
          interruptedAt,
        );
        // 作者: long
        // 合并结果以任务 ID 为唯一键回写两侧；本地较新的设置/进度会覆盖 native，
        // native 孤儿或较新的运行态则先导入 Flutter，避免双文件各自继续分叉。
        backend.upsertTasks(merged);
        final synchronizedNativeTasks = backend.list();
        // 作者: long
        // 合并读取依赖现有 Flutter 例外任务，必须先算结果再 clear；级联调用先清空会把无 metadata 的旧任务丢掉。
        final synchronized = _mergeRustTasks(
          synchronizedNativeTasks,
          interruptedTaskIds: interruptedTaskIds,
        );
        _tasks
          ..clear()
          ..addAll(synchronized);
        _tasks.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        // 作者: long
        // Rust 管理支持的任务；旧版无 metadata 资源和外部移交保留在 Flutter 例外投影，避免迁移后重启丢失。
        await _save(forceCanonical: true);
        await migrationBackup.commit();
        _canonicalPersistenceReady = true;
        reconciledRustQueue = true;
      } on Object {
        migrationFailed = true;
        try {
          await migrationBackup.restore();
          backend.resetDeletionAcknowledgements();
          final restored = await _store.loadSnapshot();
          _tasks
            ..clear()
            ..addAll(restored.tasks);
          _deletedTaskIds
            ..clear()
            ..addAll(restored.deletedTaskIds);
        } on Object {
          // 恢复失败时保留内存中的任务，不覆盖磁盘上的原始文件；下次启动仍会看到 pending marker。
        }
        recoveredInterruptedTask = false;
      }
    }
    if (!migrationFailed && !reconciledRustQueue && recoveredInterruptedTask) {
      await _save();
    }
    // 作者: long
    // 旧版 Rust 曾将默认 MP4 请求降级为 TS 并标为完成；重启后改为待收尾，用户继续即可封装现有文件。
    var recoveredHls = false;
    for (var index = 0; index < _tasks.length; index++) {
      final task = _tasks[index];
      if (task.protocol == 'm3u8' &&
          !task.hlsKeepTransportStream &&
          (task.hlsPendingFinalize ||
              (task.state == DownloadState.finished &&
                  p.extension(task.fileName).toLowerCase() == '.ts'))) {
        _heldHlsFinalizations.add(task.id);
        if (task.hlsPendingFinalize && task.state == DownloadState.failed) {
          continue;
        }
        _tasks[index] = task.copyWith(
          hlsPendingFinalize: true,
          state: DownloadState.paused,
          clearFinishedAt: true,
          currentSpeedBytesPerSecond: 0,
          error: '媒体待完成转封装，点击继续。',
        );
        recoveredHls = true;
      }
    }
    if (recoveredHls) await _save();
    _emit();
  }

  Future<DownloadTask> add({
    required String source,
    required String outputFolder,
    String? fileName,
    String? torrentName,
    List<TorrentFileEntry> torrentFiles = const [],
    List<int>? selectedTorrentFileIndexes,
    String? expectedSha256,
    String? credentialRef,
    int? hlsVariantIndex,
    String? hlsAudioLanguage,
    bool hlsKeepTransportStream = false,
    DateTime? scheduledAt,
  }) async {
    if (_restoringBackup) throw StateError('备份正在恢复，请稍候再新建任务');
    if (scheduledAt != null && !scheduledAt.isAfter(DateTime.now())) {
      throw const FormatException('预约时间必须晚于当前时间');
    }
    final task = DownloadTask.create(
      source: source,
      outputFolder: outputFolder,
      fileName: fileName,
      torrentName: torrentName,
      torrentFiles: torrentFiles,
      selectedTorrentFileIndexes: selectedTorrentFileIndexes,
      expectedSha256: expectedSha256,
      credentialRef: credentialRef,
      hlsVariantIndex: hlsVariantIndex,
      hlsAudioLanguage: hlsAudioLanguage,
      hlsKeepTransportStream: hlsKeepTransportStream,
      scheduledAt: scheduledAt,
    );
    // 作者: long。先持久化再发布到可执行列表，保存失败不能留下可被后续快照复活的新任务。
    _saveQueue = _saveQueue.catchError((_) {}).then((_) async {
      try {
        await _persistTasks([task, ..._tasks]);
        _tasks.insert(0, task);
      } catch (_) {
        _deletedTaskIds[task.id] = DateTime.now()
            .toUtc()
            .millisecondsSinceEpoch;
        try {
          _rustBackend?.remove(task.id);
        } on Object {
          /* 删除标记会在下次保存时补写。 */
        }
        rethrow;
      }
    });
    await _saveQueue;
    _emit();
    return task;
  }

  Future<void> remove(String id) async {
    _requireIdleRestore();
    _executionGenerations[id] = (_executionGenerations[id] ?? 0) + 1;
    _heldHlsFinalizations.add(id);
    _hlsFinalizer.cancel(id);
    _runner.cancel(id);
    _runner.discardTorrent(id);
    // 作者: long
    // 先在内存记录删除时间；canonical 保存会把它写入 Rust deleted_task_ids，
    // 即使 native 队列被运行句柄占用，下一次启动也不会把同一个 ID 重新导入。
    _deletedTaskIds[id] = DateTime.now().toUtc().millisecondsSinceEpoch;
    // 作者: long
    // 删除时同步清掉 native 任务；tombstone 负责处理迟到的进度写回，避免已删除任务复活或继续占用队列。
    try {
      _rustBackend?.remove(id);
    } on Object {
      // Dart-only 任务尚未同步到 Rust 队列时，native 删除失败不应阻止本地删除。
    }
    _pendingStarts.remove(id);
    _tasks.removeWhere((task) => task.id == id);
    await _save();
    _emit();
  }

  Future<void> operateMany(List<String> ids, String action) async {
    _requireIdleRestore();
    final wanted = ids.toSet();
    final selected = _tasks.where((task) => wanted.contains(task.id)).toList();
    final now = DateTime.now().toUtc();
    if (action == 'pause' || action == 'remove') {
      // 作者: long。存储损坏也不能阻止系统超时/用户暂停取消真实传输；先使内存调度与迟到回调失效，再触碰磁盘。
      for (final task in selected) {
        if (action == 'pause' &&
            task.state != DownloadState.running &&
            task.state != DownloadState.queued) {
          continue;
        }
        _executionGenerations[task.id] =
            (_executionGenerations[task.id] ?? 0) + 1;
        _heldHlsFinalizations.add(task.id);
        _hlsFinalizer.cancel(task.id);
        _runner.cancel(task.id);
        _pendingStarts.remove(task.id);
        if (task.state == DownloadState.running ||
            task.state == DownloadState.queued) {
          _replace(
            task.id,
            (current) => current.copyWith(
              state: DownloadState.paused,
              pausedAt: now,
              currentSpeedBytesPerSecond: 0,
            ),
          );
        }
      }
      _emit();
    }
    final backend = _rustBackend;
    if (backend != null) {
      final nativeIds = selected
          .where(backend.supportsTask)
          .map((task) => task.id)
          .toList();
      if (action == 'remove') {
        backend.synchronizeDeletions(nativeIds);
      } else if (nativeIds.isNotEmpty) {
        _applyRustTasks(backend.operateMany(nativeIds, action));
      }
    }
    for (final previous in selected) {
      final id = previous.id;
      if (action == 'resume' || action == 'retry') {
        _heldHlsFinalizations.remove(id);
      }
      if (action == 'remove' ||
          (action == 'pause' &&
              (previous.state == DownloadState.running ||
                  previous.state == DownloadState.queued))) {
        if (action == 'remove') {
          _runner.discardTorrent(id);
          _deletedTaskIds[id] = now.millisecondsSinceEpoch;
          _tasks.removeWhere((task) => task.id == id);
          continue;
        }
      }
      if (backend?.supportsTask(previous) == true) continue;
      _replace(id, (task) {
        if (action == 'pause' &&
            (task.state == DownloadState.queued ||
                task.state == DownloadState.running)) {
          return task.copyWith(
            state: DownloadState.paused,
            pausedAt: now,
            currentSpeedBytesPerSecond: 0,
          );
        }
        if ((action == 'resume' && task.state == DownloadState.paused) ||
            (action == 'retry' && task.state == DownloadState.failed)) {
          return task.copyWith(
            state: DownloadState.queued,
            clearScheduledAt: true,
            clearError: true,
            clearFinishedAt: true,
          );
        }
        if (['high', 'normal', 'low'].contains(action)) {
          return task.copyWith(
            queuePriority: action == 'high'
                ? 1
                : action == 'low'
                ? -1
                : 0,
          );
        }
        if (action == 'first' || action == 'last') {
          final orders =
              _tasks
                  .map(
                    (task) => task.queueOrder == 0
                        ? task.createdAt.millisecondsSinceEpoch
                        : task.queueOrder,
                  )
                  .toList()
                ..sort();
          return task.copyWith(
            queueOrder: action == 'first' ? orders.first - 1 : orders.last + 1,
          );
        }
        return task;
      });
    }
    await _save();
    _emit();
  }

  Future<void> editTask(
    DownloadTask snapshot, {
    required String source,
    required String fileName,
    required String outputFolder,
    DateTime? scheduledAt,
  }) async {
    _requireIdleRestore();
    final backend = _rustBackend;
    if (backend == null || !backend.supportsTask(snapshot)) {
      throw StateError('此任务需要更新下载引擎后编辑');
    }
    if (_activeTaskIds.contains(snapshot.id) ||
        _pendingStarts.containsKey(snapshot.id)) {
      throw StateError('下载仍在停止，请稍后保存');
    }
    // 作者: long。等待已有保存完成，再由核心核对 revision 和执行锁，成功后只接纳 canonical 结果。
    await _saveQueue;
    final native = await backend.editTask({
      'id': snapshot.id,
      'revision': snapshot.revision,
      'source': source,
      'fileName': fileName,
      'outputDir': outputFolder,
      'scheduledAtMs': scheduledAt?.millisecondsSinceEpoch,
    });
    final task = native.toDownloadTask();
    if (task == null) throw StateError('编辑结果无效');
    _replace(task.id, (_) => task);
    _emit();
  }

  Future<void> pause(String id) async {
    _requireIdleRestore();
    _executionGenerations[id] = (_executionGenerations[id] ?? 0) + 1;
    _heldHlsFinalizations.add(id);
    _hlsFinalizer.cancel(id);
    _runner.cancel(id);
    try {
      _rustBackend?.pause(id);
    } on Object {
      // 任务仍由 Dart/原生适配器执行，或尚未进入 Rust 队列时忽略 native 侧未找到错误。
    }
    final now = DateTime.now().toUtc();
    _replace(
      id,
      (task) => task.copyWith(
        state: DownloadState.paused,
        pausedAt: now,
        currentSpeedBytesPerSecond: 0,
        clearError: true,
      ),
    );
    await _save();
    _emit();
  }

  Future<void> resetForRedownload(String id) async {
    _requireIdleRestore();
    _executionGenerations[id] = (_executionGenerations[id] ?? 0) + 1;
    _heldHlsFinalizations.add(id);
    _hlsFinalizer.cancel(id);
    _runner.cancel(id);
    _runner.discardTorrent(id);
    try {
      _rustBackend?.reset(id);
    } on Object {
      // 旧任务可能只存在于 Flutter 队列；本地重置仍需继续完成。
    }
    _pendingStarts.remove(id);
    _replace(
      id,
      (task) => task.copyWith(
        state: DownloadState.queued,
        downloadedBytes: 0,
        clearScheduledAt: true,
        clearTotalBytes: true,
        clearError: true,
        clearStartedAt: true,
        clearPausedAt: true,
        clearFinishedAt: true,
        clearHandoffBackend: true,
        clearHandedOffAt: true,
        currentSpeedBytesPerSecond: 0,
        hlsPendingFinalize: false,
        restartPending: true,
        clearCompletedOutputPath: true,
      ),
    );
    await _save();
    _emit();
  }

  Future<void> start(
    String id, {
    bool manual = true,
    int concurrency = defaultQueueConcurrency,
    int maxRetries = defaultRetryAttempts,
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    TorrentMetadataSelector? onTorrentMetadata,
  }) async {
    if (_restoringBackup) {
      if (manual) throw StateError('备份正在恢复，请稍候再开始任务');
      return;
    }
    if (!_totalLimitConfigured) configureTotalLimit(speedLimitKbps);
    if (_activeTaskIds.contains(id)) {
      if (!manual) return;
      final task = _maybeTaskById(id);
      if (task != null && task.canRun) {
        _pendingStarts[id] = _StartRequest(
          manual: manual,
          concurrency: concurrency,
          maxRetries: maxRetries,
          speedLimitKbps: speedLimitKbps,
          threadCount: threadCount,
          onTorrentMetadata: onTorrentMetadata,
        );
      }
      return;
    }
    var task = _maybeTaskById(id);
    if (task == null ||
        !task.canRun ||
        (!manual &&
            (task.state != DownloadState.queued || !task.readyToStart))) {
      return;
    }
    if (manual &&
        task.scheduledAt != null &&
        _rustBackend?.supportsTask(task) != true) {
      // 作者: long。用户手动继续覆盖旧预约；普通队列扫描仍只能领取到期的 queued 任务。
      task = task.copyWith(clearScheduledAt: true);
      final updated = task;
      _replace(id, (_) => updated);
      await _save();
    }
    _activeTaskIds.add(id);
    try {
      await _startActiveTask(
        id,
        manual: manual,
        concurrency: concurrency,
        maxRetries: maxRetries,
        speedLimitKbps: speedLimitKbps,
        threadCount: threadCount,
        onTorrentMetadata: onTorrentMetadata,
      );
    } finally {
      _activeTaskIds.remove(id);
      final pending = _pendingStarts.remove(id);
      final latest = _maybeTaskById(id);
      if (pending != null && latest != null && latest.canRun) {
        // 作者: long
        // 用户暂停后马上点继续时，上一轮下载 Future 可能还没释放 active 标记；这里在旧任务真正收尾后补启动，避免“点了继续但没反应”。
        await start(
          id,
          manual: pending.manual,
          concurrency: pending.concurrency,
          maxRetries: pending.maxRetries,
          speedLimitKbps: pending.speedLimitKbps,
          threadCount: pending.threadCount,
          onTorrentMetadata: pending.onTorrentMetadata,
        );
      }
    }
  }

  Future<void> _startActiveTask(
    String id, {
    required bool manual,
    required int concurrency,
    required int maxRetries,
    required int speedLimitKbps,
    required int threadCount,
    TorrentMetadataSelector? onTorrentMetadata,
  }) async {
    final generation = (_executionGenerations[id] ?? 0) + 1;
    _executionGenerations[id] = generation;
    bool stillActive() =>
        _executionGenerations[id] == generation && _maybeTaskById(id) != null;
    final task = _taskById(id);
    _heldHlsFinalizations.remove(id);
    if (!manual && !task.readyToStart) return;
    if (task.hlsPendingFinalize) {
      await _finalizeHls(id);
      return;
    }
    final runtime = await _resolveRuntimeTask(task, stillActive);
    if (runtime == null || !stillActive()) return;
    final runtimeTask = runtime.task;
    final support = supportStatus(task.protocol);
    if (!support.executable || !task.isBuiltInMobile) {
      _replace(
        id,
        (current) =>
            current.copyWith(state: DownloadState.failed, error: support.note),
      );
      await _save();
      _emit();
      return;
    }

    // 作者: long
    // 密码凭据只在本次 FFI 运行参数中注入 Rust；SFTP 私钥没有 Rust 内存协议，继续走
    // Dart 适配器。两条路径都只把 credentialRef 写入任务 JSON，不把秘密落盘。
    final rustCredential = await _loadPasswordCredentialForRust(task);
    if (!stillActive()) return;
    if (_rustBackend?.supportsTask(task) == true &&
        (task.credentialRef?.trim().isNotEmpty != true ||
            rustCredential != null)) {
      await _startActiveTaskWithRust(
        task,
        respectSchedule: !manual,
        concurrency: concurrency,
        maxRetries: maxRetries,
        speedLimitKbps: speedLimitKbps,
        threadCount: threadCount,
        runtimeCredential: rustCredential,
        stillActive: stillActive,
      );
      return;
    }

    // 作者: long。重下意图传给下载器，不能在取得输出归属锁之前删除同名文件或缓存。

    final totalAttempts = maxRetries.clamp(0, 10).toInt() + 1;
    final effectiveThreadCount = threadCount.clamp(1, 32).toInt();
    for (var attempt = 0; attempt < totalAttempts; attempt += 1) {
      if (!stillActive()) {
        return;
      }

      final now = DateTime.now().toUtc();
      _replace(
        id,
        (current) => current.copyWith(
          state: DownloadState.running,
          clearScheduledAt: true,
          clearError: true,
          startedAt: _startedAtForRun(current, now),
          clearPausedAt: true,
          clearFinishedAt: true,
          clearHandoffBackend: true,
          clearHandedOffAt: true,
          currentSpeedBytesPerSecond: 0,
        ),
      );
      await _save();
      _emit();

      try {
        final activeTask = _taskById(id).copyWith(
          source: runtimeTask.source,
          outputIdentitySource: _taskById(id).source,
        );
        final finished = await _runner.download(
          activeTask,
          speedLimitKbps: ((activeTask.speedLimitMbps ?? 0) * 1024).round(),
          threadCount: effectiveThreadCount,
          sftpCredential: runtime.sftpCredential,
          onTorrentMetadata: onTorrentMetadata,
          onProgress: (progress) async {
            if (!stillActive()) return;
            final before = _maybeTaskById(progress.id);
            _replace(progress.id, (current) {
              // 作者: long
              // 暂停已先写入队列，旧下载 Future 可能仍送达最后一次进度；保留用户的暂停状态，避免它被迟到回调改回 downloading。
              if (current.state == DownloadState.paused) return current;
              // 作者: long
              // 凭据只允许在本次下载请求中存在；进度对象可能被最终持久化，必须恢复原始 URL 和引用名。
              return progress.copyWith(
                source: current.source,
                credentialRef: current.credentialRef,
                revision: current.revision,
                updatedAt: current.copyWith().updatedAt,
              );
            });
            final updated = _maybeTaskById(progress.id);
            final saving = _save();
            if (before != null &&
                updated != null &&
                _rowOnly(before, updated)) {
              _emitProgress([updated]);
            } else {
              _emit();
            }
            await saving;
          },
        );
        final latestAfterDownload = _maybeTaskById(id);
        if (!stillActive() ||
            latestAfterDownload == null ||
            latestAfterDownload.state == DownloadState.paused) {
          // 作者: long
          // 某些协议在取消信号与最终落盘同时发生时仍可能返回完成；用户已经选择暂停时不允许旧 Future 覆盖该状态。
          return;
        }
        var completed = finished.copyWith(
          source: task.source,
          restartPending: false,
          revision: latestAfterDownload.revision,
          updatedAt: latestAfterDownload.copyWith().updatedAt,
          finishedAt:
              finished.state == DownloadState.finished ||
                  finished.state == DownloadState.failed
              ? DateTime.now().toUtc()
              : null,
          clearFinishedAt:
              finished.state != DownloadState.finished &&
              finished.state != DownloadState.failed,
          clearPausedAt: true,
          currentSpeedBytesPerSecond: 0,
        );
        // 作者: long
        // SHA-256 校验与桌面端语义一致：下载成功后核对产物哈希，不匹配按失败处理；
        // torrent 任务是目录/多文件产物，哈希校验不适用，直接跳过。
        // 未配置 SHA-256 的任务必须走同步路径完成状态落库，不引入额外 await，
        // 否则会改变既有“完成即可见”的时序约定。
        final needsSha256Verification =
            completed.state == DownloadState.finished &&
            normalizeSha256Text(completed.expectedSha256) != null;
        if (needsSha256Verification) {
          final mismatch = await _verifyExpectedSha256(
            completed,
            stillActive: stillActive,
          );
          if (mismatch != null) {
            completed = completed.copyWith(
              state: DownloadState.failed,
              error: mismatch,
              finishedAt: DateTime.now().toUtc(),
            );
          }
        }
        // 作者: long。校验跨越异步读取，暂停/重置后的旧结果必须按执行代次丢弃，不能覆盖用户的新状态。
        if (!stillActive() ||
            _maybeTaskById(id)?.state == DownloadState.paused) {
          return;
        }
        _replace(
          id,
          (current) => completed.copyWith(
            revision: current.revision,
            updatedAt: current.copyWith().updatedAt,
          ),
        );
        await _save();
        _emit();
        return;
      } on DownloadCancelled {
        if (!stillActive()) return;
        final latest = _maybeTaskById(id);
        if (latest == null) {
          return;
        }
        _replace(
          id,
          (_) => latest.copyWith(
            state: DownloadState.paused,
            pausedAt: DateTime.now().toUtc(),
            currentSpeedBytesPerSecond: 0,
            clearError: true,
          ),
        );
        await _save();
        _emit();
        return;
      } on Object catch (error) {
        if (!stillActive()) return;
        final latest = _maybeTaskById(id);
        if (latest == null) {
          return;
        }
        if (latest.state == DownloadState.paused) {
          return;
        }
        final failure = describeDownloadFailure(
          error,
          source: latest.source,
          protocol: latest.protocol,
        );
        if (failure.retryable && attempt + 1 < totalAttempts) {
          _replace(
            id,
            (_) => latest.copyWith(
              state: DownloadState.running,
              error: '${failure.message} 正在自动重试。',
              clearPausedAt: true,
              clearFinishedAt: true,
              currentSpeedBytesPerSecond: 0,
            ),
          );
          await _save();
          _emit();
          continue;
        }
        _replace(
          id,
          (_) => latest.copyWith(
            state: DownloadState.failed,
            error: failure.message,
            finishedAt: DateTime.now().toUtc(),
            clearPausedAt: true,
            currentSpeedBytesPerSecond: 0,
          ),
        );
        break;
      }
    }

    await _save();
    _emit();
  }

  Future<_ResolvedRuntimeTask?> _resolveRuntimeTask(
    DownloadTask task,
    bool Function() stillActive,
  ) async {
    final reference = task.credentialRef?.trim();
    if (reference == null || reference.isEmpty) {
      return _ResolvedRuntimeTask(task: task);
    }

    try {
      final credential = await _credentialVault.getCredential(reference);
      if (credential == null) {
        throw const FormatException('凭据引用不存在或无法解密');
      }
      if (credential.usesPrivateKey && task.protocol != 'sftp') {
        throw const FormatException('SFTP 私钥凭据只能用于 SFTP 任务');
      }
      final runtimeSource = credential.usesPrivateKey
          ? sourceWithMobileUsername(task.source, credential.username)
          : sourceWithMobileCredential(task.source, credential);
      // 作者: long
      // 返回值只供当前 Future 使用；保留 credentialRef 让进度/完成快照继续指向安全存储，密码不会进入任务 JSON。
      return _ResolvedRuntimeTask(
        task: task.copyWith(source: runtimeSource),
        sftpCredential: credential.usesPrivateKey ? credential : null,
      );
    } on Object {
      if (!stillActive()) return null;
      _replace(
        task.id,
        (current) => current.copyWith(
          state: DownloadState.failed,
          error: '移动端凭据不可用，请检查安全存储中的凭据引用。',
          finishedAt: DateTime.now().toUtc(),
          currentSpeedBytesPerSecond: 0,
        ),
      );
      await _save();
      _emit();
      return null;
    }
  }

  Future<MobileCredential?> _loadPasswordCredentialForRust(
    DownloadTask task,
  ) async {
    final reference = task.credentialRef?.trim();
    if (reference == null || reference.isEmpty) return null;
    final MobileCredential? credential;
    try {
      credential = await _credentialVault.getCredential(reference);
    } on Object {
      return null;
    }
    if (credential == null || credential.usesPrivateKey) return null;
    return credential;
  }

  Future<void> _startActiveTaskWithRust(
    DownloadTask task, {
    required bool respectSchedule,
    required int concurrency,
    required bool Function() stillActive,
    required int maxRetries,
    required int speedLimitKbps,
    required int threadCount,
    MobileCredential? runtimeCredential,
  }) async {
    final backend = _rustBackend!;
    try {
      // 作者: long
      // 单任务入口允许 queued/paused/failed 继续执行；先确保 Flutter 任务已映射到
      // Rust 队列，避免直接启动一个不存在的 native ID。
      final native = backend.list().where((item) => item.id == task.id);
      if (native.isEmpty) {
        backend.enqueue(task);
      }
      final result = await backend.runTask(
        task.id,
        respectSchedule: respectSchedule,
        concurrency: concurrency,
        threadCount: threadCount,
        retryAttempts: maxRetries,
        speedLimitKbps: speedLimitKbps,
        runtimeCredential: runtimeCredential == null
            ? null
            : {
                'username': runtimeCredential.username,
                'password': runtimeCredential.password,
              },
        onProgress: (nativeTasks) async {
          if (!stillActive()) return;
          final rows = _applyRustTasks(nativeTasks);
          _emitProgress(rows);
          await _finalizePendingHls(nativeTasks, waitForCompletion: false);
          // 作者: long。原生进度已经持久化，轮询只读；重复回写会阻塞界面并覆盖并发状态。
        },
      );
      if (!stillActive()) return;
      final finalTasks = backend.list();
      _applyRustTasks(finalTasks);
      await _finalizePendingHls(finalTasks);
      if (result.failed) {
        _replace(
          task.id,
          (current) => current.state == DownloadState.failed
              ? current
              : current.copyWith(
                  state: DownloadState.failed,
                  error: result.error ?? 'Rust 下载失败',
                  finishedAt: DateTime.now().toUtc(),
                  currentSpeedBytesPerSecond: 0,
                ),
        );
      }
      await _save();
      _emit();
    } on Object catch (error) {
      // 这是显式注入 Rust 后端的路径；句柄启动失败时将错误写回任务，避免静默停在 queued。
      if (!stillActive()) return;
      _replace(
        task.id,
        (current) => current.copyWith(
          state: DownloadState.failed,
          error: 'Rust 队列启动失败：$error',
          finishedAt: DateTime.now().toUtc(),
          currentSpeedBytesPerSecond: 0,
        ),
      );
      await _save();
      _emit();
    }
  }

  Future<MobileQueueRunReport> runQueued({
    int concurrency = defaultQueueConcurrency,
    int maxRetries = defaultRetryAttempts,
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    TorrentMetadataSelector? onTorrentMetadata,
  }) {
    if (_restoringBackup) return Future.error(StateError('备份正在恢复，请稍候再开始队列'));
    if (!_totalLimitConfigured) configureTotalLimit(speedLimitKbps);
    final request = _QueueRunRequest(
      concurrency: concurrency,
      maxRetries: maxRetries,
      speedLimitKbps: speedLimitKbps,
      threadCount: threadCount,
      onTorrentMetadata: onTorrentMetadata,
    );
    final activeRun = _queueRun;
    if (activeRun != null) {
      _pendingQueueRun = request;
      return activeRun;
    }

    return _startQueueRun(request);
  }

  Future<MobileQueueRunReport> _startQueueRun(_QueueRunRequest request) {
    late final Future<MobileQueueRunReport> queueRun;
    queueRun =
        _runQueuedInternal(
          concurrency: request.concurrency,
          maxRetries: request.maxRetries,
          speedLimitKbps: request.speedLimitKbps,
          threadCount: request.threadCount,
          onTorrentMetadata: request.onTorrentMetadata,
        ).whenComplete(() {
          if (identical(_queueRun, queueRun)) {
            _queueRun = null;
          }
          final pending = _pendingQueueRun;
          if (pending != null) {
            _pendingQueueRun = null;
            if (_tasks.any((task) => task.state == DownloadState.queued)) {
              unawaited(_startQueueRun(pending));
            }
          }
        });
    _queueRun = queueRun;
    return queueRun;
  }

  Future<MobileQueueRunReport> _runQueuedInternal({
    required int concurrency,
    required int maxRetries,
    required int speedLimitKbps,
    required int threadCount,
    TorrentMetadataSelector? onTorrentMetadata,
  }) async {
    final rustReport = await _runQueuedWithRust(
      concurrency: concurrency,
      maxRetries: maxRetries,
      speedLimitKbps: speedLimitKbps,
      threadCount: threadCount,
    );
    final workerCount = concurrency.clamp(1, 30).toInt();
    final seen = <String>{};
    var started = rustReport?.started ?? 0;
    var finished = rustReport?.finished ?? 0;
    var failed = rustReport?.failed ?? 0;
    var totalQueued = rustReport?.totalQueued ?? 0;

    Future<void> worker() async {
      while (true) {
        final id = _nextQueuedTaskId();
        if (id == null) return;

        seen.add(id);
        started += 1;
        await start(
          id,
          manual: false,
          concurrency: concurrency,
          maxRetries: maxRetries,
          speedLimitKbps: speedLimitKbps,
          threadCount: threadCount,
          onTorrentMetadata: onTorrentMetadata,
        );
        final after = _maybeTaskById(id);
        if (after?.state == DownloadState.finished) {
          finished += 1;
        } else if (after?.state == DownloadState.failed) {
          failed += 1;
        }
      }
    }

    await Future.wait(List.generate(workerCount, (_) => worker()));
    return MobileQueueRunReport(
      totalQueued: totalQueued + seen.length,
      started: started,
      finished: finished,
      failed: failed,
    );
  }

  Future<MobileQueueRunReport?> _runQueuedWithRust({
    required int concurrency,
    required int maxRetries,
    required int speedLimitKbps,
    required int threadCount,
  }) async {
    final backend = _rustBackend;
    if (backend == null) return null;

    try {
      // 作者: long
      // 先把 Rust 中已有的同 ID 终态同步到 Flutter，再决定本轮 queued 集合；
      // 这样应用重启或上次运行完成后不会把同一任务重复下载或永久显示为 queued。
      _applyRustTasks(backend.list());
      await _save();
      _emit();
    } on Object {
      return null;
    }
    final runtimeCredentials = <String, Map<String, String>>{};
    final queued = <DownloadTask>[];
    for (final task in _tasks.where(
      (task) => task.state == DownloadState.queued,
    )) {
      if (!backend.supportsTask(task) || task.hlsPendingFinalize) continue;
      final reference = task.credentialRef?.trim();
      if (reference != null && reference.isNotEmpty) {
        final credential = await _loadPasswordCredentialForRust(task);
        if (credential == null) continue;
        runtimeCredentials[task.id] = {
          'username': credential.username,
          'password': credential.password,
        };
      }
      queued.add(task);
    }
    if (queued.isEmpty) {
      return null;
    }

    // 作者: long
    // 只有 Rust 句柄尚未启动时允许初始化失败回退；启动后不能再让 Dart 复制执行同一批任务。
    try {
      backend.ensureTasks(queued);
    } on Object {
      return null;
    }

    late final RustQueueRunResult result;
    try {
      result = await backend.runQueued(
        taskIds: queued.map((task) => task.id).toList(),
        concurrency: concurrency,
        threadCount: threadCount,
        retryAttempts: maxRetries,
        speedLimitKbps: speedLimitKbps,
        runtimeCredentials: runtimeCredentials,
        onProgress: (nativeTasks) async {
          final rows = _applyRustTasks(nativeTasks);
          _emitProgress(rows);
          await _finalizePendingHls(nativeTasks, waitForCompletion: false);
        },
      );
    } on Object catch (error) {
      final message = 'Rust 队列运行失败：$error';
      for (final queuedTask in queued) {
        _replace(
          queuedTask.id,
          (task) => task.copyWith(
            state: DownloadState.failed,
            error: message,
            finishedAt: DateTime.now().toUtc(),
            currentSpeedBytesPerSecond: 0,
          ),
        );
      }
      await _save();
      _emit();
      return MobileQueueRunReport(
        totalQueued: queued.length,
        started: 0,
        finished: 0,
        failed: queued.length,
      );
    }
    final finalTasks = backend.list();
    _applyRustTasks(finalTasks);
    await _finalizePendingHls(finalTasks);
    if (result.failed) {
      final message = result.error?.trim().isNotEmpty == true
          ? result.error!.trim()
          : 'Rust 队列执行失败';
      for (final queuedTask in queued) {
        final current = _maybeTaskById(queuedTask.id);
        if (current == null ||
            (current.state != DownloadState.queued &&
                current.state != DownloadState.running)) {
          continue;
        }
        // 作者: long
        // native 句柄失败后不能回退 Dart 重复执行；把尚未进入终态的任务标为失败，
        // 让用户在列表中看到真实原因并可手动重试。
        _replace(
          queuedTask.id,
          (task) => task.copyWith(
            state: DownloadState.failed,
            error: message,
            finishedAt: DateTime.now().toUtc(),
            currentSpeedBytesPerSecond: 0,
          ),
        );
      }
    }
    await _save();
    _emit();

    final report = result.report;
    return MobileQueueRunReport(
      totalQueued: (report?['total_queued'] as num?)?.toInt() ?? queued.length,
      started: (report?['started'] as num?)?.toInt() ?? 0,
      finished: queued
          .where(
            (task) => _maybeTaskById(task.id)?.state == DownloadState.finished,
          )
          .length,
      failed: queued
          .where(
            (task) => _maybeTaskById(task.id)?.state == DownloadState.failed,
          )
          .length,
    );
  }

  Future<void> _finalizePendingHls(
    List<FluxDownCoreTask> nativeTasks, {
    bool waitForCompletion = true,
  }) async {
    final work = <Future<void>>[..._hlsFinalizations.values];
    for (final native in nativeTasks) {
      final task = _maybeTaskById(native.id);
      if (native.hlsPendingFinalize &&
          task?.hlsPendingFinalize == true &&
          task!.state == DownloadState.paused &&
          !_heldHlsFinalizations.contains(task.id)) {
        work.add(_finalizeHls(task.id));
      }
    }
    if (waitForCompletion) {
      await Future.wait(work);
    } else {
      // 作者: long
      // 转封装和最终哈希独立推进，不能阻塞其他下载任务的轮询；运行句柄收尾时再等待全部收尾结果。
      for (final future in work) {
        unawaited(
          future.then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {},
          ),
        );
      }
    }
  }

  Future<void> _finalizeHls(String id) async {
    final existing = _hlsFinalizations[id];
    if (existing != null) return existing;
    final owned = _activeTaskIds.add(id);
    final future = _finishHls(id);
    _hlsFinalizations[id] = future;
    try {
      await future;
    } finally {
      _hlsFinalizations.remove(id);
      if (owned) {
        _activeTaskIds.remove(id);
        final pending = _pendingStarts.remove(id);
        if (pending != null && _maybeTaskById(id)?.canRun == true) {
          await start(
            id,
            concurrency: pending.concurrency,
            maxRetries: pending.maxRetries,
            speedLimitKbps: pending.speedLimitKbps,
            threadCount: pending.threadCount,
            onTorrentMetadata: pending.onTorrentMetadata,
          );
        }
      }
    }
  }

  Future<void> _finishHls(String id) async {
    final original = _taskById(id);
    _replace(
      id,
      (task) => task.copyWith(
        state: DownloadState.running,
        clearFinishedAt: true,
        clearPausedAt: true,
        clearError: true,
        currentSpeedBytesPerSecond: 0,
      ),
    );
    await _save();
    _emit();
    bool stillActive() =>
        _maybeTaskById(id)?.state == DownloadState.running &&
        _maybeTaskById(id)?.hlsPendingFinalize == true &&
        !_heldHlsFinalizations.contains(id);
    try {
      final completed = await _hlsFinalizer.finish(
        original,
        verify: _verifyExpectedSha256,
        stillActive: stillActive,
      );
      if (stillActive()) {
        _replace(
          id,
          (current) => completed.copyWith(
            revision: current.revision,
            updatedAt: current.copyWith().updatedAt,
          ),
        );
      }
    } on DownloadCancelled {
      // 作者: long
      // 暂停/删除/重置已经保存了用户状态；原生回调迟到时只丢弃临时文件，不覆盖新状态。
    } on Object catch (error) {
      if (stillActive()) {
        _replace(
          id,
          (task) => task.copyWith(
            state: DownloadState.failed,
            error: 'HLS 收尾失败：$error',
            finishedAt: DateTime.now().toUtc(),
            currentSpeedBytesPerSecond: 0,
          ),
        );
      }
    }
    await _save();
    _emit();
    final persisted = _maybeTaskById(id);
    if (persisted?.state == DownloadState.finished &&
        !persisted!.hlsPendingFinalize &&
        original.fileName != persisted.fileName &&
        p.extension(original.fileName).toLowerCase() == '.ts') {
      // 作者: long
      // 先持久化 MP4 完成状态再清理中间 TS；失败或暂停保留源文件以便重试，清理失败不回滚成功产物。
      try {
        await File(p.join(original.outputFolder, original.fileName)).delete();
      } on FileSystemException {
        /* 保留可用 MP4。 */
      }
    }
  }

  // 作者: long。名称、协议和排队字段会影响整页筛选/调度；只有运行中不改变列表结构的更新可以只通知任务行。
  bool _rowOnly(DownloadTask a, DownloadTask b) =>
      a.state == DownloadState.running &&
      b.state == a.state &&
      a.protocol == b.protocol &&
      a.fileName == b.fileName &&
      a.source == b.source &&
      a.torrentName == b.torrentName &&
      a.queuePriority == b.queuePriority &&
      a.queueOrder == b.queueOrder &&
      a.createdAt == b.createdAt &&
      a.scheduledAt == b.scheduledAt &&
      a.hlsPendingFinalize == b.hlsPendingFinalize;

  void _emitProgress(List<DownloadTask>? rows) {
    if (rows == null || onRowProgress == null) {
      _emit();
    } else if (rows.isNotEmpty) {
      onRowProgress!(rows);
    }
  }

  List<DownloadTask>? _applyRustTasks(List<FluxDownCoreTask> nativeTasks) {
    final removed = _rustBackend?.takeRemovedTaskIds() ?? const <String>{};
    var structural = removed.isNotEmpty;
    final changed = <DownloadTask>[];
    if (removed.isNotEmpty) {
      // 作者: long。外部 CLI/执行器删除必须显式消费，增量中缺席的未变化任务不能被当作删除。
      for (final id in removed) {
        _deletedTaskIds[id] = DateTime.now().toUtc().millisecondsSinceEpoch;
        _executionGenerations[id] = (_executionGenerations[id] ?? 0) + 1;
        _heldHlsFinalizations.add(id);
        _hlsFinalizer.cancel(id);
        _runner.cancel(id);
        _pendingStarts.remove(id);
      }
      _tasks.removeWhere((task) => removed.contains(task.id));
    }
    final byId = {for (final task in nativeTasks) task.id: task};
    for (var index = 0; index < _tasks.length; index += 1) {
      final current = _tasks[index];
      if (_hlsFinalizations.containsKey(current.id)) continue;
      final native = byId[current.id];
      if (native == null) continue;
      final candidate = native.toDownloadTask();
      if (candidate == null || !_nativeTaskWins(current, candidate)) {
        continue;
      }
      _tasks[index] = candidate;
      if (!_rowOnly(current, candidate)) structural = true;
      changed.add(candidate);
    }
    final knownIds = _tasks.map((task) => task.id).toSet();
    for (final native in nativeTasks) {
      if (knownIds.contains(native.id) ||
          _deletedTaskIds.containsKey(native.id)) {
        continue;
      }
      final candidate = native.toDownloadTask();
      if (candidate != null) {
        _tasks.add(candidate);
        structural = true;
      }
    }
    return structural ? null : changed;
  }

  List<DownloadTask> _mergeRustTasks(
    List<FluxDownCoreTask> nativeTasks, {
    Set<String> interruptedTaskIds = const <String>{},
  }) {
    final merged = <String, DownloadTask>{
      for (final task in _tasks) task.id: task,
    };
    for (final native in nativeTasks) {
      final candidate = native.toDownloadTask();
      if (candidate == null || _deletedTaskIds.containsKey(candidate.id)) {
        continue;
      }
      final current = merged[candidate.id];
      if (current == null ||
          _nativeTaskWins(
            current,
            candidate,
            localWasInterrupted: interruptedTaskIds.contains(candidate.id),
          )) {
        merged[candidate.id] = candidate;
      }
    }
    return merged.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  bool _nativeTaskWins(
    DownloadTask local,
    DownloadTask native, {
    bool localWasInterrupted = false,
  }) {
    if (local.state == DownloadState.handedOff) {
      return false;
    }
    if (native.revision != local.revision) {
      return native.revision > local.revision;
    }
    if (localWasInterrupted && native.state == DownloadState.finished) {
      return true;
    }
    if (native.updatedAt.isAfter(local.updatedAt)) {
      return true;
    }
    if (local.updatedAt.isAfter(native.updatedAt)) {
      return false;
    }
    // 作者: long
    // 同一毫秒内的双写没有可靠的先后顺序，优先保留实际下载进度和完成终态，
    // 但不让相同快照因状态排序反复震荡。
    if (native.downloadedBytes > local.downloadedBytes) {
      return true;
    }
    return native.state == DownloadState.finished &&
        local.state != DownloadState.finished;
  }

  bool _recoverInterruptedTasks(Set<String> taskIds, DateTime interruptedAt) {
    var recovered = false;
    for (var index = 0; index < _tasks.length; index += 1) {
      final task = _tasks[index];
      if (!taskIds.contains(task.id) || task.state != DownloadState.running) {
        continue;
      }
      _tasks[index] = task.copyWith(
        state: DownloadState.paused,
        pausedAt: interruptedAt,
        clearFinishedAt: true,
        currentSpeedBytesPerSecond: 0,
        error: '任务因应用退出中断，已暂停，可继续下载。',
      );
      recovered = true;
    }
    return recovered;
  }

  String? _nextQueuedTaskId() {
    DownloadTask? next;
    for (final task in _tasks) {
      if (task.state != DownloadState.queued ||
          !task.readyToStart ||
          _activeTaskIds.contains(task.id)) {
        continue;
      }
      if (next == null || compareQueueOrder(task, next) < 0) {
        next = task;
      }
    }
    return next?.id;
  }

  /// 下载完成后的 SHA-256 校验。返回 null 表示通过（或无需校验），否则返回失败原因。
  Future<String?> _verifyExpectedSha256(
    DownloadTask task, {
    bool Function()? stillActive,
  }) async {
    if (_checksumVerifier != null) return _checksumVerifier(task);
    final expected = normalizeSha256Text(task.expectedSha256);
    if (expected == null) return null;
    if (expected.length != 64 || !isValidSha256(expected)) {
      return 'SHA-256 校验失败：期望值必须是 64 位十六进制';
    }
    final taskFilePath = p.join(task.outputFolder, task.fileName);
    final file = File(taskFilePath);
    if (!await file.exists()) {
      return 'SHA-256 校验失败：找不到下载产物 $taskFilePath';
    }
    try {
      final digest = SHA256Digest();
      await for (final chunk in file.openRead()) {
        if (stillActive != null && !stillActive()) {
          throw const DownloadCancelled();
        }
        final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
        digest.update(bytes, 0, bytes.length);
      }
      final out = Uint8List(digest.digestSize);
      digest.doFinal(out, 0);
      final actual = out
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      if (actual != expected) {
        return 'SHA-256 校验失败：期望 $expected，实际 $actual';
      }
      return null;
    } on DownloadCancelled {
      rethrow;
    } catch (error) {
      return 'SHA-256 校验失败：读取文件出错（$error）';
    }
  }

  DownloadTask _taskById(String id) {
    return _tasks.firstWhere((task) => task.id == id);
  }

  DownloadTask? _maybeTaskById(String id) {
    final index = _tasks.indexWhere((task) => task.id == id);
    if (index == -1) {
      return null;
    }
    return _tasks[index];
  }

  void _replace(String id, DownloadTask Function(DownloadTask task) update) {
    final index = _tasks.indexWhere((task) => task.id == id);
    if (index == -1) {
      return;
    }
    _tasks[index] = update(_tasks[index]);
  }

  Future<void> _save({bool forceCanonical = false}) {
    _saveQueue = _saveQueue
        .catchError((_) {})
        .then(
          (_) => _persistTasks(List.of(_tasks), forceCanonical: forceCanonical),
        );
    return _saveQueue;
  }

  Future<void> _persistTasks(
    List<DownloadTask> snapshot, {
    bool forceCanonical = false,
  }) async {
    final backend = _rustBackend;
    final useCanonical =
        backend != null && (forceCanonical || _canonicalPersistenceReady);
    if (!useCanonical) {
      await _store.save(
        snapshot,
        deletedTaskIds: Map<String, int>.of(_deletedTaskIds),
      );
      return;
    }
    // 作者: long
    // Rust queue.json 是 native 任务的 canonical 存储；每次投影只 upsert 当前支持的
    // 任务，并将删除 tombstone 写入 Rust，防止迟到进度回调重新生成已删除任务。
    final persisted = backend.upsertTasks(snapshot.where(backend.supportsTask));
    for (final native in persisted) {
      final index = _tasks.indexWhere((task) => task.id == native.id);
      final projected = native.toDownloadTask();
      if (index >= 0 && projected != null) {
        // 作者: long。CAS 拒绝时返回的是 canonical 当前值，必须一并接受状态和进度，不能只拿新版本去覆盖它。
        _tasks[index] = projected;
      }
    }
    try {
      backend.synchronizeDeletions(_deletedTaskIds.keys);
    } on Object {
      // 作者: long。仅未确认的删除在下轮重试，本地 tombstone 继续保护迟到快照。
    }
    await _store.saveMobileProjection(
      snapshot,
      keepTask: (task) => !backend.supportsTask(task),
      deletedTaskIds: Map<String, int>.of(_deletedTaskIds),
    );
  }

  void _purgeRustTombstones(RustQueueBackend backend) {
    try {
      backend.synchronizeDeletions(_deletedTaskIds.keys);
    } on Object {
      // 作者: long。损坏文件保持原样，未确认删除仍由本地标记阻止导入。
    }
  }

  void _emit() {
    _onChanged?.call();
  }

  void _requireIdleRestore() {
    if (_restoringBackup) throw StateError('备份正在恢复，请稍候再操作任务');
  }
}

class _ResolvedRuntimeTask {
  const _ResolvedRuntimeTask({required this.task, this.sftpCredential});

  final DownloadTask task;
  final MobileCredential? sftpCredential;
}

DateTime _startedAtForRun(DownloadTask task, DateTime now) {
  final startedAt = task.startedAt;
  if (startedAt == null) {
    return now;
  }
  final pausedAt = task.pausedAt;
  if (task.state != DownloadState.paused || pausedAt == null) {
    return startedAt;
  }
  final pausedDuration = now.difference(pausedAt);
  if (pausedDuration.isNegative) {
    return startedAt;
  }
  return startedAt.add(pausedDuration);
}

class _QueueRunRequest {
  const _QueueRunRequest({
    required this.concurrency,
    required this.maxRetries,
    required this.speedLimitKbps,
    required this.threadCount,
    required this.onTorrentMetadata,
  });

  final int concurrency;
  final int maxRetries;
  final int speedLimitKbps;
  final int threadCount;
  final TorrentMetadataSelector? onTorrentMetadata;
}

class _StartRequest {
  const _StartRequest({
    this.manual = true,
    required this.concurrency,
    required this.maxRetries,
    required this.speedLimitKbps,
    required this.threadCount,
    required this.onTorrentMetadata,
  });

  final int maxRetries;
  final bool manual;
  final int concurrency;
  final int speedLimitKbps;
  final int threadCount;
  final TorrentMetadataSelector? onTorrentMetadata;
}
