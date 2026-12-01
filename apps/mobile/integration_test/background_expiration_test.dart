import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:fluxdown_mobile/src/mobile_background_service.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/task_store.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Android timeout stops actual service and pauses actual HTTP transfer',
    (tester) async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-expiration-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final connected = Completer<void>();
      final subscription = server.listen((request) async {
        request.response.contentLength = 1024 * 1024;
        if (request.method == 'HEAD') {
          await request.response.close();
          return;
        }
        if (!connected.isCompleted) connected.complete();
        try {
          for (var i = 0; i < 1024; i++) {
            request.response.add(List.filled(1024, 7));
            await request.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        } catch (_) {
          /* 作者: long。客户端暂停会关闭正在发送的响应，这正是测试需要的真实网络取消。 */
        }
      });
      final core = FluxDownCoreFfi.open();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: directory),
        rustBackend: RustQueueBackend(
          core: core,
          storePath: '${directory.path}/native.json',
        ),
      );
      final service = MobileBackgroundService();
      final expired = Completer<void>();
      Future<void>? transfer;
      service.setExpirationHandler(() async {
        await controller.operateMany(
          controller.tasks.map((t) => t.id).toList(),
          'pause',
        );
        if (!expired.isCompleted) expired.complete();
      });
      try {
        await controller.load();
        await controller.add(
          source: 'http://127.0.0.1:${server.port}/timeout.bin',
          outputFolder: directory.path,
        );
        await service.start(runningTasks: 1);
        transfer = controller
            .runQueued(concurrency: 1, threadCount: 1, maxRetries: 0)
            .then((_) {});
        await connected.future.timeout(const Duration(seconds: 10));
        await Future<void>.delayed(const Duration(milliseconds: 400));
        await const MethodChannel(
          'dev.fluxdown.mobile/background',
        ).invokeMethod<void>('simulateBackgroundTimeout');
        await expired.future.timeout(const Duration(seconds: 10));
        await transfer.timeout(const Duration(seconds: 10));
        expect(controller.tasks.single.state, DownloadState.paused);
        expect(await service.pendingExpiration(), isTrue);
        expect(
          core.queueList('${directory.path}/native.json').single.state,
          'paused',
        );
        await expectLater(service.start(), throwsA(isA<PlatformException>()));
        await service.acknowledgeExpiration();
        expect(await service.pendingExpiration(), isFalse);
      } finally {
        service.setExpirationHandler(null);
        await service.stop();
        await subscription.cancel();
        await server.close(force: true);
        if (transfer != null) await transfer;
        await directory.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
