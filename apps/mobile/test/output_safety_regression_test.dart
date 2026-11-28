import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/safe_download_output.dart';
import 'package:fluxdown_mobile/src/mobile_hls_finalizer.dart';
import 'package:fluxdown_mobile/src/mobile_smb.dart';
import 'package:fluxdown_mobile/src/download_location.dart';
import 'package:fluxdown_mobile/src/hls_ts_remuxer.dart';
import 'package:fluxdown_mobile/src/mobile_downloader.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'support/ts_memory_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory directory;
  late DownloadTask task;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'fluxdown-output-review-',
    );
    task = DownloadTask.create(
      source: 'https://example.test/movie.m3u8',
      outputFolder: directory.path,
      fileName: 'movie.ts',
    );
  });
  tearDown(() async => directory.delete(recursive: true));

  test(
    'credential injection and rotation preserve canonical owner identity',
    () async {
      final original = task.copyWith(fileName: 'file.bin');
      final first = await SafeDownloadOutput.claim(original);
      await first.staging.writeAsString('first');
      await first.publish();
      await first.close();
      for (final password in ['secret1', 'secret2']) {
        final runtime = original.copyWith(
          source: 'https://user:$password@example.test/file.bin',
          outputIdentitySource: original.source,
        );
        final output = await SafeDownloadOutput.claim(runtime);
        await output.staging.writeAsString('updated');
        await output.publish();
        await output.close();
        expect(runtime.toJson().containsKey('outputIdentitySource'), isFalse);
      }
    },
  );

  test('output lock excludes a writer in another isolate', () async {
    final held = await SafeDownloadOutput.claim(task);
    final data = task.toJson();
    final refused = await Isolate.run(() async {
      try {
        final competing = await SafeDownloadOutput.claim(
          DownloadTask.fromJson(data),
        );
        await competing.close();
        return false;
      } on FileSystemException {
        return true;
      }
    });
    await held.close();
    expect(refused, isTrue);
  });

  const nativeLibrary = String.fromEnvironment('FLUXDOWN_FFI_TEST_LIBRARY');
  test(
    'Dart output lock also excludes the actual Rust writer',
    () async {
      final owned = task.copyWith(
        source: 'http://127.0.0.1:1/file.bin',
        protocol: 'http',
        fileName: 'file.bin',
      );
      final held = await SafeDownloadOutput.claim(owned);
      try {
        await held.staging.writeAsString('DART');
        await held.publish();
        final backend = RustQueueBackend(
          core: FluxDownCoreFfi.open(libraryPath: nativeLibrary),
          storePath: '${directory.path}/queue.json',
        );
        backend.upsertTasks([owned]);
        await backend.runQueued(retryAttempts: 0);
        final result = backend.list().single;
        expect(result.state, 'failed');
        expect(result.error, contains('被其他任务占用'));
        expect(await held.target.readAsString(), 'DART');
      } finally {
        await held.close();
      }
    },
    skip: nativeLibrary.isEmpty,
  );

  test('SMB refuses existing output before connecting', () async {
    final path = File('${directory.path}/file.bin');
    await path.writeAsString('KEEP');
    await expectLater(
      downloadSmbTask(
        task.copyWith(
          source: 'smb://127.0.0.1/share/file.bin',
          protocol: 'smb',
          fileName: 'file.bin',
        ),
        onProgress: (_) {},
        isCancelled: () => false,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(await path.readAsString(), 'KEEP');
  });

  test('HLS holds MP4 ownership throughout remux and publication', () async {
    await File('${directory.path}/movie.ts').writeAsString('TS');
    final entered = Completer<void>();
    final release = Completer<void>();
    final finalizer = MobileHlsFinalizer(
      remux: (source, output, id) async {
        entered.complete();
        await release.future;
        await output.writeAsBytes([
          0,
          0,
          0,
          12,
          102,
          116,
          121,
          112,
          0,
          0,
          0,
          0,
        ]);
      },
    );
    final pending = finalizer.finish(
      task,
      verify: (_) async => null,
      stillActive: () => true,
    );
    await entered.future;
    final other = DownloadTask.create(
      source: 'https://other.test/movie.mp4',
      outputFolder: directory.path,
      fileName: 'movie.mp4',
    );
    await expectLater(
      SafeDownloadOutput.claim(other),
      throwsA(isA<FileSystemException>()),
    );
    release.complete();
    expect((await pending).state, DownloadState.finished);
    expect(await File('${directory.path}/movie.mp4').length(), 12);
  });

  test('HLS never replaces an unowned MP4', () async {
    await File('${directory.path}/movie.ts').writeAsString('TS');
    final target = File('${directory.path}/movie.mp4');
    await target.writeAsString('KEEP');
    await expectLater(
      MobileHlsFinalizer().finish(
        task,
        verify: (_) async => null,
        stillActive: () => true,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(await target.readAsString(), 'KEEP');
  });

  test(
    'Dart HLS retains completed TS when a PES exceeds memory budget',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final chunk = oversizedPesTransportStream();
      final listening = server.listen((request) async {
        if (request.uri.path.endsWith('.m3u8')) {
          request.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXTINF:1,\nc.ts\n#EXT-X-ENDLIST\n',
          );
        } else {
          request.response.contentLength = chunk.length;
          request.response.add(chunk);
        }
        await request.response.close();
      });
      try {
        final source = task.copyWith(
          source: 'http://127.0.0.1:${server.port}/movie.m3u8',
        );
        final result = await MobileDownloadRunner().downloadM3u8(
          source,
          threadCount: 1,
          onProgress: (_) {},
        );
        expect(result.state, DownloadState.failed);
        expect(result.hlsPendingFinalize, isTrue);
        expect(result.fileName, 'movie.ts');
        expect(
          await File('${directory.path}/movie.ts').length(),
          3 * chunk.length,
        );
        expect(await File('${directory.path}/movie.mp4').exists(), isFalse);
      } finally {
        await server.close(force: true);
        await listening.cancel();
      }
    },
    skip: Platform.isAndroid,
  );

  test(
    'Dart HLS format rejection preserves TS through the download entry point',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final listening = server.listen((request) async {
        if (request.uri.path.endsWith('.m3u8')) {
          request.response.write(
            '#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n',
          );
        } else {
          request.response.add([0x47, 0, 1]);
        }
        await request.response.close();
      });
      try {
        final result = await MobileDownloadRunner().downloadM3u8(
          task.copyWith(source: 'http://127.0.0.1:${server.port}/movie.m3u8'),
          threadCount: 1,
          onProgress: (_) {},
        );
        expect(result.state, DownloadState.failed);
        expect(result.hlsPendingFinalize, isTrue);
        expect(result.error, contains('不完整'));
        expect(await File('${directory.path}/movie.ts').readAsBytes(), [
          0x47,
          0,
          1,
        ]);
        expect(await File('${directory.path}/movie.mp4').exists(), isFalse);
      } finally {
        await server.close(force: true);
        await listening.cancel();
      }
    },
  );

  test(
    'oversized PES preserves input and removes temporary spool files',
    () async {
      final source = File('${directory.path}/large.ts');
      final content = oversizedPesTransportStream();
      await source.writeAsBytes(content);
      final output = File('${directory.path}/large.mp4');
      await expectLater(
        remuxTsFileToFragmentedMp4(sourceTs: source, outputMp4: output),
        throwsA(isA<TsRemuxLimit>()),
      );
      expect(await source.length(), content.length);
      expect(await output.exists(), isFalse);
      expect(
        await directory
            .list()
            .where((entry) => entry.path.contains('.fluxdown-remux-'))
            .isEmpty,
        isTrue,
      );
      await expectLater(
        remuxTsFileToFragmentedMp4(
          sourceTs: source,
          outputMp4: output,
          isCancelled: () => true,
        ),
        throwsA(isA<TsRemuxCancelled>()),
      );
    },
  );

  test(
    'directory probe verifies writes and removes only its own probe',
    () async {
      await File('${directory.path}/keep').writeAsString('KEEP');
      await DownloadLocation.verifyWritable(directory.path);
      expect(
        await directory
            .list()
            .map((file) => file.path.split('/').last)
            .toList(),
        ['keep'],
      );
      await expectLater(
        DownloadLocation.verifyWritable('${directory.path}/keep/child'),
        throwsA(isA<FileSystemException>()),
      );
    },
  );
}
