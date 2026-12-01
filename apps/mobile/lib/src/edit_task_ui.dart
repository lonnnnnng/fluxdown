part of '../main.dart';

class EditTaskDialog extends StatefulWidget {
  const EditTaskDialog({
    required this.task,
    required this.onSave,
    required this.onPickOutput,
    super.key,
  });
  final DownloadTask task;
  final Future<String?> Function() onPickOutput;
  final Future<void> Function(
    String source,
    String name,
    String output,
    DateTime? at,
  )
  onSave;
  @override
  State<EditTaskDialog> createState() => _EditTaskDialogState();
}

class _EditTaskDialogState extends State<EditTaskDialog> {
  late final source = TextEditingController(text: widget.task.source);
  late final name = TextEditingController(text: widget.task.fileName);
  late final output = TextEditingController(text: widget.task.outputFolder);
  late DateTime? scheduled = widget.task.scheduledAt?.toLocal();
  bool busy = false;
  String? error;

  @override
  void dispose() {
    source.dispose();
    name.dispose();
    output.dispose();
    super.dispose();
  }

  Future<void> chooseTime() async {
    final now = DateTime.now();
    final initial = scheduled?.isAfter(now) == true
        ? scheduled!
        : now.add(const Duration(minutes: 5));
    final day = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: now,
      lastDate: DateTime(now.year + 5, 12, 31),
    );
    if (day == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null || !mounted) return;
    error = null;
    setState(
      () => scheduled = DateTime(
        day.year,
        day.month,
        day.day,
        time.hour,
        time.minute,
      ),
    );
  }

  Future<void> save() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.onSave(
        source.text.trim(),
        name.text.trim(),
        output.text.trim(),
        scheduled?.toUtc(),
      );
      if (mounted) Navigator.pop(context);
    } catch (value) {
      if (mounted) setState(() => error = '$value');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Dialog(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 500,
          maxHeight: MediaQuery.sizeOf(context).height * .88,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
              child: Row(
                children: [
                  const Expanded(
                    child: Text('编辑与预约', style: TextStyle(fontSize: 18)),
                  ),
                  IconButton(
                    onPressed: busy ? null : () => Navigator.pop(context),
                    tooltip: '关闭',
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: source,
                      enabled: !busy && !widget.task.hasTorrentFolder,
                      minLines: 3,
                      maxLines: 5,
                      decoration: const InputDecoration(labelText: '下载链接'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: name,
                      enabled:
                          !busy &&
                          !widget.task.hasTorrentFolder &&
                          widget.task.outputOwner == null &&
                          widget.task.startedAt == null &&
                          widget.task.downloadedBytes == 0,
                      minLines: 1,
                      maxLines: 3,
                      decoration: const InputDecoration(labelText: '文件名'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: output,
                      enabled:
                          !busy &&
                          widget.task.outputOwner == null &&
                          widget.task.startedAt == null &&
                          widget.task.downloadedBytes == 0,
                      maxLines: 2,
                      decoration: InputDecoration(
                        labelText: '保存位置',
                        suffixIcon: IconButton(
                          tooltip: '选择目录',
                          onPressed:
                              busy ||
                                  widget.task.outputOwner != null ||
                                  widget.task.startedAt != null ||
                                  widget.task.downloadedBytes > 0
                              ? null
                              : () async {
                                  final path = await widget.onPickOutput();
                                  if (mounted && path != null) {
                                    output.text = path;
                                  }
                                },
                          icon: const Icon(Icons.folder_open),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: busy ? null : chooseTime,
                            icon: const Icon(Icons.schedule),
                            label: Text(
                              scheduled == null
                                  ? '预约开始'
                                  : _formatDateTime(scheduled),
                            ),
                          ),
                        ),
                        if (scheduled != null)
                          IconButton(
                            tooltip: '取消预约',
                            onPressed: busy
                                ? null
                                : () => setState(() => scheduled = null),
                            icon: const Icon(Icons.close),
                          ),
                      ],
                    ),
                    Text(
                      scheduled == null
                          ? '保存后保持暂停。修改名称或位置不会移动原文件。'
                          : '到点后进入下载队列；应用退出或被系统停止后，需重新打开应用。',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(
                          error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: busy ? null : () => Navigator.pop(context),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: busy ? null : save,
                    child: Text(busy ? '保存中…' : '保存'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
