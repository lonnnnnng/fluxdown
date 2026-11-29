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

const library = String.fromEnvironment('FLUXDOWN_FFI_TEST_LIBRARY');
void main() {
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
        final backup = controller.exportBackup();
        expect(controller.tasks, isEmpty);
        core.queueRemove(path, first.id);
        expect(await controller.restoreBackup(backup, null), 0);
        expect(controller.tasks, isEmpty);
        final second = core.queueAdd(path, {
          'source': 'https://example.test/b.bin',
          'outputDir': directory.path,
        });
        final good = controller.exportBackup();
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
