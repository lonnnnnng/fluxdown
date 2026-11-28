import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_defaults.dart';
import 'package:fluxdown_mobile/src/download_failure.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/mobile_downloader.dart';
import 'package:fluxdown_mobile/src/mobile_credential_store.dart';
import 'package:fluxdown_mobile/src/mobile_ftp.dart';
import 'package:fluxdown_mobile/src/mobile_sftp.dart';
import 'package:fluxdown_mobile/src/mobile_smb.dart';
import 'package:fluxdown_mobile/src/mobile_torrent.dart';
import 'package:fluxdown_mobile/src/protocol.dart';
import 'package:fluxdown_mobile/src/task_store.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';

const _mediaChannel = MethodChannel('dev.fluxdown.mobile/media');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'failed add is not retained in memory or a later successful save',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-failed-add-',
      );
      final store = _FailingAddStore(directory);
      final controller = DownloadController(store: store);
      try {
        await expectLater(
          controller.add(
            source: 'https://example.test/failed.bin',
            outputFolder: directory.path,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(controller.tasks, isEmpty);
        store.fail = false;
        await controller.add(
          source: 'https://example.test/ok.bin',
          outputFolder: directory.path,
        );
        expect(controller.tasks.single.fileName, 'ok.bin');
        expect((await store.load()).single.fileName, 'ok.bin');
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );

  for (final operation in ['pause', 'reset', 'remove']) {
    test('late SHA result cannot overwrite $operation', () async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-checksum-race-',
      );
      final verifying = Completer<void>();
      final verified = Completer<String?>();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: directory),
        runner: _FakeMobileDownloadRunner(),
        checksumVerifier: (_) {
          verifying.complete();
          return verified.future;
        },
      );
      try {
        final task = await controller.add(
          source: 'https://example.test/file.bin',
          outputFolder: directory.path,
          expectedSha256: 'a' * 64,
        );
        final run = controller.start(task.id);
        await verifying.future.timeout(const Duration(seconds: 2));
        switch (operation) {
          case 'pause':
            await controller.pause(task.id);
          case 'reset':
            await controller.resetForRedownload(task.id);
          case 'remove':
            await controller.remove(task.id);
        }
        verified.complete(null);
        await run;
        if (operation == 'remove') {
          expect(controller.tasks, isEmpty);
        } else {
          expect(
            controller.tasks.single.state,
            operation == 'pause' ? DownloadState.paused : DownloadState.queued,
          );
        }
      } finally {
        await directory.delete(recursive: true);
      }
    });
  }

  test('late credential failure preserves a user pause', () async {
    final directory = await Directory.systemTemp.createTemp(
      'fluxdown-vault-race-',
    );
    final vault = _DelayedCredentialVault();
    final controller = DownloadController(
      store: TaskStore(baseDirectory: directory),
      credentialVault: vault,
    );
    try {
      final task = await controller.add(
        source: 'sftp://example.test/file.bin',
        outputFolder: directory.path,
        credentialRef: 'test',
      );
      final run = controller.start(task.id);
      await vault.started.future;
      await controller.pause(task.id);
      vault.result.completeError(StateError('vault unavailable'));
      await run;
      expect(controller.tasks.single.state, DownloadState.paused);
      expect(controller.tasks.single.error, isNull);
    } finally {
      await directory.delete(recursive: true);
    }
  });

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_mediaChannel, (call) async {
          if (call.method != 'remuxTsToMp4') {
            return null;
          }
          final arguments = Map<String, Object?>.from(call.arguments as Map);
          final sourcePath = arguments['sourcePath'] as String;
          final outputPath = arguments['outputPath'] as String;
          final outputFile = await File(sourcePath).copy(outputPath);
          return {'outputBytes': await outputFile.length()};
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_mediaChannel, null);
  });

  test('detects common protocols', () {
    expect(detectProtocol('https://example.com/file.bin'), 'https');
    expect(detectProtocol('http://example.com/file.bin'), 'http');
    expect(
      detectProtocol('webdav://cloud.example.com/remote.php/dav/files/a.zip'),
      'webdav',
    );
    expect(
      detectProtocol('webdavs://cloud.example.com/remote.php/dav/files/a.zip'),
      'webdavs',
    );
    expect(detectProtocol('ftp://example.com/file.bin'), 'ftp');
    expect(detectProtocol('ftps://example.com/file.bin'), 'ftps');
    expect(detectProtocol('sftp://example.com/file.bin'), 'sftp');
    expect(detectProtocol('custom://example.invalid/readme.txt'), 'unknown');
    expect(detectProtocol('magnet:?xt=urn:btih:abc'), 'magnet');
    expect(detectProtocol('ed2k://|file|x|1|hash|/'), 'ed2k');
    expect(detectProtocol('/tmp/file.torrent'), 'torrent');
    expect(detectProtocol('https://example.com/video.m3u8'), 'm3u8');
    expect(
      detectProtocol('https://example.com/file.torrent?token=1'),
      'torrent',
    );
    expect(detectProtocol('https://example.com/video.m3u8?token=1'), 'm3u8');
  });

  test('suggests file names from download links before falling back', () {
    expect(suggestedFileName('http://example.com/'), 'example.com');
    expect(
      suggestedFileName('https://cdn.example.com/files/archive.zip?token=1'),
      'archive.zip',
    );
    expect(
      suggestedFileName('https://media.example.com/live/index.m3u8?token=1'),
      'index.mp4',
    );
    expect(
      suggestedFileName('magnet:?xt=urn:btih:abc&dn=Big+Buck+Bunny'),
      'Big Buck Bunny',
    );
    expect(
      suggestedFileName(
        'ed2k://|file|en_kinect_for_windows_developer_toolkit_v1.5.2_x86_x64.exe|62599512|BB8329A4CD8FF37AAD8D25A77869192F|/',
      ),
      'en_kinect_for_windows_developer_toolkit_v1.5.2_x86_x64.exe',
    );
  });

  test('serializes queued mobile tasks', () {
    final task = DownloadTask.create(
      source: 'https://example.com/archive.zip',
      outputFolder: '/tmp/downloads',
    );

    final restored = DownloadTask.fromJson(task.toJson());

    expect(restored.id, task.id);
    expect(restored.protocol, 'https');
    expect(restored.fileName, 'archive.zip');
    expect(restored.state, DownloadState.queued);
    expect(restored.outputFolder, '/tmp/downloads');
  });

  test('serializes mobile task download metrics', () {
    final startedAt = DateTime.utc(2026, 6, 13, 8, 0, 0);
    final finishedAt = DateTime.utc(2026, 6, 13, 8, 0, 5);
    final task =
        DownloadTask.create(
          source: 'https://example.com/archive.zip',
          outputFolder: '/tmp/downloads',
        ).copyWith(
          state: DownloadState.finished,
          downloadedBytes: 10 * 1024,
          totalBytes: 10 * 1024,
          startedAt: startedAt,
          finishedAt: finishedAt,
          currentSpeedBytesPerSecond: 0,
        );

    final restored = DownloadTask.fromJson(task.toJson());

    expect(restored.startedAt, startedAt);
    expect(restored.finishedAt, finishedAt);
    expect(restored.elapsed, const Duration(seconds: 5));
    expect(restored.averageSpeedBytesPerSecond, 2048);
  });

  test('serializes torrent metadata and selected file indexes', () {
    final task = DownloadTask.create(
      source: 'https://example.com/bundle.torrent',
      outputFolder: '/tmp/downloads',
      fileName: 'movie.mp4',
      torrentName: 'bundle',
      torrentFiles: const [
        TorrentFileEntry(
          index: 0,
          path: 'bundle/movie.mp4',
          name: 'movie.mp4',
          size: 1024,
          isStreamable: true,
        ),
        TorrentFileEntry(
          index: 1,
          path: 'bundle/readme.txt',
          name: 'readme.txt',
          size: 128,
        ),
      ],
      selectedTorrentFileIndexes: const [0],
    );

    final restored = DownloadTask.fromJson(task.toJson());

    expect(restored.torrentName, 'bundle');
    expect(restored.torrentFiles, hasLength(2));
    expect(restored.torrentFiles.first.path, 'bundle/movie.mp4');
    expect(restored.hasTorrentFolder, isTrue);
    expect(restored.torrentFolderName, 'bundle');
    expect(restored.selectedTorrentFileIndexes, [0]);
    expect(restored.selectedTorrentFiles.single.name, 'movie.mp4');
    expect(restored.selectedTorrentTotalBytes, 1024);
  });

  test('serializes HLS output preferences', () {
    final task = DownloadTask.create(
      source: 'https://example.com/master.m3u8',
      outputFolder: '/tmp/downloads',
      hlsVariantIndex: 2,
      hlsKeepTransportStream: true,
    );

    final restored = DownloadTask.fromJson(task.toJson());

    expect(restored.hlsVariantIndex, 2);
    expect(restored.hlsKeepTransportStream, isTrue);
  });

  test('parses single-file and multi-file torrent metadata', () {
    final single = parseTorrentMetadataBytes(
      utf8Bytes('d4:infod4:name10:sample.mp46:lengthi12345eee'),
    );
    expect(single.name, 'sample.mp4');
    expect(single.files.single.name, 'sample.mp4');
    expect(single.files.single.size, 12345);

    final multi = parseTorrentMetadataBytes(
      utf8Bytes(
        'd4:infod4:name6:bundle5:filesld6:lengthi5e4:pathl9:video.mp4ee'
        'd6:lengthi3e4:pathl3:sub8:file.srteeeee',
      ),
    );
    expect(multi.name, 'bundle');
    expect(multi.files, hasLength(2));
    expect(multi.files.first.path, 'video.mp4');
    expect(multi.files.last.path, 'sub/file.srt');
    expect(torrentDisplayName(multi, selectedIndexes: const [0]), 'bundle');
    expect(torrentDisplayName(multi, selectedIndexes: const [0, 1]), 'bundle');
  });

  test('freezes mobile task elapsed time while paused', () async {
    final startedAt = DateTime.utc(2026, 6, 13, 8, 0, 0);
    final pausedAt = DateTime.utc(2026, 6, 13, 8, 0, 7);
    final task =
        DownloadTask.create(
          source: 'https://example.com/archive.zip',
          outputFolder: '/tmp/downloads',
        ).copyWith(
          state: DownloadState.paused,
          downloadedBytes: 7 * 1024,
          startedAt: startedAt,
          pausedAt: pausedAt,
          currentSpeedBytesPerSecond: 0,
        );

    final firstElapsed = task.elapsed;
    await Future<void>.delayed(const Duration(milliseconds: 25));

    expect(firstElapsed, const Duration(seconds: 7));
    expect(task.elapsed, firstElapsed);
  });

  test('migrates legacy paused tasks without pause timestamps', () async {
    final startedAt = DateTime.utc(2026, 6, 13, 8, 0, 0);
    final updatedAt = DateTime.utc(2026, 6, 13, 8, 0, 9);
    final json =
        DownloadTask.create(
              source: 'https://example.com/archive.zip',
              outputFolder: '/tmp/downloads',
            )
            .copyWith(
              state: DownloadState.paused,
              downloadedBytes: 9 * 1024,
              startedAt: startedAt,
              updatedAt: updatedAt,
              currentSpeedBytesPerSecond: 0,
            )
            .toJson()
          ..remove('pausedAt');

    final restored = DownloadTask.fromJson(json);
    final firstElapsed = restored.elapsed;
    await Future<void>.delayed(const Duration(milliseconds: 25));

    expect(restored.pausedAt, updatedAt);
    expect(firstElapsed, const Duration(seconds: 9));
    expect(restored.elapsed, firstElapsed);
  });

  test(
    'mobile controller restores interrupted running tasks as paused',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_interrupted_task_test_',
      );
      final store = TaskStore(baseDirectory: tempDir);
      final running =
          DownloadTask.create(
            source: 'https://example.com/interrupted.bin',
            outputFolder: tempDir.path,
          ).copyWith(
            state: DownloadState.running,
            downloadedBytes: 64,
            totalBytes: 128,
            currentSpeedBytesPerSecond: 32,
            startedAt: DateTime.now().toUtc().subtract(
              const Duration(seconds: 5),
            ),
          );
      await store.save([running]);

      try {
        final controller = DownloadController(store: store);
        await controller.load();

        final recovered = controller.tasks.single;
        expect(recovered.state, DownloadState.paused);
        expect(recovered.canRun, isTrue);
        expect(recovered.downloadedBytes, 64);
        expect(recovered.totalBytes, 128);
        expect(recovered.currentSpeedBytesPerSecond, 0);
        expect(recovered.error, contains('应用退出中断'));
        expect((await store.load()).single.state, DownloadState.paused);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test('classifies protocol and storage failures into actionable messages', () {
    final auth = describeDownloadFailure(
      const HttpException('HTTP 403'),
      source: 'https://user:secret@example.com/private.bin',
      protocol: 'https',
    );
    expect(auth.retryable, isFalse);
    expect(auth.message, contains('认证失败'));
    expect(auth.message, isNot(contains('secret')));

    final ftpAuth = describeDownloadFailure(
      const FtpException('Expected 230 but got 530: Login incorrect'),
      source: 'ftps://user:secret@example.com/file.bin',
      protocol: 'ftps',
    );
    expect(ftpAuth.retryable, isFalse);
    expect(ftpAuth.message, contains('FTPS 认证失败'));

    final sftpNetwork = describeDownloadFailure(
      const SocketException('Connection reset by peer'),
      source: 'sftp://user:secret@example.com/file.bin',
      protocol: 'sftp',
    );
    expect(sftpNetwork.retryable, isTrue);
    expect(sftpNetwork.message, contains('网络连接失败'));

    final smbPermission = describeDownloadFailure(
      const FileSystemException(
        'write failed',
        '/downloads/file.bin',
        OSError('Permission denied', 13),
      ),
      source: 'smb://user:secret@nas/share/file.bin',
      protocol: 'smb',
    );
    expect(smbPermission.retryable, isFalse);
    expect(smbPermission.message, contains('不可写'));

    final diskFull = describeDownloadFailure(
      const FileSystemException(
        'write failed',
        '/downloads/file.bin',
        OSError('No space left on device', 28),
      ),
      source: 'https://example.com/file.bin',
      protocol: 'https',
    );
    expect(diskFull.retryable, isFalse);
    expect(diskFull.message, contains('磁盘空间不足'));

    final noPeer = describeDownloadFailure(
      StateError('torrent made no download progress; tracker has no peers'),
      source: 'magnet:?xt=urn:btih:abc',
      protocol: 'magnet',
    );
    expect(noPeer.retryable, isTrue);
    expect(noPeer.message, contains('Peer'));

    final hlsInvalid = describeDownloadFailure(
      const FormatException('Invalid HLS BYTERANGE'),
      source: 'https://example.com/index.m3u8',
      protocol: 'm3u8',
    );
    expect(hlsInvalid.retryable, isFalse);
    expect(hlsInvalid.message, contains('链接或协议参数无效'));
  });

  test('redacts credentials from fallback download error details', () {
    final failure = describeDownloadFailure(
      StateError(
        'request failed for https://user:secret@example.com/private.bin',
      ),
      source: 'https://user:secret@example.com/private.bin',
      protocol: 'https',
    );

    expect(failure.message, contains('https://***@example.com/private.bin'));
    expect(failure.message, isNot(contains('user:secret')));
  });

  test('migrates removed protocol names to unknown', () {
    final json =
        DownloadTask.create(
            source: 'custom://example.invalid/file.bin',
            outputFolder: '/tmp/downloads',
          ).toJson()
          ..['protocol'] = 'removed-protocol'
          ..['fileName'] = 'legacy.bin';

    final restored = DownloadTask.fromJson(json);

    expect(restored.protocol, 'unknown');
    expect(restored.isBuiltInMobile, isFalse);
  });

  test('mobile task store atomically replaces queue files', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_store_test_',
    );
    final store = TaskStore(baseDirectory: tempDir);
    final existingFile = await store.queueFile;
    await existingFile.parent.create(recursive: true);
    await existingFile.writeAsString('[]');

    try {
      final task = DownloadTask.create(
        source: 'https://example.com/archive.zip',
        outputFolder: tempDir.path,
      );
      await store.save([task], deletedTaskIds: {'removed-task': 123});

      final raw = await existingFile.readAsString();
      expect(raw, contains('https://example.com/archive.zip'));
      final envelope = jsonDecode(raw) as Map<String, Object?>;
      expect(envelope['schemaVersion'], mobileQueueSchemaVersion);
      expect(envelope['tasks'], isA<List<Object?>>());
      expect(envelope['deletedTaskIds'], {'removed-task': 123});
      final entries =
          existingFile.parent
              .listSync()
              .whereType<File>()
              .map((file) => p.basename(file.path))
              .toList()
            ..sort();
      expect(entries, ['queue.json', 'queue.json.lock']);
      expect((await store.load()).single.id, task.id);
      final snapshot = await store.loadSnapshot();
      expect(snapshot.deletedTaskIds, {'removed-task': 123});
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'mobile task store preserves the queue when the destination is unusable',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_store_failure_test_',
      );
      final store = TaskStore(baseDirectory: tempDir);
      final queueParent = Directory(p.join(tempDir.path, 'fluxdown'));
      final queueTarget = Directory(p.join(queueParent.path, 'queue.json'));
      final sentinel = File(p.join(queueTarget.path, 'sentinel.txt'));
      await queueTarget.create(recursive: true);
      await sentinel.writeAsString('keep-existing-state');

      try {
        final task = DownloadTask.create(
          source: 'https://example.com/unwritable.bin',
          outputFolder: tempDir.path,
        );

        // 作者: long
        // 目标路径被目录占用时，原子 rename 必须失败并保留旧目录；临时文件也要在 finally 中清掉，
        // 防止磁盘写入异常把下一次启动变成半套队列或残留临时快照。
        await expectLater(
          store.save([task]),
          throwsA(isA<FileSystemException>()),
        );
        expect(await sentinel.readAsString(), 'keep-existing-state');
        final tempFiles = queueParent
            .listSync()
            .whereType<File>()
            .map((file) => p.basename(file.path))
            .where((name) => name.startsWith('.queue.json.'));
        expect(tempFiles, isEmpty);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test('mobile dual-queue migration restores a pending backup', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_migration_backup_test_',
    );
    final store = TaskStore(baseDirectory: tempDir);
    final flutterFile = await store.queueFile;
    final rustFile = File(p.join(tempDir.path, 'fluxdown', 'rust-queue.json'));
    await flutterFile.parent.create(recursive: true);
    await flutterFile.writeAsString(
      '{"schemaVersion":1,"tasks":[{"id":"flutter-old"}]}',
    );
    await rustFile.writeAsString(
      '{"schema_version":1,"tasks":[{"id":"rust-old"}]}',
    );

    try {
      await store.beginMigrationBackup(rustQueuePath: rustFile.path);
      await flutterFile.writeAsString('partial flutter migration');
      await rustFile.writeAsString('partial rust migration');

      final recovered = await store.recoverPendingMigration(
        rustQueuePath: rustFile.path,
      );
      expect(recovered, isTrue);
      expect(await flutterFile.readAsString(), contains('flutter-old'));
      expect(await rustFile.readAsString(), contains('rust-old'));

      // 已恢复事务会被标记为 recovered，不能在下一次启动时重复回滚用户的新写入。
      await flutterFile.writeAsString('new flutter state');
      expect(
        await store.recoverPendingMigration(rustQueuePath: rustFile.path),
        isFalse,
      );
      expect(await flutterFile.readAsString(), 'new flutter state');
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'migration backup removes a peer file that did not exist before migration',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_migration_missing_peer_test_',
      );
      final store = TaskStore(baseDirectory: tempDir);
      final rustFile = File(
        p.join(tempDir.path, 'fluxdown', 'rust-queue.json'),
      );
      final flutterFile = await store.queueFile;
      await flutterFile.parent.create(recursive: true);
      await flutterFile.writeAsString('{"schemaVersion":1,"tasks":[]}');

      try {
        final backup = await store.beginMigrationBackup(
          rustQueuePath: rustFile.path,
        );
        await rustFile.writeAsString('created during migration');
        await backup.restore();
        expect(await rustFile.exists(), isFalse);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'mobile task store reads legacy arrays and rejects future schemas',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_schema_test_',
      );
      final store = TaskStore(baseDirectory: tempDir);
      final file = await store.queueFile;
      await file.parent.create(recursive: true);
      final task = DownloadTask.create(
        source: 'https://example.com/legacy.bin',
        outputFolder: tempDir.path,
      );

      try {
        await file.writeAsString(jsonEncode([task.toJson()]));
        expect((await store.load()).single.id, task.id);

        await file.writeAsString(
          jsonEncode({
            'schemaVersion': mobileQueueSchemaVersion + 1,
            'tasks': [],
          }),
        );
        await expectLater(store.load(), throwsFormatException);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test('reads the Rust canonical queue and skips future task states', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_rust_canonical_test_',
    );
    final store = TaskStore(baseDirectory: tempDir);
    final rustFile = File(p.join(tempDir.path, 'rust-queue.json'));
    await rustFile.writeAsString(
      jsonEncode({
        'schema_version': rustQueueSchemaVersion,
        'tasks': [
          {
            'id': 'rust-http',
            'source': 'https://example.com/file.bin',
            'protocol': 'https',
            'state': 'queued',
            'output_dir': tempDir.path,
            'file_name': 'file.bin',
            'created_at_ms': 1000,
            'updated_at_ms': 1000,
            'downloaded_bytes': 0,
            'current_speed_bytes_per_second': 0,
          },
          {
            'id': 'future-state',
            'source': 'https://example.com/future.bin',
            'protocol': 'https',
            'state': 'awaiting-metadata-v2',
            'output_dir': tempDir.path,
            'file_name': 'future.bin',
          },
        ],
        'deleted_task_ids': {'deleted-before-restart': 123},
      }),
    );

    try {
      final snapshot = await store.loadRustSnapshot(rustFile.path);
      expect(snapshot, isNotNull);
      expect(snapshot!.tasks.single.id, 'rust-http');
      expect(snapshot.deletedTaskIds, {'deleted-before-restart': 123});
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('reports mobile executable support for built-in download engines', () {
    expect(supportStatus('https').executable, isTrue);
    expect(supportStatus('http').executable, isTrue);
    expect(supportStatus('webdav').executable, isTrue);
    expect(supportStatus('webdavs').executable, isTrue);
    expect(supportStatus('ftp').executable, isTrue);
    expect(supportStatus('ftps').executable, isTrue);
    expect(supportStatus('sftp').executable, isTrue);
    expect(supportStatus('m3u8').executable, isTrue);
    expect(supportStatus('torrent').executable, isTrue);
    expect(supportStatus('magnet').executable, isTrue);
    expect(supportStatus('smb').executable, isTrue);
    expect(supportStatus('ed2k').executable, isTrue);
  });

  test('mobile controller hands off ed2k tasks to an external app', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_ed2k_test_',
    );
    Uri? launchedUri;
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: MobileDownloadRunner.withLauncher(
        ed2kLauncher: (uri) async {
          launchedUri = uri;
          return true;
        },
      ),
    );

    try {
      final task = await controller.add(
        source: 'ed2k://|file|example.iso|123|ABCDEF|/',
        outputFolder: tempDir.path,
      );

      await controller.start(task.id);

      expect(launchedUri, Uri.parse('ed2k://|file|example.iso|123|ABCDEF|/'));
      expect(controller.tasks.single.state, DownloadState.handedOff);
      expect(controller.tasks.single.downloadedBytes, 0);
      expect(controller.tasks.single.totalBytes, isNull);
      expect(controller.tasks.single.finishedAt, isNull);
      expect(controller.tasks.single.error, isNull);
      expect(controller.tasks.single.handoffBackend, 'android-external-app');
      expect(controller.tasks.single.handedOffAt, isNotNull);
      final restored = DownloadTask.fromJson(controller.tasks.single.toJson());
      expect(restored.state, DownloadState.handedOff);
      expect(restored.handoffBackend, 'android-external-app');
      expect(restored.handedOffAt, controller.tasks.single.handedOffAt);

      await controller.resetForRedownload(task.id);
      expect(controller.tasks.single.state, DownloadState.queued);
      expect(controller.tasks.single.handoffBackend, isNull);
      expect(controller.tasks.single.handedOffAt, isNull);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'mobile controller reports missing secure credentials before downloading',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_credential_reference_test_',
      );
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
      );

      try {
        final task = await controller.add(
          source: 'https://example.com/private.bin',
          outputFolder: tempDir.path,
          credentialRef: 'office-http',
        );

        await controller.start(task.id);

        expect(controller.tasks.single.state, DownloadState.failed);
        expect(controller.tasks.single.error, contains('移动端凭据不可用'));
        expect(controller.tasks.single.error, isNot(contains('password')));
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'mobile controller resolves secure credentials only for the runtime URL',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_credential_runtime_test_',
      );
      final runner = _FakeMobileDownloadRunner();
      final vault = _FakeMobileCredentialVault({
        'office-http': const MobileCredential(
          username: 'alice',
          password: 'p@ss:1',
        ),
      });
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: runner,
        credentialVault: vault,
      );

      try {
        final task = await controller.add(
          source: 'https://example.com/private.bin',
          outputFolder: tempDir.path,
          credentialRef: 'office-http',
        );

        await controller.start(task.id);

        expect(runner.lastSource, isNotNull);
        final runtimeUri = Uri.parse(runner.lastSource!);
        expect(runtimeUri.userInfo, contains('alice'));
        expect(runtimeUri.userInfo, contains('p%40ss%3A1'));
        expect(
          controller.tasks.single.source,
          'https://example.com/private.bin',
        );
        expect(controller.tasks.single.credentialRef, 'office-http');
        expect(
          controller.tasks.single.toJson().toString(),
          isNot(contains('p@ss:1')),
        );
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'mobile controller passes SFTP private keys only to the runtime runner',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_sftp_key_runtime_test_',
      );
      final runner = _FakeMobileDownloadRunner();
      const pem = '''-----BEGIN OPENSSH PRIVATE KEY-----
test-private-key
-----END OPENSSH PRIVATE KEY-----''';
      final vault = _FakeMobileCredentialVault({
        'office-sftp-key': const MobileCredential.privateKey(
          username: 'alice',
          privateKeyPem: pem,
          passphrase: 'secret-passphrase',
        ),
      });
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: runner,
        credentialVault: vault,
      );

      try {
        final task = await controller.add(
          source: 'sftp://example.com/incoming/file.bin',
          outputFolder: tempDir.path,
          credentialRef: 'office-sftp-key',
        );

        await controller.start(task.id);

        expect(Uri.parse(runner.lastSource!).userInfo, 'alice');
        expect(runner.lastSftpCredential?.username, 'alice');
        expect(runner.lastSftpCredential?.privateKeyPem, pem);
        expect(runner.lastSftpCredential?.passphrase, 'secret-passphrase');
        expect(controller.tasks.single.source, task.source);
        expect(
          controller.tasks.single.toJson().toString(),
          isNot(contains(pem)),
        );
        expect(
          controller.tasks.single.toJson().toString(),
          isNot(contains('secret-passphrase')),
        );
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'mobile controller reports a missing ed2k handler without retrying',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_ed2k_missing_handler_test_',
      );
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: MobileDownloadRunner.withLauncher(
          ed2kLauncher: (_) async => false,
        ),
      );

      try {
        final task = await controller.add(
          source: 'ed2k://|file|example.iso|123|ABCDEF|/',
          outputFolder: tempDir.path,
        );

        await controller.start(task.id, maxRetries: 3);

        expect(controller.tasks.single.state, DownloadState.failed);
        expect(
          controller.tasks.single.error,
          contains('没有已安装的应用可以处理这个 ed2k 链接'),
        );
        expect(controller.tasks.single.handoffBackend, isNull);
        expect(controller.tasks.single.handedOffAt, isNull);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'mobile controller runs queued tasks with bounded concurrency',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_controller_test_',
      );
      final runner = _FakeMobileDownloadRunner();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: runner,
      );

      try {
        await controller.add(
          source: 'https://example.com/one.bin',
          outputFolder: tempDir.path,
        );
        await controller.add(
          source: 'https://example.com/two.bin',
          outputFolder: tempDir.path,
        );
        await controller.add(
          source: 'https://example.com/three.bin',
          outputFolder: tempDir.path,
        );

        final report = await controller.runQueued(concurrency: 2);

        expect(report.totalQueued, 3);
        expect(report.started, 3);
        expect(report.finished, 3);
        expect(report.failed, 0);
        expect(runner.maxActive, 2);
        expect(controller.tasks.map((task) => task.state).toSet(), {
          DownloadState.finished,
        });
        expect((await TaskStore(baseDirectory: tempDir).load()).length, 3);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test('mobile controller retries failed downloads when configured', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_retry_test_',
    );
    final runner = _FlakyMobileDownloadRunner(failuresBeforeSuccess: 1);
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
    );

    try {
      final task = await controller.add(
        source: 'https://example.com/retry.bin',
        outputFolder: tempDir.path,
      );

      await controller.start(task.id, maxRetries: 1);

      expect(runner.attempts, 2);
      expect(controller.tasks.single.state, DownloadState.finished);
      expect(controller.tasks.single.error, isNull);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('mobile controller does not retry authentication failures', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_auth_failure_test_',
    );
    final runner = _ThrowingMobileDownloadRunner(
      const HttpException('HTTP 401'),
    );
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
    );

    try {
      final task = await controller.add(
        source: 'https://user:secret@example.com/private.bin',
        outputFolder: tempDir.path,
      );

      await controller.start(task.id, maxRetries: 3);

      expect(runner.attempts, 1);
      expect(controller.tasks.single.state, DownloadState.failed);
      expect(controller.tasks.single.error, contains('认证失败'));
      expect(controller.tasks.single.error, isNot(contains('secret')));
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('mobile controller keeps running state while retrying', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_retry_running_state_test_',
    );
    final runner = _FlakyMobileDownloadRunner(failuresBeforeSuccess: 1);
    late final DownloadController controller;
    final states = <DownloadState>[];
    controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
      onChanged: () {
        if (controller.tasks.isNotEmpty) {
          states.add(controller.tasks.single.state);
        }
      },
    );

    try {
      final task = await controller.add(
        source: 'https://example.com/retry-running.bin',
        outputFolder: tempDir.path,
      );
      states.clear();

      await controller.start(task.id, maxRetries: 1);

      expect(states, contains(DownloadState.running));
      expect(states, isNot(contains(DownloadState.queued)));
      expect(states, isNot(contains(DownloadState.failed)));
      expect(controller.tasks.single.state, DownloadState.finished);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('mobile controller passes speed limit to downloads', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_speed_limit_test_',
    );
    final runner = _FakeMobileDownloadRunner();
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
    );

    try {
      final task = await controller.add(
        source: 'https://example.com/limited.bin',
        outputFolder: tempDir.path,
      );

      await controller.start(task.id, speedLimitKbps: 1024);

      expect(runner.speedLimitKbpsValues, [1024]);
      expect(controller.tasks.single.state, DownloadState.finished);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('mobile controller passes thread count to downloads', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_thread_count_test_',
    );
    final runner = _FakeMobileDownloadRunner();
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
    );

    try {
      final task = await controller.add(
        source: 'https://example.com/threaded.bin',
        outputFolder: tempDir.path,
      );

      await controller.start(task.id, threadCount: 16);

      expect(runner.threadCountValues, [16]);
      expect(controller.tasks.single.state, DownloadState.finished);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'mobile controller keeps picking queued tasks added during a run',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_dynamic_queue_test_',
      );
      final runner = _FakeMobileDownloadRunner();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: runner,
      );

      try {
        await controller.add(
          source: 'https://example.com/first.bin',
          outputFolder: tempDir.path,
        );

        final run = controller.runQueued(concurrency: 1);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await controller.add(
          source: 'https://example.com/second.bin',
          outputFolder: tempDir.path,
        );

        final report = await run;

        expect(report.totalQueued, 2);
        expect(report.started, 2);
        expect(report.finished, 2);
        expect(runner.maxActive, 1);
        expect(controller.tasks.map((task) => task.state).toSet(), {
          DownloadState.finished,
        });
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test('mobile controller fails once retry budget is exhausted', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_retry_exhausted_test_',
    );
    final runner = _FlakyMobileDownloadRunner(failuresBeforeSuccess: 2);
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
    );

    try {
      await controller.add(
        source: 'https://example.com/fails.bin',
        outputFolder: tempDir.path,
      );

      final report = await controller.runQueued(concurrency: 1, maxRetries: 1);

      expect(report.totalQueued, 1);
      expect(report.started, 1);
      expect(report.finished, 0);
      expect(report.failed, 1);
      expect(runner.attempts, 2);
      expect(controller.tasks.single.state, DownloadState.failed);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('mobile controller records download timing metrics', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_download_metrics_test_',
    );
    final runner = _FakeMobileDownloadRunner();
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
    );

    try {
      final task = await controller.add(
        source: 'https://example.com/metrics.bin',
        outputFolder: tempDir.path,
      );

      await controller.start(task.id);

      final finished = controller.tasks.single;
      expect(finished.state, DownloadState.finished);
      expect(finished.startedAt, isNotNull);
      expect(finished.finishedAt, isNotNull);
      expect(finished.elapsed, isNotNull);
      expect(finished.averageSpeedBytesPerSecond, greaterThan(0));
      expect(finished.currentSpeedBytesPerSecond, 0);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('mobile controller records pause time after cancellation', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_pause_metrics_test_',
    );
    final runner = _CancellableMobileDownloadRunner();
    final controller = DownloadController(
      store: TaskStore(baseDirectory: tempDir),
      runner: runner,
    );

    try {
      final task = await controller.add(
        source: 'https://example.com/pause.bin',
        outputFolder: tempDir.path,
      );

      final run = controller.start(task.id);
      await runner.started.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await controller.pause(task.id);
      await run;

      final paused = controller.tasks.single;
      final elapsed = paused.elapsed;
      await Future<void>.delayed(const Duration(milliseconds: 25));

      expect(paused.state, DownloadState.paused);
      expect(paused.pausedAt, isNotNull);
      expect(paused.currentSpeedBytesPerSecond, 0);
      expect(paused.elapsed, elapsed);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'mobile controller keeps pause when a late download result arrives',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_late_result_after_pause_test_',
      );
      final runner = _LateResultAfterPauseMobileDownloadRunner();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: runner,
      );

      try {
        final task = await controller.add(
          source: 'https://example.com/late-result.bin',
          outputFolder: tempDir.path,
        );

        final run = controller.start(task.id);
        await runner.started.future;
        await controller.pause(task.id);
        await run;

        final paused = controller.tasks.single;
        expect(paused.state, DownloadState.paused);
        expect(paused.downloadedBytes, 4);
        expect(paused.currentSpeedBytesPerSecond, 0);
        expect(paused.error, isNull);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'mobile controller resumes after pause even before cancel settles',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_resume_after_pause_test_',
      );
      final runner = _ResumeAfterPauseMobileDownloadRunner();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: runner,
      );

      try {
        final task = await controller.add(
          source: 'https://example.com/resume-after-pause.bin',
          outputFolder: tempDir.path,
        );

        final firstRun = controller.start(task.id);
        await runner.firstStarted.future;
        await controller.pause(task.id);
        await controller.start(task.id);
        await runner.secondStarted.future;
        await firstRun;
        await runner.secondFinished.future;

        final resumed = controller.tasks.single;
        expect(runner.attempts, 2);
        expect(resumed.state, DownloadState.finished);
        expect(resumed.downloadedBytes, 8);
        expect(resumed.pausedAt, isNull);
        expect(resumed.currentSpeedBytesPerSecond, 0);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test(
    'mobile queue starts the next task after pausing an active task',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_pause_queue_test_',
      );
      final runner = _PauseThenFinishMobileDownloadRunner();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: tempDir),
        runner: runner,
      );

      try {
        final first = await controller.add(
          source: 'https://example.com/first-paused.bin',
          outputFolder: tempDir.path,
        );
        await Future<void>.delayed(const Duration(milliseconds: 2));
        final second = await controller.add(
          source: 'https://example.com/second-finished.bin',
          outputFolder: tempDir.path,
        );

        final run = controller.runQueued(concurrency: 1);
        await runner.firstStarted.future;
        await controller.pause(first.id);
        final report = await run;

        final firstAfter = controller.tasks.firstWhere(
          (task) => task.id == first.id,
        );
        final secondAfter = controller.tasks.firstWhere(
          (task) => task.id == second.id,
        );

        expect(report.started, 2);
        expect(report.finished, 1);
        expect(report.failed, 0);
        expect(firstAfter.state, DownloadState.paused);
        expect(secondAfter.state, DownloadState.finished);
        expect(runner.startedSources, [
          'https://example.com/first-paused.bin',
          'https://example.com/second-finished.bin',
        ]);
      } finally {
        await tempDir.delete(recursive: true);
      }
    },
  );

  test('parses FTPS transfer specs with implicit TLS defaults', () {
    final spec = FtpTransferSpec.fromUri(
      Uri.parse(
        'ftps://user:pass@example.com/pub/file.bin?allowBadCertificate=true',
      ),
    );

    expect(spec.host, 'example.com');
    expect(spec.port, 990);
    expect(spec.username, 'user');
    expect(spec.password, 'pass');
    expect(spec.remotePath, 'pub/file.bin');
    expect(spec.fileName, 'file.bin');
    expect(spec.secure, isTrue);
    expect(spec.implicitTls, isTrue);
    expect(spec.allowBadCertificate, isTrue);
  });

  test('parses SFTP transfer specs with password auth defaults', () {
    final spec = SftpTransferSpec.fromUri(
      Uri.parse('sftp://user:p%40ss@example.com/pub/file.bin'),
    );

    expect(spec.host, 'example.com');
    expect(spec.port, 22);
    expect(spec.username, 'user');
    expect(spec.password, 'p@ss');
    expect(spec.remotePath, 'pub/file.bin');
    expect(spec.fileName, 'file.bin');
  });

  test('parses SMB transfer specs with credentials and security options', () {
    final spec = SmbTransferSpec.fromUri(
      Uri.parse(
        'smb://domain%5Cuser:p%40ss@nas.local/Media/Movies/file.mkv?domain=WORKGROUP&seal=true&signing=true',
      ),
    );

    expect(spec.host, 'nas.local');
    expect(spec.share, 'Media');
    expect(spec.remotePath, 'Movies/file.mkv');
    expect(spec.fileName, 'file.mkv');
    expect(spec.username, r'domain\user');
    expect(spec.password, 'p@ss');
    expect(spec.domain, 'WORKGROUP');
    expect(spec.seal, isTrue);
    expect(spec.signing, isTrue);
  });

  test('downloads HTTP files and protects unowned partial files', () async {
    final payload = List<int>.generate(4096, (index) => index % 251);
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var sawRange = false;
    final serverDone = server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range == 'bytes=128-') {
        sawRange = true;
        request.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 128-${payload.length - 1}/${payload.length}',
          )
          ..headers.contentLength = payload.length - 128;
        request.response.add(payload.sublist(128));
      } else {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = payload.length;
        request.response.add(payload);
      }
      await request.response.close();
    });

    try {
      final source = 'http://${server.address.host}:${server.port}/file.bin';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
        fileName: 'file.bin',
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.downloadHttp(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(
        await File(p.join(tempDir.path, 'file.bin')).readAsBytes(),
        payload,
      );

      final resumedTask = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
        fileName: 'resume.bin',
      );
      await File(
        p.join(tempDir.path, 'resume.bin'),
      ).writeAsBytes(payload.take(128).toList());

      await expectLater(
        runner.downloadHttp(resumedTask, onProgress: (_) {}),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        await File(p.join(tempDir.path, 'resume.bin')).readAsBytes(),
        payload.take(128).toList(),
      );
      expect(sawRange, isFalse);
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads HTTP files with multiple Range threads', () async {
    final payload = List<int>.generate(8192, (index) => index % 251);
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_threaded_http_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ranges = <String>[];
    final serverDone = server.listen((request) async {
      request.response.headers.set(HttpHeaders.etagHeader, '"fixture-v1"');
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (request.method == 'HEAD') {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = payload.length;
        await request.response.close();
        return;
      }

      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        ranges.add(range);
        final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        final start = int.parse(match!.group(1)!);
        final end = int.parse(match.group(2)!);
        request.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          )
          ..headers.contentLength = end - start + 1;
        request.response.add(payload.sublist(start, end + 1));
      } else {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = payload.length;
        request.response.add(payload);
      }
      await request.response.close();
    });

    try {
      final source = 'http://${server.address.host}:${server.port}/file.bin';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
        fileName: 'threaded.bin',
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.downloadHttp(
        task,
        threadCount: 4,
        onProgress: (_) {},
      );

      expect(finished.state, DownloadState.finished);
      expect(finished.downloadedBytes, payload.length);
      expect(ranges, hasLength(4));
      expect(
        await File(p.join(tempDir.path, 'threaded.bin')).readAsBytes(),
        payload,
      );
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'uses a single stream for tiny HTTP files with many configured threads',
    () async {
      final payload = List<int>.generate(21, (index) => index + 1);
      final tempDir = await Directory.systemTemp.createTemp(
        'fluxdown_mobile_tiny_http_test_',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var rangeRequests = 0;
      final serverDone = server.listen((request) async {
        request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        if (request.method == 'HEAD') {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentLength = payload.length;
          await request.response.close();
          return;
        }

        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range != null) {
          rangeRequests += 1;
          final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
          final start = int.parse(match!.group(1)!);
          final end = int.parse(match.group(2)!);
          request.response
            ..statusCode = HttpStatus.partialContent
            ..headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            )
            ..headers.contentLength = end - start + 1
            ..add(payload.sublist(start, end + 1));
        } else {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentLength = payload.length
            ..add(payload);
        }
        await request.response.close();
      });

      try {
        final source = 'http://${server.address.host}:${server.port}/tiny.bin';
        final task = DownloadTask.create(
          source: source,
          outputFolder: tempDir.path,
          fileName: 'tiny.bin',
        );
        final finished = await MobileDownloadRunner().downloadHttp(
          task,
          threadCount: 16,
          onProgress: (_) {},
        );

        expect(finished.state, DownloadState.finished);
        expect(finished.downloadedBytes, payload.length);
        expect(rangeRequests, 0);
        expect(
          await File(p.join(tempDir.path, 'tiny.bin')).readAsBytes(),
          payload,
        );
      } finally {
        await server.close(force: true);
        await serverDone.cancel();
        await tempDir.delete(recursive: true);
      }
    },
  );

  test('retries incomplete HTTP Range parts', () async {
    final payload = List<int>.generate(4096, (index) => index % 251);
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_threaded_http_retry_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var shortResponseSent = false;
    var rangeRequestCount = 0;
    final serverDone = server.listen((request) async {
      request.response.headers.set(HttpHeaders.etagHeader, '"fixture-v1"');
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (request.method == 'HEAD') {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = payload.length;
        await request.response.close();
        return;
      }

      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        rangeRequestCount += 1;
        final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
        final start = int.parse(match!.group(1)!);
        final end = int.parse(match.group(2)!);
        request.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
        if (!shortResponseSent) {
          shortResponseSent = true;
          request.response.add(payload.sublist(start, start + 1));
        } else {
          request.response.headers.contentLength = end - start + 1;
          request.response.add(payload.sublist(start, end + 1));
        }
      } else {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = payload.length;
        request.response.add(payload);
      }
      await request.response.close();
    });

    try {
      final source = 'http://${server.address.host}:${server.port}/file.bin';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
        fileName: 'threaded-retry.bin',
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.downloadHttp(
        task,
        threadCount: 4,
        onProgress: (_) {},
      );

      expect(finished.state, DownloadState.finished);
      expect(finished.downloadedBytes, payload.length);
      expect(shortResponseSent, isTrue);
      expect(rangeRequestCount, greaterThan(4));
      expect(
        await File(p.join(tempDir.path, 'threaded-retry.bin')).readAsBytes(),
        payload,
      );
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('does not retry HTTP Range authentication failures', () async {
    final payload = List<int>.filled(4096, 1);
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_threaded_http_auth_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var rangeRequestCount = 0;
    final serverDone = server.listen((request) async {
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (request.method == 'HEAD') {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = payload.length;
      } else {
        rangeRequestCount += 1;
        request.response.statusCode = HttpStatus.unauthorized;
      }
      await request.response.close();
    });

    try {
      final source = 'http://${server.address.host}:${server.port}/private.bin';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
        fileName: 'private.bin',
      );

      await expectLater(
        MobileDownloadRunner().downloadHttp(
          task,
          threadCount: 2,
          onProgress: (_) {},
        ),
        throwsA(isA<HttpException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(rangeRequestCount, greaterThan(0));
      expect(rangeRequestCount, lessThanOrEqualTo(2));
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads WebDAV files through HTTP transport', () async {
    final payload = utf8Bytes('webdav-payload-data');
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_webdav_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      expect(request.uri.path, '/remote.php/dav/files/file.bin');
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentLength = payload.length
        ..add(payload);
      await request.response.close();
    });

    try {
      final source =
          'webdav://${server.address.host}:${server.port}/remote.php/dav/files/file.bin';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(finished.protocol, 'webdav');
      expect(finished.downloadedBytes, payload.length);
      expect(
        await File(p.join(tempDir.path, 'file.bin')).readAsBytes(),
        payload,
      );
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads simple m3u8 playlists into an mp4 file', () async {
    final first = [1, 2, 3, 4];
    final second = [5, 6, 7];
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      switch (request.uri.path) {
        case '/playlist.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            )
            ..write('''
#EXTM3U
#EXT-X-VERSION:3
#EXTINF:1,
seg-1.ts
#EXTINF:1,
seg-2.ts
#EXT-X-ENDLIST
''');
        case '/seg-1.ts':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(first);
        case '/seg-2.ts':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(second);
        default:
          request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    try {
      final source =
          'http://${server.address.host}:${server.port}/playlist.m3u8';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(finished.fileName, 'playlist.mp4');
      expect(finished.downloadedBytes, first.length + second.length);
      expect(await File(p.join(tempDir.path, 'playlist.mp4')).readAsBytes(), [
        ...first,
        ...second,
      ]);
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads fragmented mp4 m3u8 playlists into an mp4 file', () async {
    final init = <int>[
      0,
      0,
      0,
      24,
      0x66,
      0x74,
      0x79,
      0x70,
      ...utf8.encode('isom'),
      0,
      0,
      0,
      0,
      ...utf8.encode('isomiso6'),
    ];
    final first = [1, 2, 3, 4];
    final second = [5, 6, 7];
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_fmp4_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      switch (request.uri.path) {
        case '/playlist.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            )
            ..write('''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MAP:URI="init.mp4"
#EXTINF:1,
seg-1.m4s
#EXTINF:1,
seg-2.m4s
#EXT-X-ENDLIST
''');
        case '/init.mp4':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(init);
        case '/seg-1.m4s':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(first);
        case '/seg-2.m4s':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(second);
        default:
          request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    try {
      final source =
          'http://${server.address.host}:${server.port}/playlist.m3u8';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(finished.fileName, 'playlist.mp4');
      expect(
        finished.downloadedBytes,
        init.length + first.length + second.length,
      );
      expect(await File(p.join(tempDir.path, 'playlist.mp4')).readAsBytes(), [
        ...init,
        ...first,
        ...second,
      ]);
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads byte-range fragmented mp4 m3u8 playlists', () async {
    final init = <int>[
      0,
      0,
      0,
      24,
      0x66,
      0x74,
      0x79,
      0x70,
      ...utf8.encode('isom'),
      0,
      0,
      0,
      0,
      ...utf8.encode('isomiso6'),
    ];
    final first = [1, 2, 3, 4];
    final second = [5, 6, 7];
    final media = <int>[...init, ...first, ...second];
    final requestedRanges = <String>[];
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_byterange_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      switch (request.uri.path) {
        case '/playlist.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            )
            ..write('''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MAP:URI="media.mp4",BYTERANGE="${init.length}@0"
#EXTINF:1,
#EXT-X-BYTERANGE:${first.length}@${init.length}
media.mp4
#EXTINF:1,
#EXT-X-BYTERANGE:${second.length}
media.mp4
#EXT-X-ENDLIST
''');
        case '/media.mp4':
          final range = request.headers.value(HttpHeaders.rangeHeader);
          requestedRanges.add(range ?? '');
          final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range ?? '');
          if (match == null) {
            request.response.statusCode =
                HttpStatus.requestedRangeNotSatisfiable;
          } else {
            final start = int.parse(match.group(1)!);
            final end = int.parse(match.group(2)!);
            request.response
              ..statusCode = HttpStatus.partialContent
              ..headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes $start-$end/${media.length}',
              )
              ..add(media.sublist(start, end + 1));
          }
        default:
          request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    try {
      final source =
          'http://${server.address.host}:${server.port}/playlist.m3u8';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(finished.fileName, 'playlist.mp4');
      expect(finished.downloadedBytes, media.length);
      expect(await File(p.join(tempDir.path, 'playlist.mp4')).readAsBytes(), [
        ...init,
        ...first,
        ...second,
      ]);
      expect(
        requestedRanges,
        unorderedEquals([
          'bytes=0-${init.length - 1}',
          'bytes=${init.length}-${init.length + first.length - 1}',
          'bytes=${init.length + first.length}-${media.length - 1}',
        ]),
      );
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads MPEG-TS m3u8 playlists into fragmented mp4', () async {
    if (!await commandExists('ffmpeg')) {
      return;
    }
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_ts_test_',
    );
    final fixtureDir = Directory(p.join(tempDir.path, 'hls-ts'));
    await fixtureDir.create(recursive: true);
    final ffmpeg = await Process.run('ffmpeg', [
      '-hide_banner',
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc=size=160x90:rate=15',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=1000:sample_rate=44100',
      '-t',
      '1',
      '-shortest',
      '-c:v',
      'libx264',
      '-x264-params',
      'bframes=0',
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      '-b:a',
      '64k',
      '-f',
      'hls',
      '-hls_segment_type',
      'mpegts',
      '-hls_time',
      '1',
      '-hls_playlist_type',
      'vod',
      '-hls_segment_filename',
      p.join(fixtureDir.path, 'seg_%03d.ts'),
      p.join(fixtureDir.path, 'playlist.m3u8'),
    ]);
    expect(ffmpeg.exitCode, 0, reason: '${ffmpeg.stderr}');

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      final relative = request.uri.pathSegments.join('/');
      final file = File(p.join(fixtureDir.path, relative));
      if (await file.exists()) {
        request.response
          ..statusCode = HttpStatus.ok
          ..add(await file.readAsBytes());
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    try {
      final source =
          'http://${server.address.host}:${server.port}/playlist.m3u8';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      final output = File(p.join(tempDir.path, 'playlist.mp4'));
      final outputBytes = await output.readAsBytes();
      expect(finished.state, DownloadState.finished);
      expect(finished.fileName, 'playlist.mp4');
      expect(outputBytes.length, greaterThan(8));
      expect(String.fromCharCodes(outputBytes.sublist(4, 8)), 'ftyp');

      if (await commandExists('ffprobe')) {
        final ffprobe = await Process.run('ffprobe', [
          '-hide_banner',
          '-loglevel',
          'error',
          '-show_format',
          output.path,
        ]);
        expect(ffprobe.exitCode, 0, reason: '${ffprobe.stderr}');
      }
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads m3u8 segments concurrently and preserves order', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_parallel_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var activeSegments = 0;
    var maxActiveSegments = 0;
    final serverDone = server.listen((request) async {
      if (request.uri.path == '/playlist.m3u8') {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          )
          ..write('''
#EXTM3U
#EXT-X-VERSION:3
#EXTINF:1,
seg-1.ts
#EXTINF:1,
seg-2.ts
#EXTINF:1,
seg-3.ts
#EXTINF:1,
seg-4.ts
#EXTINF:1,
seg-5.ts
#EXTINF:1,
seg-6.ts
#EXT-X-ENDLIST
''');
      } else if (request.uri.path.startsWith('/seg-')) {
        final value = int.parse(
          request.uri.path.replaceFirst('/seg-', '').replaceFirst('.ts', ''),
        );
        activeSegments += 1;
        if (activeSegments > maxActiveSegments) {
          maxActiveSegments = activeSegments;
        }
        await Future<void>.delayed(const Duration(milliseconds: 60));
        request.response
          ..statusCode = HttpStatus.ok
          ..add([value]);
        activeSegments -= 1;
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    try {
      final source =
          'http://${server.address.host}:${server.port}/playlist.m3u8';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(
        task,
        threadCount: 3,
        onProgress: (_) {},
      );

      expect(finished.state, DownloadState.finished);
      expect(finished.downloadedBytes, 6);
      expect(maxActiveSegments, greaterThan(1));
      expect(maxActiveSegments, lessThanOrEqualTo(3));
      expect(await File(p.join(tempDir.path, 'playlist.mp4')).readAsBytes(), [
        1,
        2,
        3,
        4,
        5,
        6,
      ]);
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads m3u8 master playlists through the first variant', () async {
    final first = [10, 11, 12];
    final second = [13, 14];
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_master_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      switch (request.uri.path) {
        case '/master.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            )
            ..write('''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1280000,RESOLUTION=640x360
variants/low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2560000,RESOLUTION=1280x720
variants/high.m3u8
''');
        case '/variants/low.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..write('''
#EXTM3U
#EXT-X-VERSION:3
#EXTINF:1,
../low-1.ts
#EXTINF:1,
../low-2.ts
#EXT-X-ENDLIST
''');
        case '/low-1.ts':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(first);
        case '/low-2.ts':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(second);
        default:
          request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    try {
      final source = 'http://${server.address.host}:${server.port}/master.m3u8';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(finished.downloadedBytes, first.length + second.length);
      expect(await File(p.join(tempDir.path, 'master.mp4')).readAsBytes(), [
        ...first,
        ...second,
      ]);
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads a selected HLS master variant and keeps TS output', () async {
    final high = [21, 22, 23];
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_variant_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      switch (request.uri.path) {
        case '/master.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..write('''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1280000
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2560000
high.m3u8
''');
        case '/high.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..write('#EXTM3U\n#EXTINF:1,\nhigh.ts\n#EXT-X-ENDLIST\n');
        case '/high.ts':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(high);
        default:
          request.response.statusCode = HttpStatus.internalServerError;
      }
      await request.response.close();
    });

    try {
      final task = DownloadTask.create(
        source: 'http://${server.address.host}:${server.port}/master.m3u8',
        outputFolder: tempDir.path,
        hlsVariantIndex: 1,
        hlsKeepTransportStream: true,
      );
      final finished = await MobileDownloadRunner().download(
        task,
        onProgress: (_) {},
      );
      expect(finished.state, DownloadState.finished);
      expect(finished.fileName, 'master.ts');
      expect(await File(p.join(tempDir.path, 'master.ts')).readAsBytes(), high);
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads AES-128 encrypted m3u8 playlists', () async {
    final key = Uint8List.fromList(utf8Bytes('0123456789abcdef'));
    final firstIv = Uint8List.fromList([
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      7,
    ]);
    final secondPlain = utf8Bytes('second clear transport stream chunk');
    final firstPlain = utf8Bytes('first clear transport chunk');
    final firstEncrypted = _encryptAes128Cbc(
      Uint8List.fromList(firstPlain),
      key,
      firstIv,
    );
    final secondEncrypted = _encryptAes128Cbc(
      Uint8List.fromList(secondPlain),
      key,
      _sequenceIv(8),
    );
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_hls_aes_test_',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverDone = server.listen((request) async {
      switch (request.uri.path) {
        case '/playlist.m3u8':
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            )
            ..write('''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-MEDIA-SEQUENCE:7
#EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x00000000000000000000000000000007
#EXTINF:1,
seg-1.ts
#EXT-X-KEY:METHOD=AES-128,URI="key.bin"
#EXTINF:1,
seg-2.ts
#EXT-X-ENDLIST
''');
        case '/key.bin':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(key);
        case '/seg-1.ts':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(firstEncrypted);
        case '/seg-2.ts':
          request.response
            ..statusCode = HttpStatus.ok
            ..add(secondEncrypted);
        default:
          request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    try {
      final source =
          'http://${server.address.host}:${server.port}/playlist.m3u8';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(finished.downloadedBytes, firstPlain.length + secondPlain.length);
      expect(await File(p.join(tempDir.path, 'playlist.mp4')).readAsBytes(), [
        ...firstPlain,
        ...secondPlain,
      ]);
    } finally {
      await server.close(force: true);
      await serverDone.cancel();
      await tempDir.delete(recursive: true);
    }
  });

  test('downloads FTP files without trusting unowned partial files', () async {
    final payload = utf8Bytes('ftp-payload-data');
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_ftp_test_',
    );
    final ftpServer = await _TestFtpServer.start(payload);

    try {
      final source =
          'ftp://user:pass@${ftpServer.host}:${ftpServer.port}/pub/file.bin';
      final task = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
      );
      final runner = MobileDownloadRunner();

      final finished = await runner.download(task, onProgress: (_) {});
      expect(finished.state, DownloadState.finished);
      expect(finished.downloadedBytes, payload.length);
      expect(
        await File(p.join(tempDir.path, 'file.bin')).readAsBytes(),
        payload,
      );

      final resumedTask = DownloadTask.create(
        source: source,
        outputFolder: tempDir.path,
        fileName: 'resume.bin',
      );
      await File(
        p.join(tempDir.path, 'resume.bin'),
      ).writeAsBytes(payload.take(3).toList());

      await expectLater(
        runner.download(resumedTask, onProgress: (_) {}),
        throwsA(isA<FileSystemException>()),
      );
      expect(ftpServer.restOffsets, isEmpty);
      expect(
        await File(p.join(tempDir.path, 'resume.bin')).readAsBytes(),
        payload.take(3).toList(),
      );
    } finally {
      await ftpServer.close();
      await tempDir.delete(recursive: true);
    }
  });

  test('does not mark a truncated FTP transfer as finished', () async {
    final payload = utf8Bytes('ftp-payload-data');
    final tempDir = await Directory.systemTemp.createTemp(
      'fluxdown_mobile_ftp_truncated_test_',
    );
    final ftpServer = await _TestFtpServer.start(payload, truncateTo: 4);

    try {
      final task = DownloadTask.create(
        source:
            'ftp://user:pass@${ftpServer.host}:${ftpServer.port}/pub/file.bin',
        outputFolder: tempDir.path,
      );

      await expectLater(
        MobileDownloadRunner().download(task, onProgress: (_) {}),
        throwsA(
          isA<IncompleteTransferException>()
              .having((error) => error.expectedBytes, 'expectedBytes', 16)
              .having((error) => error.actualBytes, 'actualBytes', 4),
        ),
      );
      expect(await File(p.join(tempDir.path, 'file.bin')).exists(), isFalse);
    } finally {
      await ftpServer.close();
      await tempDir.delete(recursive: true);
    }
  });
}

class _FailingAddStore extends TaskStore {
  _FailingAddStore(Directory directory) : super(baseDirectory: directory);
  bool fail = true;
  @override
  Future<void> save(
    List<DownloadTask> tasks, {
    Map<String, int> deletedTaskIds = const {},
  }) async {
    if (fail) throw const FileSystemException('disk full');
    await super.save(tasks, deletedTaskIds: deletedTaskIds);
  }
}

class _DelayedCredentialVault implements MobileCredentialVault {
  final started = Completer<void>();
  final result = Completer<MobileCredential?>();
  @override
  Future<MobileCredential?> getCredential(String reference) {
    started.complete();
    return result.future;
  }

  @override
  Future<void> setCredential(
    String reference,
    MobileCredential credential,
  ) async {}
  @override
  Future<void> deleteCredential(String reference) async {}
}

class _FakeMobileCredentialVault implements MobileCredentialVault {
  _FakeMobileCredentialVault(this.values);

  final Map<String, MobileCredential> values;

  @override
  Future<void> setCredential(
    String reference,
    MobileCredential credential,
  ) async {
    values[reference] = credential;
  }

  @override
  Future<MobileCredential?> getCredential(String reference) async =>
      values[reference];

  @override
  Future<void> deleteCredential(String reference) async {
    values.remove(reference);
  }
}

class _FakeMobileDownloadRunner extends MobileDownloadRunner {
  var active = 0;
  var maxActive = 0;
  final speedLimitKbpsValues = <int>[];
  final threadCountValues = <int>[];
  String? lastSource;
  MobileCredential? lastSftpCredential;

  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    lastSource = task.source;
    lastSftpCredential = sftpCredential;
    speedLimitKbpsValues.add(speedLimitKbps);
    threadCountValues.add(threadCount);
    active += 1;
    if (active > maxActive) {
      maxActive = active;
    }

    try {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final progress = task.copyWith(
        state: DownloadState.running,
        downloadedBytes: 8,
        totalBytes: 8,
        clearError: true,
      );
      await onProgress(progress);
      return progress.copyWith(state: DownloadState.finished);
    } finally {
      active -= 1;
    }
  }
}

class _FlakyMobileDownloadRunner extends MobileDownloadRunner {
  _FlakyMobileDownloadRunner({required this.failuresBeforeSuccess});

  var failuresBeforeSuccess = 0;
  var attempts = 0;

  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    attempts += 1;
    if (failuresBeforeSuccess > 0) {
      failuresBeforeSuccess -= 1;
      throw const SocketException('temporary failure');
    }

    final progress = task.copyWith(
      state: DownloadState.running,
      downloadedBytes: 8,
      totalBytes: 8,
      clearError: true,
    );
    await onProgress(progress);
    return progress.copyWith(state: DownloadState.finished);
  }
}

class _ThrowingMobileDownloadRunner extends MobileDownloadRunner {
  _ThrowingMobileDownloadRunner(this.error);

  final Object error;
  var attempts = 0;

  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    attempts += 1;
    throw error;
  }
}

class _CancellableMobileDownloadRunner extends MobileDownloadRunner {
  final started = Completer<void>();
  final cancelled = Completer<void>();

  @override
  void cancel(String taskId) {
    if (!cancelled.isCompleted) {
      cancelled.complete();
    }
  }

  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    if (!started.isCompleted) {
      started.complete();
    }
    await onProgress(
      task.copyWith(
        state: DownloadState.running,
        downloadedBytes: 4,
        totalBytes: 8,
        clearError: true,
      ),
    );
    await cancelled.future;
    throw const DownloadCancelled();
  }
}

class _LateResultAfterPauseMobileDownloadRunner extends MobileDownloadRunner {
  final started = Completer<void>();
  final _cancelled = Completer<void>();

  @override
  void cancel(String taskId) {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
  }

  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    final firstProgress = task.copyWith(
      state: DownloadState.running,
      downloadedBytes: 4,
      totalBytes: 8,
      clearError: true,
    );
    await onProgress(firstProgress);
    started.complete();
    await _cancelled.future;

    final lateProgress = firstProgress.copyWith(
      downloadedBytes: 8,
      totalBytes: 8,
    );
    await onProgress(lateProgress);
    return lateProgress.copyWith(state: DownloadState.finished);
  }
}

class _ResumeAfterPauseMobileDownloadRunner extends MobileDownloadRunner {
  final firstStarted = Completer<void>();
  final secondStarted = Completer<void>();
  final secondFinished = Completer<void>();
  final _cancelled = Completer<void>();
  var attempts = 0;

  @override
  void cancel(String taskId) {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
  }

  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    attempts += 1;
    if (attempts == 1) {
      firstStarted.complete();
      await onProgress(
        task.copyWith(
          state: DownloadState.running,
          downloadedBytes: 4,
          totalBytes: 8,
          clearError: true,
        ),
      );
      await _cancelled.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      throw const DownloadCancelled();
    }

    secondStarted.complete();
    final progress = task.copyWith(
      state: DownloadState.running,
      downloadedBytes: 8,
      totalBytes: 8,
      clearError: true,
    );
    await onProgress(progress);
    final finished = progress.copyWith(state: DownloadState.finished);
    secondFinished.complete();
    return finished;
  }
}

class _PauseThenFinishMobileDownloadRunner extends MobileDownloadRunner {
  final firstStarted = Completer<void>();
  final _firstCancelled = Completer<void>();
  final startedSources = <String>[];
  var _attempt = 0;

  @override
  void cancel(String taskId) {
    if (!_firstCancelled.isCompleted) {
      _firstCancelled.complete();
    }
  }

  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = defaultDownloadThreadCount,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask task) onProgress,
  }) async {
    _attempt += 1;
    startedSources.add(task.source);
    if (_attempt == 1) {
      firstStarted.complete();
      await onProgress(
        task.copyWith(
          state: DownloadState.running,
          downloadedBytes: 4,
          totalBytes: 8,
          clearError: true,
        ),
      );
      await _firstCancelled.future;
      throw const DownloadCancelled();
    }

    final progress = task.copyWith(
      state: DownloadState.running,
      downloadedBytes: 8,
      totalBytes: 8,
      clearError: true,
    );
    await onProgress(progress);
    return progress.copyWith(state: DownloadState.finished);
  }
}

List<int> utf8Bytes(String value) => value.codeUnits;

Future<bool> commandExists(String command) async {
  final result = await Process.run('/usr/bin/env', ['which', command]);
  return result.exitCode == 0;
}

Uint8List _encryptAes128Cbc(Uint8List plaintext, Uint8List key, Uint8List iv) {
  final cipher = PaddedBlockCipher('AES/CBC/PKCS7')
    ..init(
      true,
      PaddedBlockCipherParameters<ParametersWithIV<KeyParameter>, Null>(
        ParametersWithIV<KeyParameter>(KeyParameter(key), iv),
        null,
      ),
    );
  return cipher.process(plaintext);
}

Uint8List _sequenceIv(int sequence) {
  final iv = Uint8List(16);
  final byteData = ByteData.view(iv.buffer);
  byteData.setUint64(8, sequence);
  return iv;
}

class _TestFtpServer {
  _TestFtpServer._(this._server, this.payload, this.truncateTo);

  final ServerSocket _server;
  final List<int> payload;
  final int? truncateTo;
  final restOffsets = <int>[];

  String get host => _server.address.host;
  int get port => _server.port;

  static Future<_TestFtpServer> start(
    List<int> payload, {
    int? truncateTo,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final ftp = _TestFtpServer._(server, payload, truncateTo);
    server.listen(ftp._handleControlClient);
    return ftp;
  }

  Future<void> close() async {
    await _server.close();
  }

  void _handleControlClient(Socket control) {
    var restOffset = 0;
    ServerSocket? passiveServer;
    control.write('220 FluxDown test FTP\r\n');
    utf8.decoder.bind(control).transform(const LineSplitter()).listen((
      line,
    ) async {
      final command = line.trim();
      if (command.startsWith('USER ')) {
        control.write('331 Password required\r\n');
      } else if (command.startsWith('PASS ')) {
        control.write('230 Logged in\r\n');
      } else if (command == 'TYPE I') {
        control.write('200 Type set\r\n');
      } else if (command.startsWith('SIZE ')) {
        control.write('213 ${payload.length}\r\n');
      } else if (command.startsWith('REST ')) {
        restOffset = int.parse(command.substring(5));
        restOffsets.add(restOffset);
        control.write('350 Restarting at $restOffset\r\n');
      } else if (command == 'EPSV') {
        passiveServer = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        control.write(
          '229 Entering Extended Passive Mode (|||${passiveServer!.port}|)\r\n',
        );
      } else if (command == 'PASV') {
        passiveServer = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final p1 = passiveServer!.port ~/ 256;
        final p2 = passiveServer!.port % 256;
        control.write('227 Entering Passive Mode (127,0,0,1,$p1,$p2)\r\n');
      } else if (command.startsWith('RETR ')) {
        final data = await passiveServer!.first;
        control.write('150 Opening data connection\r\n');
        final remaining = payload.sublist(restOffset);
        data.add(
          truncateTo == null ? remaining : remaining.take(truncateTo!).toList(),
        );
        await data.flush();
        await data.close();
        await passiveServer!.close();
        passiveServer = null;
        restOffset = 0;
        control.write('226 Transfer complete\r\n');
      } else if (command == 'QUIT') {
        control.write('221 Bye\r\n');
        await control.flush();
        await control.close();
      } else {
        control.write('502 Command not implemented\r\n');
      }
    });
  }
}
