import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import ts from 'typescript';

const source = readFileSync(new URL('../apps/desktop/src/queueSnapshot.ts', import.meta.url), 'utf8');
const { outputText } = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.ESNext, target: ts.ScriptTarget.ES2023 } });
const { applyQueueDelta } = await import(`data:text/javascript;base64,${Buffer.from(outputText).toString('base64')}`);

test('failed single click preserves checkpoint while explicit completed restart and idle observation remain available', async () => {
  const source = readFileSync(new URL('../apps/desktop/src/queuePolicy.ts', import.meta.url), 'utf8');
  const {outputText} = ts.transpileModule(source, {compilerOptions: {module: ts.ModuleKind.ESNext}});
  const {clickRestartsTask, queueRefreshInterval} = await import(`data:text/javascript;base64,${Buffer.from(outputText).toString('base64')}`);
  for (const state of ['failed', 'paused', 'queued']) assert.equal(clickRestartsTask(state), false);
  for (const state of ['finished', 'handed-off']) assert.equal(clickRestartsTask(state), true);
  assert.equal(queueRefreshInterval(false, false, 1000), 5000);
  assert.equal(queueRefreshInterval(true, false, 1000), 1000);
  assert.equal(queueRefreshInterval(true, true, 300), 2000);
});

test('displayed waiting order matches priority and FIFO without moving completed rows',async()=>{
  const source=readFileSync(new URL('../apps/desktop/src/queueOrder.ts',import.meta.url),'utf8');
  const {outputText}=ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.ESNext,target:ts.ScriptTarget.ES2023}});
  const {orderWaitingTasks}=await import(`data:text/javascript;base64,${Buffer.from(outputText).toString('base64')}`);
  const values=[{id:'new',state:'queued',created_at_ms:200},{id:'done',state:'finished',created_at_ms:50},{id:'old',state:'queued',created_at_ms:100},{id:'high',state:'queued',created_at_ms:300,queue_priority:1}];
  assert.deepEqual(orderWaitingTasks(values,400).map(task=>task.id),['high','done','old','new']);
  values[0].queue_order=1;
  assert.deepEqual(orderWaitingTasks(values,400).map(task=>task.id),['high','done','new','old']);
  const now=10_000_000;
  const recent={id:'high',state:'queued',created_at_ms:now,queued_at_ms:now,queue_priority:1};
  const old={id:'old',state:'queued',created_at_ms:1,updated_at_ms:now,queued_at_ms:now,queue_priority:-1};
  assert.deepEqual(orderWaitingTasks([old,recent],now).map(task=>task.id),['high','old']);
  old.queued_at_ms=now-3600000;
  assert.deepEqual(orderWaitingTasks([old,recent],now).map(task=>task.id),['old','high']);
  old.state='paused';
  assert.deepEqual(orderWaitingTasks([old,recent],now).map(task=>task.id),['high','old']);
});

test('unchanged rows retain identity; changes, removals and order reconcile', () => {
  const a = { id: 'a', bytes: 1 };
  const b = { id: 'b', bytes: 2 };
  const initial = { cursor: '1', tasks: [a, b] };
  const unchanged = applyQueueDelta(initial, { base_cursor: '1', cursor: '1', reset: false, changed: [], removed: [], order: null });
  assert.equal(unchanged.tasks, initial.tasks);
  const changed = applyQueueDelta(initial, { base_cursor: '1', cursor: '2', reset: false, changed: [{ id: 'b', bytes: 3 }], removed: [], order: null });
  assert.equal(changed.tasks[0], a);
  assert.equal(changed.tasks[1].bytes, 3);
  const replaced = applyQueueDelta(changed, { base_cursor: '2', cursor: '3', reset: false, changed: [{ id: 'c', bytes: 4 }], removed: ['a'], order: ['c', 'b'] });
  assert.deepEqual(replaced.tasks.map((task) => task.id), ['c', 'b']);
  assert.equal(replaced.tasks[1], changed.tasks[1]);
});

test('stale, incomplete and duplicate orders fail; reset discards previous state', () => {
  const initial = { cursor: 'new', tasks: [{ id: 'a' }] };
  const delta = { base_cursor: 'old', cursor: 'next', reset: false, changed: [], removed: [], order: null };
  assert.throws(() => applyQueueDelta(initial, delta));
  assert.throws(() => applyQueueDelta(initial, { ...delta, base_cursor: 'new', order: ['unknown'] }));
  assert.throws(() => applyQueueDelta(initial, { ...delta, base_cursor: 'new', order: ['a', 'a'] }));
  assert.deepEqual(applyQueueDelta(initial, { ...delta, reset: true, changed: [{ id: 'restored' }], order: ['restored'] }).tasks, [{ id: 'restored' }]);
});
