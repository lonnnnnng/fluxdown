import { ArrowDownToLine, ArrowUpToLine, Pause, Play, RefreshCw, Trash2, X } from "lucide-react";

export function BatchActions({ count, busy, onAction, onClose, onSelectAll }: { count:number; busy:boolean; onAction:(action:string)=>void; onClose:()=>void; onSelectAll:()=>void }) {
  return <div className="batchActions" role="toolbar" aria-label="批量任务操作">
    <span>已选 {count}</span>
    <button className="actionButton" disabled={busy} onClick={onSelectAll}>全选当前列表</button>
    {[
      ["pause", "暂停", Pause], ["resume", "继续", Play], ["retry", "重试失败任务", RefreshCw],
      ["first", "移至队首", ArrowUpToLine], ["last", "移至队尾", ArrowDownToLine], ["remove", "移除记录", Trash2],
    ].map(([action, title, Component]) => { const Glyph = Component as typeof Pause; return <button className="iconButton" key={action as string} title={title as string} aria-label={title as string} disabled={busy || !count} onClick={() => onAction(action as string)}><Glyph size={17}/></button>; })}
    <select aria-label="任务优先级" disabled={busy || !count} value="" onChange={(event) => onAction(event.target.value)}><option value="" disabled>优先级</option><option value="high">高</option><option value="normal">普通</option><option value="low">低</option></select>
    <button className="iconButton" disabled={busy} aria-label="退出多选" onClick={onClose}><X size={17}/></button>
  </div>;
}
