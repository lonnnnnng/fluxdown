import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/main.dart' as app;
import 'package:fluxdown_mobile/src/app_theme.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('mobile can navigate queue, settings, and new task form', (
    tester,
  ) async {
    await app.main();

    // 作者: long
    // App 启动时会异步读取本地队列、凭据和设置；分段等待避免把异步初始化误判成 UI 不可用，
    // 同时给 simulator 一个明确的失败上限，保证这条验收命令不会无限等待。
    for (var attempt = 0; attempt < 30; attempt += 1) {
      await tester.pump(const Duration(milliseconds: 250));
      if (find
          .byKey(const ValueKey('queue-page-title'))
          .evaluate()
          .isNotEmpty) {
        break;
      }
    }

    expect(find.byKey(const ValueKey('queue-page-title')), findsOneWidget);
    final search = find.byKey(const ValueKey('queue-search'));
    expect(search, findsOneWidget);
    await tester.enterText(search, 'not-a-real-task');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的任务'), findsOneWidget);
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('compact-home-navigation-item-设置')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey('compact-home-navigation-item-设置')),
    );
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byKey(const ValueKey('settings-page-title')), findsOneWidget);
    final title = find.byKey(const ValueKey('settings-page-title'));
    final titlePosition = tester.getTopLeft(title);
    final originalTheme = await loadMobileThemeMode();
    try {
      for (final mode in [ThemeMode.dark, ThemeMode.light, ThemeMode.system]) {
        await tester.tap(find.byKey(const ValueKey('settings-theme-mode')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey('settings-theme-${mode.name}')));
        await tester.pumpAndSettle();
        expect(await loadMobileThemeMode(), mode);
        final expectedBrightness = switch (mode) {
          ThemeMode.dark => Brightness.dark,
          ThemeMode.light => Brightness.light,
          ThemeMode.system => tester.platformDispatcher.platformBrightness,
        };
        expect(Theme.of(tester.element(title)).brightness, expectedBrightness);
        expect(tester.getTopLeft(title), titlePosition);
      }
    } finally {
      await tester.tap(find.byKey(const ValueKey('settings-theme-mode')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(ValueKey('settings-theme-${originalTheme.name}')),
      );
      await tester.pumpAndSettle();
    }
    await tester.drag(
      find.byKey(const ValueKey('settings-content-scroll')),
      const Offset(0, -600),
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(title), titlePosition);
    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('settings-content-scroll')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(scrollable.position.pixels, greaterThan(0));
    await tester.drag(
      find.byKey(const ValueKey('settings-content-scroll')),
      const Offset(0, 900),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-storage-stats')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey('compact-home-navigation-item-任务')),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const ValueKey('queue-page-title')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('new-task-fab')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('new-task-source')), findsOneWidget);
    expect(find.byKey(const ValueKey('new-task-paste')), findsOneWidget);
    expect(find.byKey(const ValueKey('new-task-scan')), findsOneWidget);
    expect(find.byKey(const ValueKey('new-task-file-name')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('new-task-output-folder')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('new-task-pick-folder')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('new-task-close')));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey('compact-home-navigation-item-设置')),
    );
    await tester.pumpAndSettle();
    final settingsScroll = find
        .descendant(
          of: find.byKey(const ValueKey('settings-content-scroll')),
          matching: find.byType(Scrollable),
        )
        .first;
    // 作者: long。横屏时设置项按需构建，逐项滚动验证，不能要求屏幕外的组件已经挂载。
    for (final key in [
      'settings-concurrency',
      'settings-thread-count',
      'settings-retry-attempts',
      'settings-speed-limit',
    ]) {
      final item = find.byKey(ValueKey(key));
      await tester.scrollUntilVisible(item, 100, scrollable: settingsScroll);
      expect(item, findsOneWidget);
    }
  });
}
