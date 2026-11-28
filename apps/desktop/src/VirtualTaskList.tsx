import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { KeyboardEvent, ReactNode } from "react";
import { defaultRangeExtractor, useVirtualizer } from "@tanstack/react-virtual";
import type { Range } from "@tanstack/react-virtual";

export function VirtualTaskList<T extends { id: string }>({ items, pinnedId, renderItem, empty }: {
  items: T[];
  pinnedId: string | null;
  renderItem: (task: T) => ReactNode;
  empty: ReactNode;
}) {
  "use no memo";
  // 作者: long。Virtualizer 的测量状态是可变实例，不能由 React Compiler 缓存其渲染结果。
  const container = useRef<HTMLDivElement>(null);
  const [measurementEpoch, setMeasurementEpoch] = useState(0);
  const [focusedId, setFocusedId] = useState<string | null>(null);
  const [pendingFocus, setPendingFocus] = useState<{ id: string; last: boolean } | null>(null);
  const indices = useMemo(() => new Map(items.map((task, index) => [task.id, index])), [items]);
  const getItemKey = useCallback((index: number) => items[index].id, [items]);
  const rangeExtractor = useCallback((range: Range) => {
    const visible = new Set(defaultRangeExtractor(range));
    // 作者: long。菜单锚点和键盘焦点必须保留在 DOM，否则滚动后菜单关闭会失去原焦点。
    for (const id of [pinnedId, focusedId, pendingFocus?.id]) {
      const index = id == null ? undefined : indices.get(id);
      if (index !== undefined) visible.add(index);
    }
    return [...visible].sort((a, b) => a - b);
  }, [indices, pinnedId, focusedId, pendingFocus]);
  // eslint-disable-next-line react-hooks/incompatible-library -- 作者: long。组件已禁用自动缓存，测量实例只在本组件内使用。
  const virtualizer = useVirtualizer({
    count: items.length,
    getScrollElement: () => container.current,
    getItemKey,
    estimateSize: () => 96,
    overscan: 6,
    rangeExtractor,
    measureElement: (element, entry) => entry?.borderBoxSize?.[0]?.blockSize ?? element.getBoundingClientRect().height,
  });

  useEffect(() => {
    const element = container.current;
    if (!element) return;
    let width = element.clientWidth;
    const observer = new ResizeObserver(() => {
      if (element.clientWidth === width) return;
      width = element.clientWidth;
      // 作者: long。长名称和窄窗口会改变行高，宽度变化后清除离屏行的旧测量。
      // 高度未变的节点不会再次触发 ResizeObserver；只重建可见区节点，确保宽度变化后都重新登记。
      const focused = document.activeElement as HTMLElement | null;
      const focusedRow = focused?.closest<HTMLElement>("[data-task-id]");
      if (focusedRow && element.contains(focusedRow) && focusedRow.dataset.taskId) {
        setPendingFocus({ id: focusedRow.dataset.taskId, last: focused?.tagName === "BUTTON" });
      }
      virtualizer.measure();
      setMeasurementEpoch((value) => value + 1);
    });
    observer.observe(element);
    return () => observer.disconnect();
  }, [virtualizer]);

  useLayoutEffect(() => {
    if (!pendingFocus) return;
    const index = indices.get(pendingFocus.id);
    const wrapper = index === undefined ? null : container.current?.querySelector<HTMLElement>(`[data-index="${index}"]`);
    const target = pendingFocus.last ? wrapper?.querySelector<HTMLElement>("button") : wrapper?.querySelector<HTMLElement>("article");
    if (index !== undefined && target) {
      virtualizer.scrollToIndex(index, { align: "auto" });
      target.focus({ preventScroll: true });
    }
  }, [pendingFocus, indices, virtualizer]);

  function navigate(event: KeyboardEvent<HTMLDivElement>) {
    const target = event.target as HTMLElement;
    const row = target.closest<HTMLElement>("[data-task-id]");
    const index = row?.dataset.taskId ? indices.get(row.dataset.taskId) : undefined;
    if (index === undefined) return;
    let next: number | undefined;
    let last = false;
    if (event.key === "ArrowDown") next = index + 1;
    if (event.key === "ArrowUp") next = index - 1;
    if (event.key === "Home") next = 0;
    if (event.key === "End") next = items.length - 1;
    if (event.key === "Tab") {
      if (event.shiftKey && target === row) { next = index - 1; last = true; }
      else if (!event.shiftKey && target.closest("button")) next = index + 1;
    }
    if (next === undefined || next < 0 || next >= items.length) return;
    event.preventDefault();
    virtualizer.cancelScroll();
    setPendingFocus({ id: items[next].id, last });
  }

  return <div ref={container} className="taskList virtualTaskList" data-testid="task-list" tabIndex={-1}
    onKeyDown={navigate}
    onFocusCapture={(event) => {
      const id = (event.target as HTMLElement).closest<HTMLElement>("[data-task-id]")?.dataset.taskId;
      if (id) { setFocusedId(id); setPendingFocus(null); }
    }}
    onBlurCapture={(event) => {
      if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setFocusedId(null);
    }}>
    {items.length === 0 ? empty : <div key={measurementEpoch} className="virtualTaskCanvas" style={{ height: virtualizer.getTotalSize() }} role="list">
      {virtualizer.getVirtualItems().map((row) => <div key={row.key} ref={virtualizer.measureElement} data-index={row.index}
        className={`virtualTaskItem${row.index === items.length - 1 ? " lastTask" : ""}`} role="listitem" aria-posinset={row.index + 1} aria-setsize={items.length}
        style={{ transform: `translateY(${row.start}px)` }}>
        {renderItem(items[row.index])}
      </div>)}
    </div>}
  </div>;
}
