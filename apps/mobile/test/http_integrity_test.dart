import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/mobile_downloader.dart';
import 'package:pointycastle/export.dart';

String digest(List<int> bytes) => SHA256Digest()
    .process(Uint8List.fromList(bytes))
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory directory;
  late HttpServer server;
  late StreamSubscription<HttpRequest> subscription;
  late Future<void> Function(HttpRequest) handler;
  late DownloadTask task;
  late MobileDownloadRunner runner;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'fluxdown-http-integrity-',
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    handler = (request) async {
      request.response.headers.set('etag', '"v2"');
      request.response.contentLength = 4;
      request.response.write('NEW!');
      await request.response.close();
    };
    subscription = server.listen((request) => unawaited(handler(request)));
    task = DownloadTask.create(
      source: 'http://user:private@127.0.0.1:${server.port}/file.bin',
      outputFolder: directory.path,
      fileName: 'file.bin',
    );
    runner = MobileDownloadRunner();
  });
  tearDown(() async {
    await server.close(force: true);
    await subscription.cancel();
    await directory.delete(recursive: true);
  });
  Future<void> seed({
    String bytes = 'NEjunk',
    int count = 2,
    String validator = '"v2"',
  }) async {
    await File('${directory.path}/file.bin').writeAsString(bytes);
    await File(
      '${directory.path}/.file.bin.fluxdown-owner',
    ).writeAsString(digest(utf8.encode('${task.id}\n${task.source}')));
    await File('${directory.path}/file.bin.http-resume.json').writeAsString(
      jsonEncode({
        'sourceHash': digest(utf8.encode(task.source)),
        'finalUrlHash': digest(utf8.encode(task.source)),
        'validator': validator,
        'total': 4,
        'bytes': count,
        'sha256': digest(utf8.encode(bytes.substring(0, count))),
      }),
    );
  }

  test('unowned files and symlinks keep original contents', () async {
    final output = File('${directory.path}/file.bin');
    await output.writeAsString('KEEP');
    await expectLater(
      runner.downloadHttp(task, threadCount: 1, onProgress: (_) {}),
      throwsA(isA<FileSystemException>()),
    );
    expect(await output.readAsString(), 'KEEP');
    await expectLater(
      runner.downloadHttp(
        task.copyWith(restartPending: true),
        threadCount: 1,
        onProgress: (_) {},
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(await output.readAsString(), 'KEEP');
    await output.rename('${directory.path}/outside');
    await Link(output.path).create('${directory.path}/outside');
    await expectLater(
      runner.downloadHttp(task, threadCount: 1, onProgress: (_) {}),
      throwsA(isA<FileSystemException>()),
    );
    expect(await File('${directory.path}/outside').readAsString(), 'KEEP');
  });
  test(
    'trusted prefix discards extra tail and does not persist credentials',
    () async {
      await seed();
      handler = (request) async {
        expect(request.headers.value('range'), 'bytes=2-');
        expect(request.headers.value('if-range'), '"v2"');
        request.response.statusCode = 206;
        request.response.headers.set('etag', '"v2"');
        request.response.headers.set('content-range', 'bytes 2-3/4');
        request.response.write('W!');
        await request.response.close();
      };
      final result = await runner.downloadHttp(
        task,
        threadCount: 1,
        onProgress: (_) {},
      );
      expect(result.state, DownloadState.finished);
      expect(await File('${directory.path}/file.bin').readAsString(), 'NEW!');
      final checkpoint = await File(
        '${directory.path}/file.bin.http-resume.json',
      ).readAsString();
      expect(checkpoint, isNot(contains('private')));
      expect(checkpoint, isNot(contains('http://')));
    },
  );
  test(
    '416 triggers fresh response instead of trusting equal length',
    () async {
      await seed(bytes: 'OLD!', count: 4, validator: '"v1"');
      var requests = 0;
      handler = (request) async {
        requests++;
        if (request.headers.value('range') != null) {
          request.response.statusCode = 416;
          request.response.headers.set('content-range', 'bytes */4');
        } else {
          request.response.headers.set('etag', '"v2"');
          request.response.write('NEW!');
        }
        await request.response.close();
      };
      await runner.downloadHttp(task, threadCount: 1, onProgress: (_) {});
      expect(requests, 2);
      expect(await File('${directory.path}/file.bin').readAsString(), 'NEW!');
    },
  );
  test('wrong 206 offset cannot publish a completed task', () async {
    await seed();
    handler = (request) async {
      request.response.statusCode = 206;
      request.response.headers.set('etag', '"v2"');
      request.response.headers.set('content-range', 'bytes 0-1/4');
      request.response.write('XX');
      await request.response.close();
    };
    await expectLater(
      runner.downloadHttp(task, threadCount: 1, onProgress: (_) {}),
      throwsA(isA<HttpException>()),
    );
    expect(await File('${directory.path}/file.bin').readAsString(), 'NEjunk');
  });
  test(
    'old Last-Modified checkpoint is replaced with a full download',
    () async {
      const modified = 'Sat, 28 Nov 2026 00:00:00 GMT';
      await seed(bytes: 'OL', validator: modified);
      handler = (request) async {
        expect(request.headers.value('range'), isNull);
        expect(request.headers.value('if-range'), isNull);
        request.response.headers.set('last-modified', modified);
        request.response.write('NEW!');
        await request.response.close();
      };
      final result = await runner.downloadHttp(
        task,
        threadCount: 1,
        onProgress: (_) {},
      );
      expect(result.state, DownloadState.finished);
      expect(await File('${directory.path}/file.bin').readAsString(), 'NEW!');
    },
  );
  test('pause interrupts a stalled response before headers', () async {
    final entered = Completer<void>();
    handler = (request) async {
      if (!entered.isCompleted) entered.complete();
    };
    final running = runner.downloadHttp(
      task,
      threadCount: 1,
      onProgress: (_) {},
    );
    final assertion = expectLater(
      running.timeout(const Duration(seconds: 2)),
      throwsA(isA<DownloadCancelled>()),
    );
    await entered.future.timeout(const Duration(seconds: 2));
    runner.cancel(task.id);
    await assertion;
  });
}
