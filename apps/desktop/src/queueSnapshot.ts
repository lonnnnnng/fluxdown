export type QueueSnapshot<T> = { cursor: string | null; tasks: T[] };
export type QueueDelta<T> = {
  base_cursor: string | null;
  cursor: string;
  reset: boolean;
  changed: T[];
  removed: string[];
  order: string[] | null;
};

export function applyQueueDelta<T extends { id: string }>(snapshot: QueueSnapshot<T>, delta: QueueDelta<T>): QueueSnapshot<T> {
  if (!delta.reset && delta.base_cursor !== snapshot.cursor) throw new Error("任务快照已过期");
  if (!delta.reset && delta.changed.length === 0 && delta.removed.length === 0 && delta.order === null) {
    return { cursor: delta.cursor, tasks: snapshot.tasks };
  }
  // 作者: long。没有变化的任务保持对象身份；乐观 UI 不进入已确认快照，失败/暂停后可恢复 canonical 状态。
  const tasks = new Map(delta.reset ? [] : snapshot.tasks.map((task) => [task.id, task] as const));
  for (const id of delta.removed) tasks.delete(id);
  for (const task of delta.changed) tasks.set(task.id, task);
  const order = delta.order ?? snapshot.tasks.map((task) => task.id).filter((id) => tasks.has(id));
  if (order.length !== tasks.size || new Set(order).size !== order.length) throw new Error("任务快照顺序不完整");
  return { cursor: delta.cursor, tasks: order.map((id) => {
    const task = tasks.get(id);
    if (!task) throw new Error("任务快照缺少记录");
    return task;
  }) };
}
