import { useMemo, useRef, useState } from "react";
import { FileText, X } from "lucide-react";

export function BatchImportDialog({ existing, onConfirm, onClose }: {
  existing: string[]; onConfirm: (sources: string[]) => void; onClose: () => void;
}) {
  const [text, setText] = useState("");
  const [error, setError] = useState("");
  const picker = useRef<HTMLInputElement>(null);
  const preview = useMemo(() => {
    const seen = new Set(existing.map((value) => value.trim()));
    return text.split(/\r?\n/).map((source) => source.trim()).filter(Boolean).slice(0,201).map((source) => {
      let status = "待确认";
      if (source.length > 8192 || !/^(https?|webdavs?|ftps?|sftp|smb|magnet|ed2k):/i.test(source)) status = "链接无效";
      else if (seen.has(source)) status = "重复链接";
      seen.add(source);
      return { source, status };
    });
  }, [text, existing]);
  const valid = preview.filter((item) => item.status === "待确认");
  return <div className="modalBackdrop" onClick={onClose}>
    <section className="taskDialog batchImportDialog" role="dialog" aria-modal="true" aria-label="批量导入" onKeyDown={(event) => {if(event.key === "Escape") onClose();}} onClick={(event) => event.stopPropagation()}>
      <header className="dialogHeader"><h2>批量导入</h2><button className="iconButton" aria-label="关闭" onClick={onClose}><X size={18}/></button></header>
      <div className="batchImportBody">
        <textarea autoFocus rows={6} maxLength={1048576} value={text} aria-label="下载链接，每行一条" placeholder="下载链接，每行一条（最多200条）" onChange={(event) => setText(event.target.value)} />
        <input ref={picker} hidden type="file" accept=".txt,text/plain" onChange={async (event) => {
          const file = event.target.files?.[0];
          if (!file) return;
          if (file.size > 1024 * 1024) { setError("TXT 文件不能超过 1 MiB"); return; }
          try { setText(await file.text()); setError(""); } catch { setError("无法读取 TXT 文件"); }
        }}/>
        <button className="actionButton" onClick={() => picker.current?.click()}><FileText size={16}/>导入 TXT</button>
        <div className="batchImportPreview">{preview.map((item, index) => <div key={index}><span>{item.source}</span><small>{item.status}</small></div>)}</div>
        {error && <p role="alert">{error}</p>}
      </div>
      <footer className="batchActions"><button className="actionButton" onClick={onClose}>取消</button><button className="actionButton primary" disabled={!valid.length || preview.length > 200} onClick={() => onConfirm(valid.map((item) => item.source))}>逐项确认 ({valid.length}/200)</button></footer>
    </section>
  </div>;
}
