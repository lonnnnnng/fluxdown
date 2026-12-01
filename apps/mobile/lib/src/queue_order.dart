import 'download_task.dart';

int compareQueueOrder(DownloadTask a, DownloadTask b, {DateTime? now}) {
  final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
  int priority(DownloadTask task) =>
      (task.queuePriority.clamp(-1, 1) +
              (task.state != DownloadState.queued
                  ? 0
                  : ((timestamp -
                                    (task.queuedAt ?? task.updatedAt)
                                        .millisecondsSinceEpoch)
                                .clamp(0, 1 << 53) ~/
                            1800000)
                        .clamp(0, 2)))
          .clamp(-1, 1);
  final rank = priority(b).compareTo(priority(a));
  if (rank != 0) return rank;
  final order =
      (a.queueOrder == 0 ? a.createdAt.millisecondsSinceEpoch : a.queueOrder)
          .compareTo(
            b.queueOrder == 0
                ? b.createdAt.millisecondsSinceEpoch
                : b.queueOrder,
          );
  if (order != 0) return order;
  final created = a.createdAt.compareTo(b.createdAt);
  return created != 0 ? created : a.id.compareTo(b.id);
}

List<DownloadTask> orderWaitingTasks(
  List<DownloadTask> tasks, {
  DateTime? now,
}) {
  bool waiting(DownloadTask task) => [
    DownloadState.queued,
    DownloadState.paused,
    DownloadState.failed,
  ].contains(task.state);
  final pending = tasks.where(waiting).toList()
    ..sort((a, b) => compareQueueOrder(a, b, now: now));
  var index = 0;
  return tasks.map((task) => waiting(task) ? pending[index++] : task).toList();
}

/// 作者: long。进度、速度变动不改变排序；结构变化或老化提升时才重新排序，避免每帧重排历史任务。
class QueueOrderCache {
  List<Object> _keys = const [];
  List<String> _order = const [];
  int? _minute;

  List<DownloadTask> order(List<DownloadTask> tasks, {DateTime? now}) {
    final time = now ?? DateTime.now();
    final keys = tasks
        .map(
          (task) => (
            task.id,
            task.state,
            task.queuePriority,
            task.queueOrder,
            task.createdAt,
            task.state == DownloadState.queued
                ? task.queuedAt ?? task.updatedAt
                : null,
          ),
        )
        .toList();
    final minute = time.millisecondsSinceEpoch ~/ 60000;
    final changed =
        _minute != minute ||
        keys.length != _keys.length ||
        Iterable<int>.generate(
          keys.length,
        ).any((index) => keys[index] != _keys[index]);
    if (changed) {
      _keys = keys;
      _minute = minute;
      _order = orderWaitingTasks(
        tasks,
        now: time,
      ).map((task) => task.id).toList();
    }
    final current = {for (final task in tasks) task.id: task};
    return _order.map((id) => current[id]!).toList();
  }
}
