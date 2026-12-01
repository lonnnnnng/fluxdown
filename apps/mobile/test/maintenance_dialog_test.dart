import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdown_mobile/src/download_controller.dart';
import 'package:fluxdown_mobile/src/maintenance_dialog.dart';

void main() {
  testWidgets('invalid replacement backup revokes previous confirmation', (
    tester,
  ) async {
    const channel = MethodChannel('miguelruivo.flutter.plugins.filepicker');
    var valid = true;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => [
        {
          'name': valid ? 'first.json' : 'broken.json',
          'size': 100,
          'bytes': Uint8List.fromList(
            utf8.encode(
              valid
                  ? jsonEncode({
                      'format': 'fluxdown-mobile',
                      'version': 1,
                      'mobileTasks': [],
                    })
                  : 'invalid',
            ),
          ),
        },
      ],
    );
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MaintenanceDialog(
              controller: DownloadController(),
              settings: const {},
              onRestoreSettings: (_) async {},
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await tester.tap(find.text('导入备份'));
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pumpAndSettle();
      expect(find.text('确认恢复'), findsOneWidget);
      expect(find.text('备份文件：first.json'), findsOneWidget);
      valid = false;
      await tester.runAsync(() async {
        await tester.tap(find.text('导入备份'));
        await Future<void>.delayed(const Duration(milliseconds: 250));
      });
      await tester.pumpAndSettle();
      expect(find.text('确认恢复'), findsNothing);
      expect(find.text('备份文件：broken.json'), findsOneWidget);
    } finally {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
    }
  });
}
