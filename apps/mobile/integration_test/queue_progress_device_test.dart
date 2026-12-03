import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/main.dart' as app;
import 'package:fluxdown_mobile/src/download_task.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('系统分享回填后，真实 HTTP 进度显示在任务行并正确落盘', (tester) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final name = 'redmi-progress-${server.port}.bin';
    final url = 'http://127.0.0.1:${server.port}/$name';
    final payload = Uint8List.fromList(
      List.generate(1024 * 1024, (i) => i % 251),
    );
    var gets = 0;
    server.listen((req) async {
      final out = req.response;
      if (req.uri.path != '/$name') {
        out.statusCode = 404;
        await out.close();
        return;
      }
      out.bufferOutput = false;
      out.contentLength = payload.length;
      out.headers.set('ETag', '"ui-v1"');
      try {
        if (req.method == 'GET') {
          gets++;
          // 作者: long。分批送出已知内容，让真实网络传输跨越多个进度回调；不伪造队列或速度。
          const chunk = 16384;
          for (var offset = 0; offset < payload.length; offset += chunk) {
            out.add(Uint8List.sublistView(payload, offset, offset + chunk));
            await out.flush();
            await Future<void>.delayed(const Duration(milliseconds: 140));
          }
        }
        await out.close();
      } on IOException {
        /* 验证退出时客户端可能先关闭连接。 */
      }
    });
    Future<void> until(
      bool Function() ready,
      String step, {
      int seconds = 45,
    }) async {
      final clock = Stopwatch()..start();
      while (!ready() && clock.elapsed < Duration(seconds: seconds)) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: step);
    }

    final timings = <FrameTiming>[];
    final collect = timings.addAll;
    try {
      await app.main();
      await until(
        () => find
            .byKey(const ValueKey('queue-page-title'))
            .evaluate()
            .isNotEmpty,
        '任务页未就绪',
      );
      final source = find.byKey(const ValueKey('new-task-source'));
      // 作者: long。由宿主发送真实 Android ACTION_SEND，不用手填地址替代分享回填验收。
      debugPrint('QUEUE_UI_SHARE_READY $url');
      await until(
        () => source.evaluate().isNotEmpty,
        '系统分享未打开新建弹框',
        seconds: 90,
      );
      expect(tester.widget<TextField>(source).controller!.text, url);
      final folder = find.byKey(const ValueKey('new-task-output-folder'));
      await tester.ensureVisible(folder);
      // 作者: long。沿用隔离包的真实默认目录，不能根据测试键盘的输入意图推断最终保存位置。
      final output = tester.widget<TextField>(folder).controller!.text;
      final docs = await getApplicationDocumentsDirectory();
      expect(output, '${docs.path}/downloads');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 400));
      final submit = find.byKey(const ValueKey('new-task-submit'));
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      final rows = find.byWidgetPredicate(
        (w) => w is app.DownloadTaskCard && w.task.fileName == name,
      );
      final percentages = <int>{};
      var showedSpeed = false;
      final foregroundOnly = bool.fromEnvironment('FLUXDOWN_REQUIRE_FOREGROUND');
      var stayedResumed = binding.lifecycleState == AppLifecycleState.resumed;
      final lifecycle = AppLifecycleListener(
        onStateChange: (state) {
          if (state != AppLifecycleState.resumed) stayedResumed = false;
        },
      );
      binding.addTimingsCallback(collect);
      try {
        await until(() {
          if (rows.evaluate().isEmpty) return false;
          final task = tester.widget<app.DownloadTaskCard>(rows).task;
          if (task.state == DownloadState.failed) fail('真实任务失败：${task.error}');
          final labels = tester
              .widgetList<Text>(
                find.descendant(of: rows, matching: find.byType(Text)),
              )
              .map((t) => t.data ?? '')
              .toList();
          if (task.state == DownloadState.running) {
            for (final label in labels) {
              final n = RegExp(r'^(\d+)%$').firstMatch(label);
              if (n != null) {
                final p = int.parse(n[1]!);
                if (p > 0 && p < 100) percentages.add(p);
              }
              if (task.currentSpeedBytesPerSecond > 0 && label.contains('/s')) {
                showedSpeed = true;
              }
            }
          }
          return task.state == DownloadState.finished;
        }, '任务未完成');
      } finally {
        binding.removeTimingsCallback(collect);
        lifecycle.dispose();
      }
      if (foregroundOnly) expect(stayedResumed, isTrue, reason: '采样期间应用离开前台');
      expect(percentages.length, greaterThanOrEqualTo(2));
      expect(showedSpeed, isTrue);
      expect(gets, greaterThan(0));
      final finished = tester.widget<app.DownloadTaskCard>(rows).task;
      expect(finished.outputFolder, output);
      expect(finished.finishedAt, isNotNull);
      final result = await File('$output/$name').readAsBytes();
      expect(listEquals(result, payload), isTrue);
      final times = timings.map((t) => t.totalSpan.inMicroseconds).toList()
        ..sort();
      expect(times, isNotEmpty);
      final p95 = times[((times.length * .95).ceil() - 1)];
      debugPrint(
        'QUEUE_UI_OK profile=$kProfileMode foreground=$stayedResumed bytes=${result.length} percentages=${percentages.join(",")} speed=$showedSpeed frames=${times.length} total_span_p95_us=$p95',
      );
    } finally {
      await server.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
