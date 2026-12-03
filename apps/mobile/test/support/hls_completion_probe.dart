import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';

Future<void> verifyCompleteHls(FluxDownCoreFfi core) async {
  final root = await Directory.systemTemp.createTemp('fluxdown-complete-hls-');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final requests = <String>[];
  final sub = server.listen((req) async {
    final path = req.uri.path;
    requests.add(path);
    switch (path) {
      case '/master.m3u8':
        req.response.write(
          '#EXTM3U\n#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=8,URI="trick.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=100\nfull.m3u8\n',
        );
      case '/full.m3u8':
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:1,\nfull.ts\n#EXT-X-ENDLIST\n',
        );
      case '/live.m3u8':
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:1,\nlive.ts\n',
        );
      case '/full.ts':
        req.response.add([1, 2, 3, 4]);
      default:
        req.response.statusCode = 404;
    }
    await req.response.close();
  });
  final backend = RustQueueBackend(
    core: core,
    storePath: '${root.path}/native.json',
  );
  final controller = DownloadController(
    store: TaskStore(baseDirectory: root),
    rustBackend: backend,
  );
  try {
    await controller.load();
    for (final live in [false, true]) {
      final task = await controller.add(
        source:
            'http://127.0.0.1:${server.port}/${live ? "live" : "master"}.m3u8',
        outputFolder: root.path,
        hlsKeepTransportStream: true,
      );
      await controller.start(task.id, maxRetries: 0, threadCount: 1);
      final done = controller.tasks.singleWhere((t) => t.id == task.id);
      expect(
        done.state,
        live ? DownloadState.failed : DownloadState.finished,
        reason: done.error,
      );
      if (live) {
        expect(done.error, contains('尚未结束'));
      } else {
        expect(await File('${root.path}/${done.fileName}').readAsBytes(), [
          1,
          2,
          3,
          4,
        ]);
      }
    }
    expect(requests, contains('/full.ts'));
    expect(requests, isNot(contains('/trick.m3u8')));
    expect(requests, isNot(contains('/live.ts')));
  } finally {
    backend.closeWorker();
    await server.close(force: true);
    await sub.cancel();
    await root.delete(recursive: true);
  }
}
