type Values = Record<string, unknown>;
export function exportBackupSettings(value: Values): Values {
  return {format: "fluxdown-settings", version: 1, concurrency: value.concurrency,
    threads: value.threadCount, retries: value.retryAttempts,
    speedLimitBytesPerSecond: Math.round(Number(value.speedLimitMbps ?? 0) * 1048576),
    desktop: value};
}
export function desktopBackupSettings(value: Values): Values {
  if (value.format === "fluxdown-settings" && value.version !== 1) throw Error("设置备份版本不支持");
  const shared = value.format === "fluxdown-settings";
  const base = shared ? {...value.desktop as Values} : { ...value };
  const read = (key: string, alias: string) => value[key] ?? value[alias];
  const result: Values = {...base};
  const numbers: [string, unknown, number, number][] = [
    ["concurrency", value.concurrency, 1, 30], ["threadCount", read("threads", "threadCount"), 1, 32],
    ["retryAttempts", read("retries", "retryAttempts"), 0, 10],
  ];
  for (const [key, raw, min, max] of numbers) {
    if (typeof raw === "number" && Number.isFinite(raw)) result[key] = Math.max(min, Math.min(max, Math.round(raw)));
  }
  const bytes = shared ? value.speedLimitBytesPerSecond : typeof value.speedLimitKbps === "number" ? value.speedLimitKbps * 1024 : undefined;
  if (typeof bytes === "number" && Number.isFinite(bytes) && bytes >= 0) result.speedLimitMbps = bytes / 1048576;
  return result;
}
