import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'download_controller.dart';

class MaintenanceDialog extends StatefulWidget {
  const MaintenanceDialog({
    required this.controller,
    required this.settings,
    required this.onRestoreSettings,
    super.key,
  });
  final DownloadController controller;
  final Map<String, Object?> settings;
  final Future<void> Function(Map<String, Object?>) onRestoreSettings;
  @override
  State<MaintenanceDialog> createState() => _MaintenanceDialogState();
}

class _MaintenanceDialogState extends State<MaintenanceDialog> {
  String message = '';
  bool busy = false, restoreSettings = false;
  Map<String, Object?>? backup;
  final output = TextEditingController();
  @override
  void dispose() {
    output.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    setState(() => busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => message = '$error');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> export(bool diagnostics) => run(() async {
    final data = diagnostics
        ? widget.controller.exportDiagnostics()
        : {...widget.controller.exportBackup(), 'settings': widget.settings};
    final saved = await FilePicker.saveFile(
      fileName: diagnostics
          ? 'fluxdown-diagnostics.json'
          : 'fluxdown-backup.json',
      bytes: Uint8List.fromList(
        utf8.encode(const JsonEncoder.withIndent('  ').convert(data)),
      ),
    );
    if (mounted) setState(() => message = saved == null ? '已取消导出' : '导出完成');
  });
  Future<void> pick() => run(() async {
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    if (result == null) return;
    final file = result.files.single;
    if (file.size > 32 * 1024 * 1024) throw const FormatException('备份超过32 MiB');
    final bytes =
        file.bytes ??
        await File(file.path!)
            .openRead(0, 32 * 1024 * 1024 + 1)
            .fold<List<int>>([], (all, chunk) => all..addAll(chunk));
    if (bytes.length > 32 * 1024 * 1024) {
      throw const FormatException('备份超过32 MiB');
    }
    final data = (jsonDecode(utf8.decode(bytes)) as Map)
        .cast<String, Object?>();
    if (data['format'] != 'fluxdown-mobile' &&
        data['format'] != 'fluxdown-queue' &&
        data['queue'] is! Map) {
      throw const FormatException('备份格式不支持');
    }
    final preview = widget.controller.previewBackup(data);
    if (mounted) {
      setState(() {
        backup = data;
        message =
            '队列 ${(data['queue'] is Map ? (data['queue'] as Map)['tasks'] as List : data['tasks'] as List? ?? data['mobileTasks'] as List? ?? []).length} 项；${preview?['conflicts'] ?? 0} 项原生冲突或删除记录将跳过，恢复后暂停。';
      });
    }
  });
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('备份与诊断'),
    content: SizedBox(
      width: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '备份含下载链接和路径，请妥善保存。诊断只包含协议、状态和字节统计。',
              style: TextStyle(fontSize: 12),
            ),
            Wrap(
              children: [
                TextButton(
                  onPressed: busy ? null : () => export(false),
                  child: const Text('导出备份'),
                ),
                TextButton(
                  onPressed: busy ? null : () => export(true),
                  child: const Text('导出诊断'),
                ),
                TextButton(
                  onPressed: busy ? null : pick,
                  child: const Text('导入备份'),
                ),
              ],
            ),
            if (backup != null) ...[
              TextField(
                controller: output,
                decoration: const InputDecoration(labelText: '重定位目录（可选）'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('同时恢复设置'),
                value: restoreSettings,
                onChanged: busy
                    ? null
                    : (value) =>
                          setState(() => restoreSettings = value == true),
              ),
              FilledButton(
                onPressed: busy
                    ? null
                    : () => run(() async {
                        final data = backup!;
                        final count = await widget.controller.restoreBackup(
                          data,
                          output.text.trim(),
                        );
                        if (restoreSettings && data['settings'] is Map) {
                          await widget.onRestoreSettings(
                            (data['settings'] as Map).cast<String, Object?>(),
                          );
                        }
                        if (mounted) {
                          setState(() {
                            message = '已恢复 $count 项';
                            backup = null;
                          });
                        }
                      }),
                child: const Text('确认恢复'),
              ),
            ],
            Text(message, style: const TextStyle(fontSize: 12)),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}
