import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';

const base = String.fromEnvironment('FLUXDOWN_PRODUCT_MEDIA');
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'shared rate actual HTTP backup and previewed cleanup on Android',
    (tester) async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-product-',
      );
      final core = FluxDownCoreFfi.open();
      final backend = RustQueueBackend(
        core: core,
        storePath: '${directory.path}/native.json',
      );
      final controller = DownloadController(
        store: TaskStore(baseDirectory: directory),
        rustBackend: backend,
      );
      final payload = Uint8List.fromList(List.generate(65536, (i) => i % 251));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        request.response.headers.set('ETag', '"v1"');
        request.response.contentLength = payload.length;
        if (request.method != 'HEAD') request.response.add(payload);
        await request.response.close();
      });
      try {
        await controller.load();
        controller.configureTotalLimit(128);
        final first = await controller.add(
          source: 'http://127.0.0.1:${server.port}/one.bin',
          outputFolder: directory.path,
        );
        final second = await controller.add(
          source: 'http://127.0.0.1:${server.port}/two.bin',
          outputFolder: directory.path,
        );
        await controller.operateMany([second.id], 'high');
        final clock = Stopwatch()..start();
        final report = await controller.runQueued(
          concurrency: 2,
          threadCount: 1,
          maxRetries: 0,
          speedLimitKbps: 128,
        );
        expect(report.finished, 2);
        expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(850));
        expect(await File('${directory.path}/one.bin').readAsBytes(), payload);
        expect(await File('${directory.path}/two.bin').readAsBytes(), payload);
        final backup = controller.exportBackup();
        final preview = controller.taskStorage(first.id);
        controller.taskStorage(
          first.id,
          delete: true,
          previewToken: preview['previewToken'] as String,
        );
        await controller.remove(first.id);
        expect(await File('${directory.path}/one.bin').exists(), isFalse);
        expect(await controller.restoreBackup(backup, null), 0);
        expect(controller.tasks.map((task) => task.id), [second.id]);
        // ignore: avoid_print
        print(
          'PRODUCT_HTTP elapsed_ms=${clock.elapsedMilliseconds} bytes=${payload.length * 2}',
        );
      } finally {
        controller.configureTotalLimit(0);
        await subscription.cancel();
        await server.close(force: true);
        await directory.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'external HLS audio merges using Android media APIs',
    (tester) async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-product-hls-',
      );
      final core = FluxDownCoreFfi.open();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: directory),
        rustBackend: RustQueueBackend(
          core: core,
          storePath: '${directory.path}/native.json',
        ),
      );
      final client = HttpClient();
      try {
        await controller.load();
        await controller.add(
          source: '$base/master.m3u8',
          outputFolder: directory.path,
          hlsAudioLanguage: 'fr',
        );
        await controller.runQueued(
          concurrency: 1,
          threadCount: 2,
          maxRetries: 0,
        );
        final task = controller.tasks.single;
        expect(task.state, DownloadState.finished, reason: task.error);
        expect(task.fileName.endsWith('.mp4'), isTrue);
        expect(task.hlsPendingFinalize, isFalse);
        expect(
          core
              .queueList('${directory.path}/native.json')
              .single
              .completedOutputPath,
          task.fileName,
        );
        final file = File('${directory.path}/${task.fileName}');
        final request = await client.postUrl(
          Uri.parse('$base/evidence/android-multitrack.mp4'),
        );
        request.contentLength = await file.length();
        await request.addStream(file.openRead());
        final response = await request.close();
        expect(response.statusCode, 200);
        await response.drain<void>();
      } finally {
        client.close(force: true);
        await directory.delete(recursive: true);
      }
    },
    skip: base.isEmpty,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
