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
