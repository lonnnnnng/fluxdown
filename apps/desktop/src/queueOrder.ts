type OrderedTask = { id: string; state: string; created_at_ms?: number; updated_at_ms?: number; queued_at_ms?: number | null; queue_priority?: number; queue_order?: number };
export function orderWaitingTasks<T extends OrderedTask>(tasks: readonly T[], now = Date.now()): T[] {
  const waiting = (task: T) => ["queued", "paused", "failed"].includes(task.state);
  const priority = (task: T) => Math.min(1, Math.max(-1, Math.min(1, task.queue_priority ?? 0)) + (task.state === "queued" ? Math.min(2, Math.floor(Math.max(0, now - (task.queued_at_ms ?? task.updated_at_ms ?? now)) / 1800000)) : 0));
  const pending = tasks.filter(waiting).sort((a, b) => priority(b) - priority(a) || (a.queue_order || a.created_at_ms || 0) - (b.queue_order || b.created_at_ms || 0) || (a.created_at_ms ?? 0) - (b.created_at_ms ?? 0) || a.id.localeCompare(b.id));
  let index = 0;
  // 作者: long。等待项的显示顺序与调度一致，已完成和运行中记录保留原位置，避免每次进度刷新跳动。
  return tasks.map((task) => waiting(task) ? pending[index++] : task);
}
