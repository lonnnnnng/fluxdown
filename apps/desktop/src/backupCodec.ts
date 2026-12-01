export const maxBackupBytes = 32 * 1024 * 1024;
export type BackupEnvelope = { queue: unknown; settings?: Record<string, unknown> };

export function validateBackupEnvelope(value: unknown): BackupEnvelope {
  if (!value || typeof value !== "object") throw Error("备份格式无效");
  const data = value as Record<string, unknown>;
  if (!["fluxdown-queue", "fluxdown-mobile", "fluxdown-desktop"].includes(String(data.format)) || data.version !== 1) throw Error("备份格式或版本不支持");
  const queue = (data.format === "fluxdown-queue" ? data : data.queue) as Record<string, unknown> | null;
  const mobile = data.mobileTasks ?? [];
  if (!Array.isArray(mobile) || !queue || !Array.isArray(queue.tasks)) throw Error("备份任务列表无效");
  if (queue.tasks.length + mobile.length > 10000) throw Error("备份任务数量超过 10000");
  // 作者: long。桌面尚不能安全还原移动例外投影，明确拒绝而不是报告成功却遗漏这些任务。
  if (mobile.length) throw Error("备份包含移动端专属任务，请在移动端恢复");
  if (new TextEncoder().encode(JSON.stringify(data)).length > maxBackupBytes) throw Error("备份超过 32 MiB");
  return { queue, settings: data.settings as Record<string, unknown> | undefined };
}
