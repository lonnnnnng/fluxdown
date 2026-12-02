import 'dart:io';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/batch_import_dialog.dart';
import 'package:fluxdown_mobile/src/queue_selection.dart';
import 'package:fluxdown_mobile/src/transfer_metrics.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:fluxdown_mobile/src/ffi/fluxdown_ffi.dart';
import 'package:fluxdown_mobile/src/rust_queue_backend.dart';
import 'package:fluxdown_mobile/src/task_store.dart';
import 'package:fluxdown_mobile/src/incoming_downloads.dart';
import 'package:fluxdown_mobile/src/native_queue_worker.dart';
import 'package:fluxdown_mobile/src/mobile_downloader.dart';

const library = String.fromEnvironment('FLUXDOWN_FFI_TEST_LIBRARY');
void main() {
  testWidgets('deferred native import is kept until successful confirmation', (
    tester,
  ) async {
    final inbox = IncomingDownloads();
    final pending = <Map<String, String>>[
      {'id': 'persisted-id', 'source': 'https://example.test/file.torrent'},
    ];
    final acknowledged = <String>[];
    var attempts = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      (call) async {
        if (call.method == 'take') {
          final values = List.of(pending);
          pending.clear();
          return values;
        }
        if (call.method == 'acknowledge') {
          acknowledged.addAll(
            ((call.arguments as Map)['ids'] as List).cast<String>(),
          );
        }
        return null;
      },
    );
    inbox.start((item) async {
      attempts++;
      if (attempts == 1) inbox.deferCurrent();
    });
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(inbox.deferred.length, 1);
    expect(acknowledged, isEmpty);
    await inbox.processDeferred(inbox.deferred.single);
    expect(inbox.deferred, isEmpty);
    expect(acknowledged, ['persisted-id']);
    inbox.stop();
    await tester.pump();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      IncomingDownloads.channel,
      null,
    );
  });
  test(
    'batch pause cancels transport before a native persistence error',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-pause-error-',
      );
      final core = FluxDownCoreFfi.open(libraryPath: library);
      final backend = FailingPauseBackend(
        core: core,
        storePath: '${directory.path}/native.json',
      );
      final runner = CancellationProbe();
      final controller = DownloadController(
        store: TaskStore(baseDirectory: directory),
        rustBackend: backend,
        runner: runner,
      );
      try {
        await controller.load();
        final task = await controller.add(
          source: 'https://example.test/file.bin',
          outputFolder: directory.path,
        );
        await expectLater(
          controller.operateMany([task.id], 'pause'),
          throwsStateError,
        );
        expect(runner.cancelled, contains(task.id));
        expect(controller.tasks.single.state, DownloadState.paused);
      } finally {
        await directory.delete(recursive: true);
      }
    },
    skip: library.isEmpty ? 'requires current host FFI' : false,
  );
  test(
    'late reset never turns a newly loaded task into a deletion',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'fluxdown-late-reset-',
      );
      try {
        final core = FluxDownCoreFfi.open(libraryPath: library);
        final path = '${root.path}/queue.json';
        core.queueAdd(path, {
          'source': 'https://example.test/a',
          'outputDir': root.path,
        });
        final worker = DelayedQueueWorker(core);
        final backend = RustQueueBackend(
          core: core,
          storePath: path,
          worker: worker,
        );
        final refreshing = backend.refreshOffThread();
        await worker.started.future;
        final added = core.queueAdd(path, {
          'source': 'https://example.test/b',
          'outputDir': root.path,
        });
        expect(backend.list().map((task) => task.id), contains(added.id));
        worker.release.complete();
        await refreshing;
        expect(backend.takeRemovedTaskIds(), isNot(contains(added.id)));
        expect(backend.list().map((task) => task.id), contains(added.id));
        backend.closeWorker();
      } finally {
        await root.delete(recursive: true);
      }
    },
    skip: library.isEmpty ? 'requires current host FFI' : false,
  );
  testWidgets(
    'incoming cleanup retains live drafts and tasks then releases cancelled sources',
    (tester) async {
      final inbox = IncomingDownloads();
      final draft = Completer<void>();
      final keepTasks = <String>['saved.torrent'];
      final queue = <Map<String, String>>[
        {'source': 'draft.torrent'},
      ];
      final calls = <Map<dynamic, dynamic>>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        IncomingDownloads.channel,
        (call) async {
          if (call.method == 'cleanup') {
            calls.add(call.arguments as Map);
            return null;
          }
          final result = List.of(queue);
          queue.clear();
          return result;
        },
      );
      inbox.start((_) => draft.future, taskSources: () => keepTasks);
      await tester.pump(const Duration(seconds: 1));
      await inbox.cleanup();
      expect(
        calls.last['keep'],
        containsAll(['saved.torrent', 'draft.torrent']),
      );
      draft.complete();
      await tester.pump();
      await inbox.cleanup();
      expect(calls.last['keep'], ['saved.torrent']);
      expect(
        calls.any(
          (call) => (call['released'] as List).contains('draft.torrent'),
        ),
        isTrue,
      );
      keepTasks.clear();
      await inbox.cleanup();
      expect(calls.last['keep'], isEmpty);
      inbox.stop();
      await tester.pump();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        IncomingDownloads.channel,
        null,
      );
    },
  );
  testWidgets(
    'incoming input stays ordered while notification action bypasses an open dialog',
    (tester) async {
      final inbox = IncomingDownloads();
      final pending = <Map<String, String>>[
        {'source': 'a'},
      ];
      final received = <String>[];
      final first = Completer<void>();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        IncomingDownloads.channel,
        (MethodCall call) async {
          if (call.method == 'cleanup') return null;
          final result = List.of(pending);
          pending.clear();
          return result;
        },
      );
      inbox.start((item) async {
        received.add(item['source'] ?? item['action']!);
        if (item['source'] == 'a') await first.future;
      });
      await tester.pump(const Duration(seconds: 1));
      pending.addAll([
        {'source': 'b'},
        {'action': 'pause'},
      ]);
      await tester.pump(const Duration(seconds: 1));
      expect(received, ['a', 'pause']);
      first.complete();
      await tester.pump();
      expect(received, ['a', 'pause', 'b']);
      inbox.stop();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        IncomingDownloads.channel,
        null,
      );
    },
  );
  test(
    'Dart fallback shares total bandwidth and reacts to unlimited',
    () async {
      DownloadSpeedLimiter.configureTotal(1000);
      final clock = Stopwatch()..start();
      await Future.wait([
        DownloadSpeedLimiter.fromKbps(0).throttle(100),
        DownloadSpeedLimiter.fromKbps(0).throttle(100),
      ]);
      expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(190));
      final waiting = DownloadSpeedLimiter.fromKbps(0).throttle(100000);
      DownloadSpeedLimiter.configureTotal(0);
      await waiting.timeout(const Duration(milliseconds: 200));
    },
  );
  test(
    'native backup restores canonical fields and never revives deleted IDs',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'fluxdown-backup-',
      );
      try {
        final core = FluxDownCoreFfi.open(libraryPath: library);
        final path = '${directory.path}/rust.json';
        final controller = DownloadController(
          store: TaskStore(baseDirectory: directory),
          rustBackend: RustQueueBackend(core: core, storePath: path),
        );
        await controller.load();
        final first = core.queueAdd(path, {
          'source': 'https://example.test/a.bin',
          'outputDir': directory.path,
        });
        final backup = await controller.exportBackup();
        expect(controller.tasks, isEmpty);
        core.queueRemove(path, first.id);
        expect(await controller.restoreBackup(backup, null), 0);
        expect(controller.tasks, isEmpty);
        final second = core.queueAdd(path, {
          'source': 'https://example.test/b.bin',
          'outputDir': directory.path,
        });
        final good = await controller.exportBackup();
        final newDirectory = await directory.createTemp('target-');
        final target = DownloadController(
          store: TaskStore(baseDirectory: newDirectory),
          rustBackend: RustQueueBackend(
            core: core,
            storePath: '${newDirectory.path}/rust.json',
          ),
        );
        await target.load();
        expect(await target.restoreBackup(good, newDirectory.path), 1);
        expect(target.tasks.single.id, second.id);
        expect(target.tasks.single.state, DownloadState.paused);
        expect(target.tasks.single.outputFolder, newDirectory.path);
      } finally {
        await directory.delete(recursive: true);
      }
    },
    skip: library.isEmpty ? 'requires current host FFI' : false,
  );
  for (final brightness in Brightness.values) {
    testWidgets('batch import deduplicates and fits narrow ${brightness.name}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: const Scaffold(
            body: BatchImportDialog(
              existing: {'https://example.test/a'},
              initialText:
                  'https://example.test/a\nhttps://example.test/b\nhttps://example.test/b\ninvalid',
            ),
          ),
        ),
      );
      expect(find.text('重复链接'), findsNWidgets(2));
      expect(find.text('链接无效'), findsOneWidget);
      expect(find.text('逐项确认 (1/200)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('selection forwards selected IDs without invoking row download', (
    tester,
  ) async {
    List<String> ids = [];
    String? action;
    var rowClicks = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: QueueSelection(
            ids: const ['a', 'b'],
            onAction: (values, value) async {
              ids = values;
              action = value;
            },
            builder: (toolbar, wrap) => Column(
              children: [
                toolbar,
                wrap(
                  'a',
                  TextButton(
                    onPressed: () => rowClicks++,
                    child: const Text('file a'),
                  ),
                ),
                wrap('b', const Text('file b')),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('多选任务'));
    await tester.pump();
    await tester.tapAt(tester.getCenter(find.text('file a')));
    await tester.pump();
    await tester.tap(find.byTooltip('暂停'));
    await tester.pump();
    expect(ids, ['a']);
    expect(action, 'pause');
    expect(rowClicks, 0);
    expect(tester.takeException(), isNull);
  });
}

class CancellationProbe extends MobileDownloadRunner {
  final cancelled = <String>[];
  @override
  void cancel(String id) {
    cancelled.add(id);
  }
}

class FailingPauseBackend extends RustQueueBackend {
  FailingPauseBackend({required super.core, required super.storePath});
  @override
  List<FluxDownCoreTask> operateMany(List<String> ids, String action) =>
      throw StateError('storage unavailable');
}

class DelayedQueueWorker extends NativeQueueWorker {
  DelayedQueueWorker(this.core) : super(core.libraryPath);
  final FluxDownCoreFfi core;
  final started = Completer<void>();
  final release = Completer<void>();
  @override
  Future<Object?> call(String method, String path, String? cursor) async {
    final value = core.queueDelta(path, cursor);
    if (!started.isCompleted) {
      started.complete();
      await release.future;
    }
    return value;
  }
}
