export function clickRestartsTask(state: string): boolean {
  // 作者: long。失败任务优先恢复可信断点；只有已完成或已移交任务再次点击才从头执行。
  return state === "finished" || state === "handed-off";
}

export function queueRefreshInterval(active: boolean, failed: boolean, configured: number): number {
  // 作者: long。空闲时仍接收同队列 CLI 的变更，降低频率而不是完全停止观察。
  return active ? Math.max(failed ? 2000 : 300, configured) : 5000;
}
