import { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { X } from "lucide-react";

type StoragePreview = { bytes: number; previewToken: string; files: { path: string; bytes: number }[] };

export function StorageDialog({ id, onClose, onRemoved }: { id: string; onClose: () => void; onRemoved: () => void }) {
  const [preview, setPreview] = useState<StoragePreview | null>(null);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  useEffect(() => {
    let active = true;
    invoke<StoragePreview>("task_storage", { id, delete: false })
      .then((value) => { if (active) setPreview(value); })
      .catch((failure) => { if (active) setError(String(failure)); });
    return () => { active = false; };
  }, [id]);
  async function remove() {
    if (!preview) return;
    setBusy(true);
    try {
      await invoke("task_storage", { id, delete: true, previewToken: preview.previewToken });
      onRemoved(); onClose();
    } catch (failure) { setError(String(failure)); }
    finally { setBusy(false); }
  }
  return <div className="modalBackdrop"><section className="taskDialog maintenanceDialog" role="dialog" aria-modal="true" aria-label="文件与缓存" onKeyDown={(event) => { if (event.key === "Escape" && !busy) onClose(); }}>
    <header className="dialogHeader"><h2>文件与缓存</h2><button disabled={busy} aria-label="关闭" onClick={onClose}><X size={18} /></button></header>
    {preview ? <><p>{preview.files.length} 个文件 · {(preview.bytes / 1048576).toFixed(2)} MiB</p><div className="batchImportPreview">{preview.files.map((file) => <div key={file.path}><span>{file.path}</span><small>{(file.bytes / 1024).toFixed(1)} KiB</small></div>)}</div></> : !error && <p role="status">正在核验文件归属…</p>}
    <p className="dialogStatus" role="alert">{error}</p>
    <footer className="batchActions"><button className="actionButton" disabled={busy} onClick={onClose}>取消</button><button className="actionButton danger" disabled={busy || !preview} onClick={() => void remove()}>{busy ? "正在删除…" : "删除以上文件和任务"}</button></footer>
  </section></div>;
}
