import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('corrupt queue shows retry without overwriting original data', (
    tester,
  ) async {
    final directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('fluxdown-startup-recovery-'),
    ))!;
    final queue = File('${directory.path}/fluxdown/queue.json');
    await tester.runAsync(() async {
      await queue.parent.create(recursive: true);
      await queue.writeAsString('{broken-json');
    });
    SharedPreferences.setMockInitialValues({});
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            strings: AppStrings.zh,
            language: AppLanguage.zh,
            onLanguageChanged: (_) {},
            themeMode: ThemeMode.system,
            onThemeModeChanged: (_) async {},
          ),
        ),
      );
      for (
        var step = 0;
        step < 30 && find.text('重试').evaluate().isEmpty;
        step++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(find.textContaining('原数据已保留'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(await tester.runAsync(queue.readAsString), '{broken-json');
      await tester.tap(find.text('重试'));
      for (
        var step = 0;
        step < 30 && find.text('重试').evaluate().isEmpty;
        step++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(find.text('重试'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(await tester.runAsync(queue.readAsString), '{broken-json');
    } finally {
      await tester.pumpWidget(const SizedBox());
      messenger.setMockMethodCallHandler(channel, null);
      await tester.runAsync(() => directory.delete(recursive: true));
    }
  });
}
