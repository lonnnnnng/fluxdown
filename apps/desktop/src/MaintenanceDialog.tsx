import { useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { save } from "@tauri-apps/plugin-dialog";
import { Download, Upload, X } from "lucide-react";
import { validateBackupEnvelope, maxBackupBytes } from "./backupCodec";
import { exportBackupSettings, desktopBackupSettings } from "./backupSettings";

type Backup = { queue: unknown; settings?: Record<string, unknown> };
export function MaintenanceDialog({ settings, onRestoreSettings, onRestored, onClose }: {
  settings: object; onRestoreSettings: (value: Record<string, unknown>) => void;
  onRestored: () => void; onClose: () => void;
}) {
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const [backup, setBackup] = useState<Backup | null>(null);
  const [backupName, setBackupName] = useState("");
  const [restoreSettings, setRestoreSettings] = useState(false);
  const [target, setTarget] = useState("");
  const picker = useRef<HTMLInputElement>(null);
  async function run(action: () => Promise<void>) {
    setBusy(true);
    try { await action(); } catch (error) { setMessage(String(error)); } finally { setBusy(false); }
  }
  async function exportData(action: "export" | "diagnostics") {
    await run(async () => {
      const data = await invoke("queue_maintenance", { action });
      const content = action === "export" ? { format: "fluxdown-desktop", version: 1, queue: data, settings: exportBackupSettings(settings as Record<string, unknown>) } : data;
      if (action === "export") validateBackupEnvelope(content);
      const encoded = JSON.stringify(content);
      if (new TextEncoder().encode(encoded).length > maxBackupBytes) throw Error("导出超过 32 MiB");
      const path = await save({ defaultPath: `fluxdown-${action}-${Date.now()}.json`, filters: [{ name: "JSON", extensions: ["json"] }] });
      if (!path) return;
      await invoke("save_maintenance_export", { path, content: encoded });
      setMessage("导出完成");
    });
  }
  async function importFile(file: File) {
    await run(async () => {
      // 作者: long。新文件读取或预览失败后不能继续确认上一份备份，避免用户恢复了错误的数据。
      setBackup(null);
      setBackupName(file.name);
      setRestoreSettings(false);
      setMessage("正在读取备份…");
      if (file.size > 32 * 1024 * 1024) throw Error("备份超过 32 MiB");
      const parsed = JSON.parse(await file.text());
      const wrapped = validateBackupEnvelope(parsed);
      if (wrapped.settings) wrapped.settings = desktopBackupSettings(wrapped.settings);
      const preview = await invoke<{ total: number; conflicts: number }>("queue_maintenance", { action: "preview", backup: wrapped.queue });
      setBackup(wrapped);
      const settingCount = Object.keys(wrapped.settings ?? {}).filter(key => Object.hasOwn(settings, key)).length;
      setMessage(`共 ${preview.total} 个任务，${preview.conflicts} 个重复或已删除任务将跳过；${settingCount} 项设置可恢复。恢复后暂停，不包含文件本体，跨端保存位置需重新选择。`);
    });
  }
  return <div className="modalBackdrop"><section className="taskDialog maintenanceDialog" role="dialog" aria-modal="true" aria-label="备份与诊断" onKeyDown={(event) => { if (event.key === "Escape" && !busy) onClose(); }}>
    <header className="dialogHeader"><h2>备份与诊断</h2><button disabled={busy} onClick={onClose} aria-label="关闭"><X size={18} /></button></header>
    <p className="dialogHint">备份包含下载链接和保存路径，请妥善保管。诊断文件仅包含版本、协议和状态统计。</p>
    <div className="batchActions"><button className="actionButton" disabled={busy} onClick={() => void exportData("export")}><Download size={16} />导出备份</button><button className="actionButton" disabled={busy} onClick={() => void exportData("diagnostics")}>导出诊断</button><button className="actionButton" disabled={busy} onClick={() => picker.current?.click()}><Upload size={16} />导入备份</button></div>
    <input ref={picker} type="file" hidden accept=".json" onChange={(event) => { const file = event.target.files?.[0]; if (file) void importFile(file); event.target.value = ""; }} />
    {backup && <><label className="fieldBlock"><span>重定位下载目录</span><input value={target} placeholder="留空保持原路径" onChange={(event) => setTarget(event.target.value)} /></label>{backup.settings && <label className="restoreSettings"><input type="checkbox" checked={restoreSettings} onChange={(event) => setRestoreSettings(event.target.checked)} />同时恢复设置</label>}</>}
    {backupName && <p className="dialogHint" style={{overflowWrap:"anywhere"}}>备份文件：{backupName}</p>}
    <p className="dialogStatus" role="status">{message}</p>
    <footer className="batchActions"><button className="actionButton" disabled={busy} onClick={onClose}>关闭</button>{backup && <button className="actionButton primary" disabled={busy} onClick={() => void run(async () => {
      const result = await invoke<{ imported: number }>("queue_maintenance", { action: "import", backup: backup.queue, outputDir: target || null });
      if (restoreSettings && backup.settings) onRestoreSettings(backup.settings);
      setMessage(`已恢复 ${result.imported} 个任务`); setBackup(null); onRestored();
    })}>{busy ? "正在恢复…" : "确认恢复"}</button>}</footer>
  </section></div>;
}
