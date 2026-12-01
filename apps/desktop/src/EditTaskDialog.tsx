import { useState } from "react";
import { FolderOpen, X } from "lucide-react";

export type EditableTask = {
  id: string;
  revision?: number;
  source: string;
  file_name?: string | null;
  output_dir: string;
  protocol: string;
  scheduled_at_ms?: number | null;
  started_at_ms?: number | null;
  downloaded_bytes?: number;
  output_owner?: string | null;
};
export type TaskEdit = {
  id: string;
  revision: number;
  source: string;
  fileName: string;
  outputDir: string;
  scheduledAtMs: number | null;
};

function localDateTime(value?: number | null) {
  if (!value) return "";
  const date = new Date(value);
  const pad = (number: number) => String(number).padStart(2, "0");
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}`;
}

export function EditTaskDialog({ task, onClose, onSave, onPickDirectory }: {
  task: EditableTask;
  onClose: () => void;
  onSave: (edit: TaskEdit) => Promise<void>;
  onPickDirectory: (current: string) => Promise<string | null>;
}) {
  const [source, setSource] = useState(task.source);
  const [name, setName] = useState(task.file_name ?? "");
  const [output, setOutput] = useState(task.output_dir);
  const [scheduled, setScheduled] = useState(localDateTime(task.scheduled_at_ms));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const multiFile = task.protocol === "torrent" || task.protocol === "magnet";
  const hasData = task.output_owner != null || task.started_at_ms != null || (task.downloaded_bytes ?? 0) > 0;
  async function save() {
    if (busy) return;
    const at = scheduled ? new Date(scheduled).getTime() : null;
    if (at !== null && (!Number.isFinite(at) || at <= Date.now())) {
      setError("预约时间必须晚于当前时间");
      return;
    }
    setBusy(true);
    setError("");
    try {
      await onSave({ id: task.id, revision: task.revision ?? 0, source: source.trim(), fileName: name.trim(), outputDir: output.trim(), scheduledAtMs: at });
      onClose();
    } catch (value) {
      setError(String(value));
    } finally {
      setBusy(false);
    }
  }
  return <div className="modalBackdrop" onMouseDown={() => { if (!busy) onClose(); }}>
    <section className="taskDialog" role="dialog" aria-modal="true" aria-label="编辑与预约" onMouseDown={(event) => event.stopPropagation()} onKeyDown={(event) => {
      if (event.key === "Escape" && !busy) onClose();
      if (event.key === "Tab") {
        const controls = Array.from(event.currentTarget.querySelectorAll<HTMLElement>('button:not(:disabled), input:not(:disabled), textarea:not(:disabled)'));
        const first = controls[0]; const last = controls.at(-1);
        if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus(); }
        else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus(); }
      }
    }}>
      <header className="dialogHeader"><h2>编辑与预约</h2><button disabled={busy} onClick={onClose} aria-label="关闭"><X size={18} /></button></header>
      <fieldset className="taskFormFields" disabled={busy}>
        <label className="fieldBlock"><span>下载链接</span><textarea autoFocus rows={4} value={source} disabled={multiFile} onChange={(event) => setSource(event.target.value)} /></label>
        <label className="fieldBlock"><span>文件名</span><input value={name} disabled={multiFile || hasData} onChange={(event) => setName(event.target.value)} /></label>
        <label className="fieldBlock"><span>保存位置</span><div className="pathInputGroup"><input value={output} disabled={hasData} onChange={(event) => setOutput(event.target.value)} /><button disabled={hasData} title="选择目录" aria-label="选择目录" onClick={async () => { try { const path = await onPickDirectory(output); if (path) setOutput(path); } catch (value) { setError(String(value)); } }}><FolderOpen size={18} /></button></div></label>
        <label className="fieldBlock"><span>预约开始</span><input type="datetime-local" value={scheduled} onChange={(event) => { setScheduled(event.target.value); setError(""); }} /></label>
        <p className="settingNote">{scheduled ? "到点后进入下载队列；应用退出后需重新打开应用。" : "保存后保持暂停。修改名称或位置不会移动原文件。"}</p>
        {error && <p className="formError" role="alert">{error}</p>}
      </fieldset>
      <footer className="dialogFooter"><button disabled={busy} onClick={onClose}>取消</button><button className="primary" disabled={busy} onClick={() => void save()}>{busy ? "保存中…" : "保存"}</button></footer>
    </section>
  </div>;
}
