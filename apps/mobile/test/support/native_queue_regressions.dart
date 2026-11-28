import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/mobile_hls_finalizer.dart';
import 'package:fluxdown_mobile/src/mobile_credential_store.dart';
import 'package:fluxdown_mobile/src/mobile_downloader.dart';
import 'package:fluxdown_mobile/src/mobile_torrent.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';
import 'package:pointycastle/digests/sha256.dart';

const nativeLibrary = String.fromEnvironment('FLUXDOWN_FFI_TEST_LIBRARY');
const fixtureBase = String.fromEnvironment('FLUXDOWN_FIXTURE_BASE');

String digestBytes(List<int> bytes) => SHA256Digest()
    .process(Uint8List.fromList(bytes))
    .map((value) => value.toRadixString(16).padLeft(2, '0'))
    .join();

void nativeQueueRegressions() {
  late Directory directory;
  late TaskStore store;
  late RustQueueBackend backend;
  DownloadController controller({
    MobileHlsFinalizer? finalizer,
    String? knownHosts,
  }) => DownloadController(
    store: store,
    rustBackend: backend,
    hlsFinalizer: finalizer,
    sftpKnownHosts: knownHosts,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'fluxdown-native-regression-',
    );
    store = TaskStore(baseDirectory: directory);
    backend = RustQueueBackend(
      core: FluxDownCoreFfi.open(
        libraryPath: nativeLibrary.isEmpty ? null : nativeLibrary,
      ),
      storePath: '${directory.path}/rust-queue.json',
    );
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test(
    'legacy Torrent and Magnet survive migration restart native fallback and deletion',
    () async {
      final legacy =
          [
                'https://fixture.test/old.torrent',
                'magnet:?xt=urn:btih:0123456789012345678901234567890123456789',
              ]
              .map(
                (source) => DownloadTask.create(
                  source: source,
                  outputFolder: directory.path,
                ).copyWith(state: DownloadState.paused),
              )
              .toList();
      await store.save(legacy);
      final first = controller();
      await first.load();
      expect(
        first.tasks.map((task) => task.id),
        unorderedEquals(legacy.map((task) => task.id)),
      );
      expect(backend.list(), isEmpty);
      final second = controller();
      await second.load();
      expect(second.tasks.length, 2);
      // 作者: long
      // Native 不可用也要合并 Flutter 例外任务；删除 tombstone 必须跨下一次启动保留。
      final fallback = DownloadController(
        store: store,
        rustQueuePath: backend.storePath,
      );
      await fallback.load();
      expect(fallback.tasks.length, 2);
      await second.remove(legacy.first.id);
      final third = controller();
      await third.load();
      expect(third.tasks.single.id, legacy.last.id);
      expect(
        (await store.loadSnapshot()).deletedTaskIds,
        contains(legacy.first.id),
      );
    },
  );

  test(
    'native legacy torrent orphan without metadata is retained in exception projection',
    () async {
      backend.core.queueUpsert(backend.storePath, {
        'taskId': 'legacy-native',
        'source': 'https://fixture.test/old.torrent',
        'outputDir': directory.path,
        'fileName': 'old.torrent',
        'state': 'paused',
      });
      await controller().load();
      expect((await store.load()).single.id, 'legacy-native');
      final restored = controller();
      await restored.load();
      expect(restored.tasks.single.id, 'legacy-native');
    },
  );

  test(
    'without native binding newer Rust completion beats stale Flutter duplicate',
    () async {
      final old = DownloadTask.create(
        source: 'https://fixture.test/file.bin',
        outputFolder: directory.path,
      ).copyWith(state: DownloadState.running, updatedAt: DateTime.utc(2020));
      await store.save([old]);
      backend.upsertTasks([
        old.copyWith(
          state: DownloadState.finished,
          downloadedBytes: 99,
          totalBytes: 99,
          finishedAt: DateTime.utc(2021),
          updatedAt: DateTime.utc(2021),
        ),
      ]);
      final fallback = DownloadController(
        store: store,
        rustQueuePath: backend.storePath,
      );
      await fallback.load();
      expect(fallback.tasks.single.state, DownloadState.finished);
      expect(fallback.tasks.single.downloadedBytes, 99);
    },
  );

  test(
    'real Rust HTTP pauses after bytes arrive and resumes Range after controller restart',
    () async {
      final bytes = List<int>.generate(512 * 1024, (index) => index % 251);
      final ranges = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        try {
          final range = request.headers.value(HttpHeaders.rangeHeader);
          final start = range == null
              ? 0
              : int.parse(range.substring(6).split('-').first);
          if (range != null) ranges.add(range);
          request.response.contentLength = bytes.length - start;
          request.response.headers.set(HttpHeaders.etagHeader, '"fixture-v1"');
          if (range != null) {
            request.response.statusCode = HttpStatus.partialContent;
            request.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-${bytes.length - 1}/${bytes.length}',
            );
          }
          for (var at = start; at < bytes.length; at += 4096) {
            request.response.add(
              bytes.sublist(at, (at + 4096).clamp(0, bytes.length)),
            );
            await request.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          await request.response.close();
        } on Object {
          /* 作者: long。暂停会主动断开本次测试传输。 */
        }
      });
      try {
        final first = controller();
        await first.load();
        final task = await first.add(
          source: 'http://127.0.0.1:${server.port}/payload.bin',
          outputFolder: directory.path,
          expectedSha256: digestBytes(bytes),
        );
        final running = first.start(task.id, threadCount: 1, maxRetries: 0);
        await waitUntil(() => first.tasks.single.downloadedBytes > 0);
        await first.pause(task.id);
        await running;
        expect(first.tasks.single.state, DownloadState.paused);
        expect(first.tasks.single.downloadedBytes, lessThan(bytes.length));
        final second = controller();
        await second.load();
        expect(second.tasks.single.state, DownloadState.paused);
        await second.start(task.id, threadCount: 1, maxRetries: 0);
        expect(second.tasks.single.state, DownloadState.finished);
        expect(ranges, isNotEmpty);
        expect(
          await File('${directory.path}/payload.bin').readAsBytes(),
          bytes,
        );
      } finally {
        await server.close(force: true);
        await subscription.cancel();
      }
    },
  );

  test(
    'mixed queue runs HTTP in Rust and leaves private-key SFTP to Dart',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        request.response.contentLength = 4;
        if (request.method != 'HEAD') request.response.write('real');
        await request.response.close();
      });
      final dartRunner = _PrivateKeyRunner();
      final mixed = DownloadController(
        store: store,
        rustBackend: backend,
        runner: dartRunner,
        credentialVault: _PrivateKeyVault(),
      );
      try {
        await mixed.load();
        final private = await mixed.add(
          source: 'sftp://127.0.0.1:1/private.bin',
          outputFolder: directory.path,
          credentialRef: 'private',
        );
        final http = await mixed.add(
          source: 'http://127.0.0.1:${server.port}/actual.bin',
          outputFolder: directory.path,
        );
        final report = await mixed.runQueued(
          concurrency: 2,
          threadCount: 1,
          maxRetries: 0,
        );
        expect(report.finished, 2);
        expect(dartRunner.ids, [private.id]);
        expect(
          backend.list().firstWhere((task) => task.id == private.id).state,
          'finished',
        );
        final restored = DownloadController(
          store: store,
          rustBackend: backend,
          credentialVault: _PrivateKeyVault(),
        );
        await restored.load();
        expect(
          restored.tasks.firstWhere((task) => task.id == private.id).state,
          DownloadState.finished,
        );
        expect(
          mixed.tasks.firstWhere((task) => task.id == http.id).state,
          DownloadState.finished,
        );
        expect(
          await File('${directory.path}/actual.bin').readAsString(),
          'real',
        );
      } finally {
        await server.close(force: true);
        await subscription.cancel();
      }
    },
  );

  test(
    'pending media survives restart pause late remux result and retry without network',
    () async {
      final output = Uint8List.fromList([
        0,
        0,
        0,
        24,
        ...ascii.encode('ftypisom'),
        0,
        0,
        0,
        0,
        ...ascii.encode('isomiso6'),
      ]);
      final task =
          DownloadTask.create(
            source: 'https://unreachable.invalid/video.m3u8',
            outputFolder: directory.path,
            fileName: 'video.ts',
            expectedSha256: digestBytes(output),
          ).copyWith(
            state: DownloadState.paused,
            hlsPendingFinalize: true,
            downloadedBytes: 32,
          );
      await File(
        '${directory.path}/video.ts',
      ).writeAsBytes(List.filled(32, 0x47));
      backend.upsertTasks([task]);
      final entered = Completer<void>();
      final release = Completer<void>();
      final first = controller(
        finalizer: MobileHlsFinalizer(
          remux: (source, target, id) async {
            entered.complete();
            await release.future;
            await target.writeAsBytes(output);
          },
        ),
      );
      await first.load();
      final running = first.start(task.id);
      await entered.future;
      expect(first.tasks.single.state, DownloadState.running);
      expect(first.tasks.single.finishedAt, isNull);
      await first.pause(task.id);
      release.complete();
      await running;
      expect(first.tasks.single.state, DownloadState.paused);
      expect(await File('${directory.path}/video.mp4').exists(), isFalse);
      final second = controller(
        finalizer: MobileHlsFinalizer(
          remux: (source, target, id) async {
            await target.writeAsBytes(output);
          },
        ),
      );
      await second.load();
      expect(second.tasks.single.hlsPendingFinalize, isTrue);
      await second.start(task.id);
      expect(second.tasks.single.state, DownloadState.finished);
      expect(second.tasks.single.hlsPendingFinalize, isFalse);
      expect(second.tasks.single.fileName, 'video.mp4');
      expect(await File('${directory.path}/video.ts').exists(), isFalse);
      final third = controller();
      await third.load();
      expect(third.tasks.single.state, DownloadState.finished);
    },
  );

  test(
    'real SFTP controller enforces correct wrong and cleared host fingerprints for both run entries',
    () async {
      final config = await fixtureConfig();
      final good = config['knownHosts'] as String;
      final bad = config['wrongKnownHosts'] as String;
      final active = controller(knownHosts: good);
      await active.load();
      final task = await active.add(
        source: config['sftpUrl'] as String,
        outputFolder: directory.path,
        fileName: 'accepted.bin',
      );
      await active.start(task.id, maxRetries: 0);
      expect(
        active.tasks.first.state,
        DownloadState.finished,
        reason: active.tasks.first.error,
      );
      expect(
        digestBytes(await File('${directory.path}/accepted.bin').readAsBytes()),
        config['sftpSha256'],
      );
      active.setSftpKnownHosts(bad);
      final rejected = await active.add(
        source: config['sftpUrl'] as String,
        outputFolder: directory.path,
        fileName: 'rejected.bin',
      );
      await active.runQueued(concurrency: 1, maxRetries: 0);
      expect(
        active.tasks.firstWhere((task) => task.id == rejected.id).state,
        DownloadState.failed,
      );
      expect(
        active.tasks.firstWhere((task) => task.id == rejected.id).error,
        contains('主机'),
      );
      expect(await File('${directory.path}/rejected.bin').exists(), isFalse);
      active.setSftpKnownHosts(null);
      final clear = await active.add(
        source: config['sftpUrl'] as String,
        outputFolder: directory.path,
        fileName: 'cleared.bin',
      );
      await active.start(clear.id, maxRetries: 0);
      expect(
        active.tasks.firstWhere((task) => task.id == clear.id).state,
        DownloadState.finished,
      );
      final queue = await File(backend.storePath).readAsString();
      expect(queue, isNot(contains(good.trim())));
      expect(queue, isNot(contains('.connection-policy')));
    },
    skip: fixtureBase.isEmpty ? 'requires FLUXDOWN_FIXTURE_BASE' : false,
  );

  test(
    'real Rust TS HLS finishes as playable MP4 and wrong final hash remains failed',
    () async {
      final active = controller();
      await active.load();
      final task = await active.add(
        source: '$fixtureBase/hls/playlist.m3u8',
        outputFolder: directory.path,
        fileName: 'video.mp4',
      );
      final report = await active.runQueued(concurrency: 1, maxRetries: 0);
      final finished = active.tasks.single;
      expect(report.finished, 1);
      expect(finished.state, DownloadState.finished, reason: finished.error);
      expect(finished.fileName, 'video.mp4');
      expect(finished.hlsPendingFinalize, isFalse);
      expect(finished.finishedAt, isNotNull);
      final bytes = await File('${directory.path}/video.mp4').readAsBytes();
      expect(ascii.decode(bytes.sublist(4, 8)), 'ftyp');
      await uploadEvidence('remux-${Platform.operatingSystem}.mp4', bytes);
      final restored = controller();
      await restored.load();
      expect(restored.tasks.single.id, task.id);
      expect(restored.tasks.single.state, DownloadState.finished);
      final wrong = await restored.add(
        source: '$fixtureBase/hls/playlist.m3u8',
        outputFolder: directory.path,
        fileName: 'bad-hash.mp4',
        expectedSha256: List.filled(64, '0').join(),
      );
      await restored.start(wrong.id, maxRetries: 0);
      final failed = restored.tasks.firstWhere((task) => task.id == wrong.id);
      expect(failed.state, DownloadState.failed);
      expect(failed.hlsPendingFinalize, isTrue);
      expect(failed.error, contains('SHA-256'));
      final afterFailureRestart = controller();
      await afterFailureRestart.load();
      expect(
        afterFailureRestart.tasks
            .firstWhere((task) => task.id == wrong.id)
            .state,
        DownloadState.failed,
      );
      expect(
        afterFailureRestart.tasks
            .firstWhere((task) => task.id == wrong.id)
            .error,
        contains('SHA-256'),
      );
      expect(await File('${directory.path}/bad-hash.mp4').exists(), isFalse);
    },
    skip: fixtureBase.isEmpty ? 'requires FLUXDOWN_FIXTURE_BASE' : false,
  );
}

