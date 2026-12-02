import 'dart:async';

import 'download_task.dart';

/// 作者: long。按最近截止时间唤醒；满并发时等待任务变更，不对到期任务零延迟轮询。
class ScheduledWakeup {
  ScheduledWakeup(this.onDue);
  final void Function() onDue;
  Timer? _timer;
  DateTime? _deadline;

  void update(
    Iterable<DownloadTask> tasks,
    int concurrency,
    Set<String> starting, {
    bool enabled = true,
  }) {
    DateTime? next;
    final running = <String>{...starting};
    final now = DateTime.now();
    if (enabled) {
      for (final task in tasks) {
        if (task.state == DownloadState.running) running.add(task.id);
        if (task.state != DownloadState.queued ||
            task.scheduledAt == null ||
            starting.contains(task.id)) {
          continue;
        }
        if (next == null || task.scheduledAt!.isBefore(next)) {
          next = task.scheduledAt;
        }
      }
    }
    if (running.length >= concurrency) next = null;
    if (next == _deadline && _timer?.isActive == true) return;
    _timer?.cancel();
    _deadline = next;
    if (next == null) return;
    _timer = Timer(
      next.isAfter(now) ? next.difference(now) : const Duration(seconds: 1),
      () {
        _deadline = null;
        onDue();
      },
    );
  }

  void dispose() => _timer?.cancel();
}
