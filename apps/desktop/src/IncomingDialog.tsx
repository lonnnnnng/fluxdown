import { useState } from "react";
import { X, Trash2, ArrowUpRight } from "lucide-react";

export function IncomingDialog({sources, rejected, error, onOpen, onDiscard, onClose, onRead}: {
  sources: string[]; rejected: number; error: string;
  onOpen: (source: string) => void;
  onDiscard: (source: string) => Promise<void>;
  onClose: () => void;
  onRead: () => Promise<void>;
}) {
  const [busy, setBusy] = useState<string | null>(null);
  const [failure, setFailure] = useState("");
  async function discard(source: string) {
    if (busy) return;
    setBusy(source); setFailure("");
    try { await onDiscard(source); }
    catch { setFailure("未能移除，请稍后重试"); }
    finally { setBusy(null); }
  }
  return <div className="modalBackdrop" onMouseDown={onClose}>
    <section className="taskDialog incomingDialog" role="dialog" aria-modal="true" aria-label="待处理导入" onKeyDown={event=>{if(event.key==='Escape')onClose();}} onMouseDown={event=>event.stopPropagation()}>
      <header className="dialogHeader"><h2>待处理导入 · {sources.length}</h2><button autoFocus aria-label="关闭" title="关闭" onClick={onClose}><X size={18}/></button></header>
      <div className="dialogBody" style={{overflowY:"auto",maxHeight:"60vh"}}>
        {(failure || error) && <p role="alert">{failure || error}</p>}
        {rejected>0 && <p role="status">{rejected} 项未接收：格式不支持或收件箱已满 <button onClick={()=>{void onRead().catch(()=>setFailure("未能标记已读，请重试"));}}>标为已读</button></p>}
        {!sources.length && <p>没有待处理的导入</p>}
        {sources.map(source=><div key={source} className="incomingRow">
          <span style={{flex:1, minWidth:0, overflowWrap:"anywhere"}}>{source}</span>
          <button className="iconButton" aria-label="打开导入" title="打开导入" disabled={busy!==null} onClick={()=>onOpen(source)}><ArrowUpRight size={18}/></button>
          <button className="iconButton" aria-label="舍弃导入" title="舍弃导入" disabled={busy!==null} onClick={()=>void discard(source)}><Trash2 size={18}/></button>
        </div>)}
      </div>
      <footer className="dialogFooter"><button onClick={onClose}>稍后处理</button></footer>
    </section>
  </div>;
}
