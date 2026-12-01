import 'package:flutter/material.dart';

class QueueSelection extends StatefulWidget {
  const QueueSelection({
    required this.ids,
    required this.onAction,
    required this.builder,
    super.key,
  });
  final List<String> ids;
  final Future<void> Function(List<String>, String) onAction;
  final Widget Function(Widget toolbar, Widget Function(String, Widget) wrap)
  builder;
  // 作者: long。父页面以 selection toolbar 的稳定 key 判断是否需要独占一行，避免窄屏多选操作压缩标题。
  @override
  State<QueueSelection> createState() => _QueueSelectionState();
}

class _QueueSelectionState extends State<QueueSelection> {
  bool selecting = false, busy = false;
  final selected = <String>{};
  late Set<String> visibleIds = widget.ids.toSet();

  @override
  void didUpdateWidget(covariant QueueSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    visibleIds = widget.ids.toSet();
    // 作者: long。可见集合只建一次，避免全选一万项时每次进度刷新进行平方级 List.contains 扫描。
    selected.retainAll(visibleIds);
  }

  Future<void> operate(String action) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await widget.onAction(
        selected.where(visibleIds.contains).toList(),
        action,
      );
    } catch (error) {
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('操作未完成'),
            content: Text('$error'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('确定'),
              ),
            ],
          ),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final toolbar = Wrap(
      key: ValueKey(
        selecting ? 'queue-selection-expanded' : 'queue-selection-collapsed',
      ),
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        IconButton(
          tooltip: selecting ? '退出多选' : '多选任务',
          onPressed: busy
              ? null
              : () => setState(() {
                  selecting = !selecting;
                  selected.clear();
                }),
          icon: Icon(selecting ? Icons.close : Icons.checklist),
        ),
        if (selecting) ...[
          Checkbox(
            value:
                widget.ids.isNotEmpty && selected.length == widget.ids.length,
            onChanged: busy
                ? null
                : (value) => setState(() {
                    selected.clear();
                    if (value == true) selected.addAll(widget.ids);
                  }),
          ),
          Text('${selected.length}', style: const TextStyle(fontSize: 12)),
          for (final item in [
            ('pause', '暂停', Icons.pause),
            ('resume', '继续', Icons.play_arrow),
            ('retry', '重试失败任务', Icons.refresh),
            ('remove', '移除记录', Icons.delete_outline),
          ])
            IconButton(
              tooltip: item.$2,
              onPressed: busy || selected.isEmpty
                  ? null
                  : () => operate(item.$1),
              icon: Icon(item.$3, size: 19),
            ),
          PopupMenuButton<String>(
            tooltip: '排序与优先级',
            enabled: !busy && selected.isNotEmpty,
            onSelected: operate,
            itemBuilder: (_) => [
              for (final item in [
                ('first', '移至队首'),
                ('last', '移至队尾'),
                ('high', '高优先级'),
                ('normal', '普通优先级'),
                ('low', '低优先级'),
              ])
                PopupMenuItem(value: item.$1, child: Text(item.$2)),
            ],
          ),
        ],
      ],
    );
    return widget.builder(
      toolbar,
      (id, child) => !selecting
          ? child
          : Row(
              children: [
                Checkbox(
                  value: selected.contains(id),
                  onChanged: busy
                      ? null
                      : (value) => setState(() {
                          if (value == true) {
                            selected.add(id);
                          } else {
                            selected.remove(id);
                          }
                        }),
                ),
                Expanded(
                  child: GestureDetector(
                    onTap: busy
                        ? null
                        : () => setState(() {
                            if (!selected.add(id)) selected.remove(id);
                          }),
                    child: AbsorbPointer(child: child),
                  ),
                ),
              ],
            ),
    );
  }
}