class _PrivateKeyVault implements MobileCredentialVault {
  @override
  Future<MobileCredential?> getCredential(String reference) async =>
      const MobileCredential.privateKey(
        username: 'fixture',
        privateKeyPem: 'test-only-key',
      );
  @override
  Future<void> setCredential(
    String reference,
    MobileCredential credential,
  ) async {}
  @override
  Future<void> deleteCredential(String reference) async {}
}

class _PrivateKeyRunner extends MobileDownloadRunner {
  final ids = <String>[];
  @override
  Future<DownloadTask> download(
    DownloadTask task, {
    int speedLimitKbps = 0,
    int threadCount = 16,
    MobileCredential? sftpCredential,
    TorrentMetadataSelector? onTorrentMetadata,
    required FutureOr<void> Function(DownloadTask) onProgress,
  }) async {
    expect(sftpCredential?.usesPrivateKey, isTrue);
    ids.add(task.id);
    for (var bytes = 1; bytes <= 3; bytes++) {
      await onProgress(
        task.copyWith(
          state: DownloadState.running,
          downloadedBytes: bytes,
          totalBytes: 4,
        ),
      );
    }
    return task.copyWith(
      state: DownloadState.finished,
      downloadedBytes: 4,
      totalBytes: 4,
    );
  }
}

Future<void> waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('waiting for real transfer progress');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

Future<Map<String, dynamic>> fixtureConfig() async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse('$fixtureBase/config'));
    final response = await request.close();
    return jsonDecode(await response.transform(utf8.decoder).join())
        as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<void> uploadEvidence(String name, List<int> bytes) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(
      Uri.parse('$fixtureBase/evidence/$name'),
    );
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close();
    expect(response.statusCode, 200);
    await response.drain<void>();
  } finally {
    client.close(force: true);
  }
}
