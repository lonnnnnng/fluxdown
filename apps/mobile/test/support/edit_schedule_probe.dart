import 'dart:io';
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';

Future<void> verifyEditedScheduledDownload(FluxDownCoreFfi core) async {
  final root = await Directory.systemTemp.createTemp('fluxdown-edit-schedule-');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final sources = <String>[];
  final longStarted = Completer<void>();
  final payload = List<int>.generate(4096, (index) => index % 251);
  final subscription = server.listen((request) async {
    sources.add(request.uri.path);
    request.response.headers.set('ETag', '"scheduled-v1"');
    if (request.uri.path == '/long.bin') {
      request.response.contentLength = 1024 * 1024;
      if (request.method == 'HEAD') {
        await request.response.close();
        return;
      }
      if (!longStarted.isCompleted) longStarted.complete();
      try {
        for (var i = 0; i < 1024; i++) {
          request.response.add(List.filled(1024, 1));
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      } catch (_) {
        /* 作者: long。暂停长任务后连接被关闭，预期不会继续发送。 */
      }
      return;
    }
    request.response.contentLength = payload.length;
    if (request.method != 'HEAD') request.response.add(payload);
    await request.response.close();
  });
  final nativePath = '${root.path}/native.json';
  final backend = RustQueueBackend(core: core, storePath: nativePath);
  final controller = DownloadController(
    store: TaskStore(baseDirectory: root),
    rustBackend: backend,
  );
  try {
    await controller.load();
    final task = await controller.add(
      source: 'http://127.0.0.1:${server.port}/old.bin',
      outputFolder: root.path,
      fileName: 'saved.bin',
      scheduledAt: DateTime.now().add(const Duration(hours: 1)),
    );
    expect(
      (await controller.runQueued(threadCount: 1, maxRetries: 0)).started,
      0,
    );
    expect(sources, isEmpty);
    await controller.pause(task.id);
    final paused = controller.tasks.single;
    final at = DateTime.fromMillisecondsSinceEpoch(
      DateTime.now().millisecondsSinceEpoch + 2000,
      isUtc: true,
    );
    await controller.editTask(
      paused,
      source: 'http://127.0.0.1:${server.port}/new.bin',
      fileName: 'saved.bin',
      outputFolder: root.path,
      scheduledAt: at,
    );
    expect(controller.tasks.single.state, DownloadState.queued);
    expect(controller.tasks.single.scheduledAt, at);
    expect(controller.tasks.single.outputOwner, isNull);
    await expectLater(
      controller.editTask(
        paused,
        source: paused.source,
        fileName: 'saved.bin',
        outputFolder: root.path,
      ),
      throwsA(isA<FluxDownCoreException>()),
    );
    final saved = core.queueList(nativePath).single;
    expect(saved.scheduledAt, at);
    expect(
      saved.toDownloadTask()!.toJson()['scheduledAt'],
      at.toIso8601String(),
    );
    expect(
      (await controller.runQueued(threadCount: 1, maxRetries: 0)).started,
      0,
    );
    expect(sources, isEmpty);
    await Future<void>.delayed(
      at.difference(DateTime.now()).isNegative
          ? Duration.zero
          : at.difference(DateTime.now()).abs() +
                const Duration(milliseconds: 100),
    );
    final report = await controller.runQueued(threadCount: 1, maxRetries: 0);
    expect(report.finished, 1, reason: controller.tasks.single.error);
    expect(sources.every((value) => value == '/new.bin'), isTrue);
    expect(await File('${root.path}/saved.bin').readAsBytes(), payload);
    expect(controller.tasks.single.scheduledAt, isNull);
    final backup = await controller.exportBackup();
    expect(backup, isNotEmpty);
    final future = await controller.add(
      source: 'http://127.0.0.1:${server.port}/paused.bin',
      outputFolder: root.path,
      scheduledAt: DateTime.now().add(const Duration(milliseconds: 300)),
    );
    await controller.pause(future.id);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(
      (await controller.runQueued(threadCount: 1, maxRetries: 0)).started,
      0,
    );
    expect(sources, isNot(contains('/paused.bin')));
    await controller.start(
      future.id,
      concurrency: 2,
      threadCount: 1,
      maxRetries: 0,
    );
    expect(
      controller.tasks.firstWhere((task) => task.id == future.id).state,
      DownloadState.finished,
    );
    final immediate = await controller.add(
      source: 'http://127.0.0.1:${server.port}/manual.bin',
      outputFolder: root.path,
      scheduledAt: DateTime.now().add(const Duration(hours: 1)),
    );
    await controller.start(
      immediate.id,
      concurrency: 2,
      threadCount: 1,
      maxRetries: 0,
    );
    expect(
      controller.tasks.firstWhere((task) => task.id == immediate.id).state,
      DownloadState.finished,
    );
    final long = await controller.add(
      source: 'http://127.0.0.1:${server.port}/long.bin',
      outputFolder: root.path,
    );
    final running = controller.runQueued(
      concurrency: 2,
      threadCount: 1,
      maxRetries: 0,
    );
    await longStarted.future.timeout(const Duration(seconds: 10));
    final parallel = await controller.add(
      source: 'http://127.0.0.1:${server.port}/parallel.bin',
      outputFolder: root.path,
      scheduledAt: DateTime.now().add(const Duration(milliseconds: 400)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await controller
        .start(
          parallel.id,
          manual: false,
          concurrency: 2,
          threadCount: 1,
          maxRetries: 0,
        )
        .timeout(const Duration(seconds: 5));
    expect(
      controller.tasks.firstWhere((task) => task.id == parallel.id).state,
      DownloadState.finished,
    );
    expect(
      controller.tasks.firstWhere((task) => task.id == long.id).state,
      DownloadState.running,
    );
    await controller.pause(long.id);
    await running.timeout(const Duration(seconds: 10));
    // 作者: long。记录经过真实 HTTP 的字节校验，不能只以任务完成状态代替产物验证。
    // ignore: avoid_print
    print(
      'EDIT_SCHEDULE_VERIFIED bytes=${payload.length} requests=${sources.length} pause_preserved=true',
    );
  } finally {
    backend.closeWorker();
    await subscription.cancel();
    await server.close(force: true);
    await root.delete(recursive: true);
  }
}
