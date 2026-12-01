import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/main.dart';
import 'package:fluxdown_mobile/src/app_theme.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/download_task.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets(
      'search and protocol combine in narrow ${brightness.name} queue',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final tasks = [
          DownloadTask.create(
            source: 'https://example.test/alpha.zip',
            outputFolder: '/tmp',
          ),
          DownloadTask.create(
            source: 'ftp://example.test/alpha.txt',
            outputFolder: '/tmp',
          ),
          DownloadTask.create(
            source: 'https://example.test/beta.zip',
            outputFolder: '/tmp',
          ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            theme: fluxDownTheme(brightness),
            home: Scaffold(
              body: QueueView(
                strings: AppStrings.zh,
                tasks: tasks,
                filter: QueueFilter.all,
                onFilterChanged: (_) {},
                onStartTask: (_) {},
                onPauseTask: (_) {},
                onRemoveTask: (_) {},
                onCopySource: (_) {},
                onShowProperties: (_) {},
                onOpenTaskDetails: (_) {},
                onOpenFile: (_) {},
                onShareFile: (_) {},
                onRedownloadTask: (_) {},
                onBatchAction: (_, _) async {},
              ),
            ),
          ),
        );
        await tester.enterText(
          find.byKey(const ValueKey('queue-search')),
          'alpha',
        );
        await tester.pumpAndSettle();
        expect(find.byType(DownloadTaskCard), findsNWidgets(2));
        await tester.tap(find.byKey(const ValueKey('queue-protocol-filter')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byWidgetPredicate(
            (widget) =>
                widget is CheckedPopupMenuItem<String> && widget.value == 'ftp',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(DownloadTaskCard), findsOneWidget);
        expect(tester.testTextInput.isVisible, isFalse);
        await tester.tap(find.byTooltip('多选任务'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.enterText(
          find.byKey(const ValueKey('queue-search')),
          'missing',
        );
        await tester.pumpAndSettle();
        expect(find.text('没有匹配的任务'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets('torrent share sends all selected completed files', (
    tester,
  ) async {
    final root = await tester.runAsync(
      () => Directory.systemTemp.createTemp('fluxdown-share-test-'),
    );
    final directory = root!;
    final a = File('${directory.path}/a.txt'),
        b = File('${directory.path}/b.txt');
    await tester.runAsync(() async {
      await a.writeAsString('a');
      await b.writeAsString('bb');
    });
    final task = DownloadTask.create(
      source: 'magnet:?xt=urn:btih:0123456789012345678901234567890123456789',
      outputFolder: directory.path,
      torrentFiles: const [
        TorrentFileEntry(index: 0, path: 'a.txt', name: 'a.txt', size: 1),
        TorrentFileEntry(index: 1, path: 'b.txt', name: 'b.txt', size: 2),
      ],
    ).copyWith(state: DownloadState.finished);
    Map? shared;
    const channel = MethodChannel('dev.fluttercommunity.plus/share');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      shared = call.arguments as Map;
      return 'test.receiver';
    });
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: TorrentFolderPage(
            strings: AppStrings.zh,
            controller: DownloadController(),
            task: task,
            initiallySelecting: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox).at(0));
      await tester.tap(find.byType(Checkbox).at(1));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('分享所选文件'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      final expected = await tester.runAsync(
        () async => [
          await a.resolveSymbolicLinks(),
          await b.resolveSymbolicLinks(),
        ],
      );
      expect(shared?['paths'], expected);
      expect(shared?['originWidth'], greaterThan(0));
      expect(shared?['originHeight'], greaterThan(0));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
      await tester.runAsync(() => directory.delete(recursive: true));
    }
  });
}
