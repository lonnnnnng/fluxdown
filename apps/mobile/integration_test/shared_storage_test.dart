import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:integration_test/integration_test.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/output_file_lock.dart';
import 'package:fluxdown_mobile/src/safe_download_output.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'public storage retains Rust Dart exclusion and downloads after releasing lock',
    (tester) async {
      const root = String.fromEnvironment('FLUXDOWN_SHARED_TEST_DIRECTORY');
      expect(root, isNotEmpty);
      expect(
        await const MethodChannel(
          'dev.fluxdown.mobile/storage',
        ).invokeMethod<bool>('requestStorageAccess'),
        isTrue,
      );
      final directory = await Directory(root).createTemp('.shared-output-');
      final queue = await Directory.systemTemp.createTemp(
        'fluxdown-shared-queue-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        request.response.contentLength = 4;
        request.response.write('DONE');
        await request.response.close();
      });
      try {
        final owner = File('${directory.path}/probe-owner');
        await owner.writeAsString('owner');
        final lock = await OutputFileLock.acquire(owner);
        try {
          await expectLater(
            OutputFileLock.acquire(owner),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          await lock.close();
        }
        await (await OutputFileLock.acquire(owner)).close();
        final task = DownloadTask.create(
          source: 'http://127.0.0.1:${server.port}/shared.bin',
          outputFolder: directory.path,
        );
        final held = await SafeDownloadOutput.claim(task);
        final backend = RustQueueBackend(
          core: FluxDownCoreFfi.open(),
          storePath: '${queue.path}/rust-queue.json',
        );
        backend.upsertTasks([task]);
        try {
          await held.staging.writeAsString('KEEP');
          await held.publish();
          await backend.runQueued(retryAttempts: 0);
          expect(backend.list().single.state, 'failed');
          expect(backend.list().single.error, contains('被其他任务占用'));
          expect(await held.target.readAsString(), 'KEEP');
        } finally {
          await held.close();
        }
        // 作者: long。释放跨引擎输出锁后必须真正传输成功，不能把“不覆盖哨兵”误判成公共目录可用。
        final controller = DownloadController(
          store: TaskStore(baseDirectory: queue),
          rustBackend: backend,
        );
        await controller.load();
        await controller.start(task.id, maxRetries: 0, threadCount: 1);
        expect(
          controller.tasks.single.state,
          DownloadState.finished,
          reason: controller.tasks.single.error,
        );
        expect(
          await File('${directory.path}/shared.bin').readAsString(),
          'DONE',
        );
      } finally {
        await server.close(force: true);
        await subscription.cancel();
        await directory.delete(recursive: true);
        await queue.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
