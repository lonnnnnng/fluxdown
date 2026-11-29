import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'protocol.dart';

class BatchImportDialog extends StatefulWidget {
  const BatchImportDialog({
    required this.existing,
    this.initialText = '',
    super.key,
  });
  final Set<String> existing;
  final String initialText;
  @override
  State<BatchImportDialog> createState() => _BatchImportDialogState();
}

class _BatchImportDialogState extends State<BatchImportDialog> {
  final input = TextEditingController();
  String? error;
  @override
  void initState() {
    super.initState();
    input.text = widget.initialText;
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> pickText() async {
    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['txt'],
      );
      if (picked == null) return;
      final file = picked.files.single;
      if (file.size > 1024 * 1024) {
        throw const FormatException('TXT 文件不能超过 1 MiB');
      }
      final bytes =
          file.bytes ??
          await File(file.path!)
              .openRead(0, 1024 * 1024 + 1)
              .fold<List<int>>([], (all, chunk) => all..addAll(chunk));
      if (bytes.length > 1024 * 1024) {
        throw const FormatException('TXT 文件不能超过 1 MiB');
      }
      if (!mounted) return;
      setState(() {
        input.text = utf8.decode(bytes);
        error = null;
      });
    } catch (failure) {
      if (mounted) setState(() => error = '读取失败：$failure');
    }
  }

  @override
  Widget build(BuildContext context) {
    final seen = Set<String>.of(widget.existing);
    final items = <(String, String)>[];
    for (final source
        in const LineSplitter()
            .convert(input.text)
            .map((line) => line.trim())
            .where((line) => line.isNotEmpty)
            .take(201)) {
      final status = source.length > 8192 || detectProtocol(source) == 'unknown'
          ? '链接无效'
          : !seen.add(source)
          ? '重复链接'
          : '待确认';
      items.add((source, status));
    }
    final valid = items
        .where((item) => item.$2 == '待确认')
        .map((item) => item.$1)
        .toList();
    return Dialog(
      child: SizedBox(
        width: 500,
        height: MediaQuery.sizeOf(context).height * .8,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text('批量导入', style: TextStyle(fontSize: 18)),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              TextField(
                controller: input,
                minLines: 5,
                maxLines: 5,
                maxLength: 1024 * 1024,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  hintText: '下载链接，每行一条（最多200条）',
                  counterText: '',
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: pickText,
                  icon: const Icon(Icons.upload_file_outlined),
                  label: const Text('导入 TXT'),
                ),
              ),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              Expanded(
                child: ListView.builder(
                  itemCount: items.length,
                  itemBuilder: (context, index) => ListTile(
                    dense: true,
                    title: Text(
                      items[index].$1,
                      style: const TextStyle(fontSize: 12),
                    ),
                    subtitle: Text(items[index].$2),
                  ),
                ),
              ),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: valid.isEmpty || items.length > 200
                        ? null
                        : () => Navigator.pop(context, valid),
                    child: Text(
                      '逐项确认 (${valid.length}/200)',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
