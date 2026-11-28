import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/mobile_torrent.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';

import 'credential_store_e2e_test.dart' as credentials;
import 'libtorrent_native_test.dart' as native;
import 'ui_smoke_test.dart' as ui;

const fixture = String.fromEnvironment('FLUXDOWN_LIBTORRENT_FIXTURE');

Future<void> waitFor(bool Function() predicate, {int seconds = 90}) async {
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) throw TimeoutException('等待任务状态超时');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

String digest(List<int> bytes) => SHA256Digest()
    .process(Uint8List.fromList(bytes))
    .map((value) => value.toRadixString(16).padLeft(2, '0'))
    .join();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  group('Android secure credentials', credentials.main);
  group('vendored native libtorrent', native.main);

  for (final magnet in [false, true]) {
    test(
      'production Rust ${magnet ? 'Magnet' : 'Torrent'} selection pause resume hash',
      () async {
        final config =
            jsonDecode((await http.get(Uri.parse('$fixture/config'))).body)
                as Map<String, dynamic>;
        final source = config[magnet ? 'magnet' : 'torrentUrl'] as String;
        final metadata = (await inspectTorrentMetadataFromSource(source))!;
        expect(metadata.files.length, 2);
        final selected = metadata.files.singleWhere(
          (file) => file.name == 'a-selected.bin',
        );
        final skipped = metadata.files.singleWhere(
          (file) => file.name == 'b-skipped.bin',
        );
        final directory = await Directory.systemTemp.createTemp(
          'fluxdown-rust-p2p-acceptance-',
        );
        final backend = RustQueueBackend(
          core: FluxDownCoreFfi.open(),
          storePath: '${directory.path}/rust-queue.json',
        );
        final controller = DownloadController(
          store: TaskStore(baseDirectory: directory),
          rustBackend: backend,
        );
        Future<void>? run;
        String? id;
        try {
          await controller.load();
          final task = await controller.add(
            source: source,
            outputFolder: directory.path,
            fileName: metadata.name,
            torrentName: metadata.name,
            torrentFiles: metadata.files,
            selectedTorrentFileIndexes: [selected.index],
          );
          id = task.id;
          run = controller.start(task.id, maxRetries: 0);
          await waitFor(
            () =>
                controller.tasks.single.downloadedBytes > 0 ||
                controller.tasks.single.state == DownloadState.failed,
          );
          expect(
            controller.tasks.single.state,
            DownloadState.running,
            reason: controller.tasks.single.error,
          );
          expect(
            controller.tasks.single.downloadedBytes,
            lessThan(selected.size),
          );
          await controller.pause(task.id);
          await run.timeout(const Duration(seconds: 15));
          final pausedBytes = controller.tasks.single.downloadedBytes;
          expect(controller.tasks.single.state, DownloadState.paused);
          run = controller.start(task.id, maxRetries: 0);
          await run.timeout(const Duration(seconds: 120));
          expect(
            controller.tasks.single.state,
            DownloadState.finished,
            reason: controller.tasks.single.error,
          );
          final file = File(
            '${directory.path}/${metadata.name}/${selected.path}',
          );
          final bytes = await file.readAsBytes();
          expect(bytes.length, config['size']);
          expect(digest(bytes), config['sha256']);
          final skippedFile = File(
            '${directory.path}/${metadata.name}/${skipped.path}',
          );
          expect(
            await skippedFile.exists() ? await skippedFile.length() : 0,
            0,
          );
          // 作者: long。打印来自实际文件与队列的证据，不能把 metadata 成功当作下载成功。
          // ignore: avoid_print
          print(
            'RUST_P2P_RESULT ${jsonEncode({'protocol': magnet ? 'magnet' : 'torrent', 'bytes': bytes.length, 'sha256': digest(bytes), 'pausedBytes': pausedBytes, 'finishedAt': controller.tasks.single.finishedAt?.toIso8601String()})}',
          );
        } finally {
          if (id != null &&
              controller.tasks.any(
                (task) => task.id == id && task.state == DownloadState.running,
              )) {
            await controller.pause(id);
          }
          if (run != null) {
            try {
              await run.timeout(const Duration(seconds: 10));
            } on Object {
              /* 作者: long。失败证据由测试异常保留。 */
            }
          }
          await directory.delete(recursive: true);
        }
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  test('real Rust queue defers manual restart at concurrency one', () async {
    final directory = await Directory.systemTemp.createTemp(
      'fluxdown-capacity-acceptance-',
    );
    final payload = List<int>.generate(256 * 1024, (index) => index % 251);
    final release = Completer<void>();
    final reached = Completer<void>();
    final hits = <String>[];
    var active = 0;
    var maximum = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      final name = request.uri.path;
      hits.add(name);
      active++;
      if (active > maximum) maximum = active;
      try {
        request.response.contentLength = payload.length;
        request.response.headers.set(HttpHeaders.etagHeader, '"stable"');
        request.response.add(payload.sublist(0, 4096));
        await request.response.flush();
        if (name == '/a.bin') {
          reached.complete();
          await release.future;
        }
        request.response.add(payload.sublist(4096));
        await request.response.close();
      } finally {
        active--;
      }
    });
    final backend = RustQueueBackend(
      core: FluxDownCoreFfi.open(),
      storePath: '${directory.path}/rust-queue.json',
    );
    final controller = DownloadController(
      store: TaskStore(baseDirectory: directory),
      rustBackend: backend,
    );
    try {
      await controller.load();
      final a = await controller.add(
        source: 'http://127.0.0.1:${server.port}/a.bin',
        outputFolder: directory.path,
      );
      final b = await controller.add(
        source: 'http://127.0.0.1:${server.port}/b.bin',
        outputFolder: directory.path,
      );
      await File('${directory.path}/b.bin').writeAsString('OLD');
      // 作者: long。模拟本任务已有产物，重下不得绕过无归属文件保护；完整性另由专用用例验收。
      await File(
        '${directory.path}/.b.bin.fluxdown-owner',
      ).writeAsString(digest(utf8.encode('${b.id}\n${b.source}')));
      await controller.resetForRedownload(b.id);
      final runA = controller.start(
        a.id,
        concurrency: 1,
        threadCount: 1,
        maxRetries: 0,
      );
      await reached.future.timeout(const Duration(seconds: 10));
      await controller.start(
        b.id,
        concurrency: 1,
        threadCount: 1,
        maxRetries: 0,
      );
      expect(
        backend.list().firstWhere((task) => task.id == b.id).state,
        'queued',
      );
      expect(hits, ['/a.bin']);
      expect(await File('${directory.path}/b.bin').readAsString(), 'OLD');
      release.complete();
      await runA;
      await controller.runQueued(concurrency: 1, threadCount: 1, maxRetries: 0);
      expect(
        controller.tasks.every((task) => task.state == DownloadState.finished),
        isTrue,
      );
      expect(maximum, 1);
      expect(await File('${directory.path}/b.bin').readAsBytes(), payload);
    } finally {
      if (!release.isCompleted) release.complete();
      await server.close(force: true);
      await subscription.cancel();
      await directory.delete(recursive: true);
    }
  });
  group('ordinary application UI', ui.main);
}
