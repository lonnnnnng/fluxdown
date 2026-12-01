import 'ffi/fluxdown_ffi.dart';

/// 作者: long。缓存完整视图但只重建变化任务；游标不连续时必须重新全量读取，不能悄悄漏掉删除事件。
class NativeQueueSnapshot {
  String? cursor;
  final _tasks = <String, FluxDownCoreTask>{};
  List<String> _order = [];
  List<FluxDownCoreTask> changed = [];
  List<String> removed = [];
  bool didChange = false;

  List<FluxDownCoreTask> get tasks => [for (final id in _order) _tasks[id]!];

  void apply(Map<String, Object?> delta) {
    final reset = delta['reset'] == true;
    if (!reset && (cursor == null || delta['base_cursor'] != cursor)) {
      throw const FluxDownCoreException('队列增量游标不连续');
    }
    final updates = (delta['changed'] as List)
        .map(
          (value) =>
              FluxDownCoreTask.fromJson((value as Map).cast<String, Object?>()),
        )
        .toList();
    final deleted = (delta['removed'] as List).cast<String>();
    final order = (delta['order'] as List?)?.cast<String>();
    if (!reset && updates.isEmpty && deleted.isEmpty && order == null) {
      changed = [];
      removed = [];
      didChange = false;
      cursor = delta['cursor'] as String;
      return;
    }
    if (!reset && deleted.isEmpty && order == null) {
      // 作者: long。普通进度只替换已存在项，不复制整库或重校验未变化顺序；新 ID 必须携带新顺序。
      if (updates.any((task) => !_tasks.containsKey(task.id)) ||
          updates.map((task) => task.id).toSet().length != updates.length) {
        throw const FluxDownCoreException('队列增量缺少新增任务顺序');
      }
      for (final task in updates) {
        _tasks[task.id] = task;
      }
      changed = updates;
      removed = [];
      didChange = updates.isNotEmpty;
      cursor = delta['cursor'] as String;
      return;
    }
    final next = reset
        ? <String, FluxDownCoreTask>{}
        : Map<String, FluxDownCoreTask>.of(_tasks);
    for (final id in deleted) {
      next.remove(id);
    }
    for (final task in updates) {
      next[task.id] = task;
    }
    final nextOrder = order ?? _order;
    if (nextOrder.toSet().length != nextOrder.length ||
        nextOrder.length != next.length ||
        nextOrder.any((id) => !next.containsKey(id))) {
      throw const FluxDownCoreException('队列增量顺序与任务不一致');
    }
    removed = reset
        ? _tasks.keys.where((id) => !next.containsKey(id)).toList()
        : deleted;
    changed = updates;
    didChange =
        reset || updates.isNotEmpty || removed.isNotEmpty || order != null;
    _tasks
      ..clear()
      ..addAll(next);
    _order = nextOrder;
    cursor = delta['cursor'] as String;
  }
}
