// 作者: long。隔离浏览器中的队列性能/交互夹具，不连接真实 Tauri，不创建真实下载任务。
async (page) => {
  const origin = new URL(page.url()).origin;
  if (!/^http:\/\/(127\.0\.0\.1|localhost):\d+$/.test(origin)) throw new Error('Local preview required');
  const results = [];
  const check = (condition, name) => { if (!condition) throw new Error(name); results.push(name); };
  const errors = [];
  page.on('pageerror', (error) => errors.push(error.message));
  await page.addInitScript(() => {
    localStorage.setItem('fluxdown.desktop.settings.v2', JSON.stringify({ refreshIntervalMs: 300, notifyOnFinish: false }));
    const tasks = Array.from({ length: 1000 }, (_, index) => ({
      id: `perf-${index}`, source: `https://example.invalid/performance/${index}.bin`, protocol: 'http',
      support: { protocol: 'http', backend: 'built-in', executable: true }, state: index === 0 ? 'running' : 'finished',
      output_dir: '/isolated-browser-only', file_name: index % 7 === 0 ? `${index}-完整长文件名称-`.repeat(16) + '.mp4' : `${index}-测试文件.bin`,
      total_bytes: 1024, downloaded_bytes: index === 0 ? 256 : 1024, current_speed_bytes_per_second: index === 0 ? 10 : 0,
      created_at_ms: 1000 + index, updated_at_ms: 1000, revision: 0,
    }));
    const fixture = window.__largeQueue = { tasks, revision: 1, previous: null, calls: 0, inFlight: 0, peak: 0, delay: 0, hold: null };
    window.__TAURI_INTERNALS__ = { invoke: async (command, args) => {
      if (command === 'default_output_dir') return '/isolated-browser-only';
      if (command === 'doctor') return { backends: [], protocols: [] };
      if (command === 'list_downloads_delta') {
        fixture.calls++; fixture.inFlight++; fixture.peak = Math.max(fixture.peak, fixture.inFlight);
        const snapshot = fixture.tasks.map((task) => ({ ...task }));
        const cursor = String(fixture.revision);
        const previous = fixture.previous;
        const reset = !previous || args.cursor !== previous.cursor;
        const order = snapshot.map((task) => task.id);
        const changed = reset ? snapshot : snapshot.filter((task) => JSON.stringify(task) !== JSON.stringify(previous.tasks.find((old) => old.id === task.id)));
        const removed = reset ? [] : previous.tasks.filter((old) => !snapshot.some((task) => task.id === old.id)).map((task) => task.id);
        fixture.previous = { cursor, tasks: snapshot };
        if (fixture.hold === 'next') await new Promise((resolve) => { fixture.hold = resolve; });
        if (fixture.delay) await new Promise((resolve) => setTimeout(resolve, fixture.delay));
        fixture.inFlight--;
        return { base_cursor: args.cursor, cursor, reset, changed, removed,
          order: reset || JSON.stringify(previous?.tasks.map((task) => task.id)) !== JSON.stringify(order) ? order : null };
      }
      if (command === 'pause_download') {
        const task = fixture.tasks.find((task) => task.id === args.id);
        task.state = 'paused'; task.revision++; fixture.revision++;
        return { ...task };
      }
      if (command === 'remove_download') {
        fixture.tasks = fixture.tasks.filter((task) => task.id !== args.id); fixture.revision++;
        return null;
      }
      if (command === 'run_queue_with_options') return { tasks: [{ task: fixture.tasks[0] }], finished: 0, handed_off: 0, failed: 0 };
      return null;
    }};
  });
  await page.setViewportSize({ width: 1280, height: 820 });
  await page.goto(origin);
  const list = page.getByTestId('task-list');
  const row = (index) => page.locator(`[data-task-id="perf-${index}"]`);
  await row(0).waitFor();
  const mounted = await page.getByTestId('task-row').count();
  check(mounted < 40 && mounted > 0, `1000 tasks mount ${mounted} rows`);
  check(await page.locator('.queueSegments').innerText().then((value) => value.includes('1000')), 'counts include all tasks');
  await page.evaluate(() => { window.__largeQueue.tasks[0].downloaded_bytes = 512; window.__largeQueue.revision++; });
  await page.waitForFunction(() => document.querySelector('[data-task-id="perf-0"] .statusPill')?.textContent === '50%');
  results.push('delta updates visible progress');

  for (const width of [1280, 980, 640]) {
    await page.setViewportSize({ width, height: 820 });
    await list.evaluate((element) => { element.scrollTop = 0; });
    await row(0).waitFor();
    await page.waitForTimeout(250);
    const layout = await list.evaluate((element) => {
      const rows = [...element.querySelectorAll('.virtualTaskItem')].sort((a, b) => Number(a.dataset.index) - Number(b.dataset.index));
      return { overflow: element.scrollWidth > element.clientWidth,
        overlap: rows.some((item, index) => index > 0 && Number(item.dataset.index) === Number(rows[index - 1].dataset.index) + 1 && Math.abs(item.getBoundingClientRect().top - rows[index - 1].getBoundingClientRect().bottom) > 1),
        clipped: [...element.querySelectorAll('.taskName strong')].some((name) => name.scrollHeight > name.clientHeight + 1) };
    });
    check(!layout.overflow && !layout.overlap && !layout.clipped, `long names measure without overlap at ${width}px`);
    await page.screenshot({ path: `output/playwright/large-queue-${width}.png` });
  }
  await page.setViewportSize({ width: 1280, height: 820 });
  await row(0).focus();
  await page.keyboard.press('End');
  await page.waitForFunction(() => document.activeElement?.getAttribute('data-task-id') === 'perf-999');
  check(await row(999).isVisible(), 'End focuses last virtual row');
  await page.keyboard.press('Home');
  await page.waitForFunction(() => document.activeElement?.getAttribute('data-task-id') === 'perf-0');
  results.push('Home restores first row');
  for (let index = 0; index < 18; index++) {
    await page.keyboard.press('Tab');
    await page.keyboard.press('Tab');
  }
  check(await row(18).evaluate((element) => element === document.activeElement), 'Tab crosses virtual window without losing focus');
  await row(18).getByTestId('task-more-button').click();
  await page.getByRole('dialog', { name: '任务操作' }).waitFor();
  await page.setViewportSize({ width: 980, height: 820 });
  await page.waitForTimeout(250);
  await list.evaluate((element) => { element.scrollTop = element.scrollHeight; });
  check(await row(18).count() === 1, 'menu anchor remains mounted while scrolling');
  await page.keyboard.press('Escape');
  check(await row(18).getByTestId('task-more-button').evaluate((element) => element === document.activeElement), 'menu close restores original focus');
  await page.setViewportSize({ width: 1280, height: 820 });

  const search = page.getByPlaceholder('搜索文件名、协议或来源');
  await search.fill('999-测试文件');
  await row(999).waitFor();
  check(await page.getByTestId('task-row').count() === 1, 'search reaches an initially unmounted task');
  await search.fill('no-such-file-unique');
  await page.getByText('没有匹配的任务', { exact: true }).waitFor();
  await search.fill('');
  await row(0).waitFor();
  results.push('empty search and restored queue render correctly');

  // 作者: long。响应时间长于轮询间隔时也必须持续应用结果，且不产生重叠查询。
  await page.evaluate(() => { window.__largeQueue.delay = 700; window.__largeQueue.tasks[0].downloaded_bytes = 768; window.__largeQueue.revision++; });
  await page.waitForFunction(() => document.querySelector('[data-task-id="perf-0"] .statusPill')?.textContent === '75%');
  check(await page.evaluate(() => window.__largeQueue.peak) === 1, 'slow polls remain single-flight and update progress');
  await page.getByRole('button', { name: '开始队列', exact: true }).click();
  await page.waitForFunction(() => [...document.querySelectorAll('button')].some((button) => button.textContent.includes('开始队列') && !button.disabled));
  results.push('manual queue command settles even while polling is slower than interval');
  await page.evaluate(() => { window.__largeQueue.delay = 0; window.__largeQueue.hold = 'next'; });
  await page.waitForFunction(() => typeof window.__largeQueue.hold === 'function');
  await row(0).click();
  await page.waitForFunction(() => document.querySelector('[data-task-id="perf-0"]')?.getAttribute('data-state') === 'paused');
  await page.evaluate(() => { const release = window.__largeQueue.hold; window.__largeQueue.hold = null; release(); });
  await page.waitForTimeout(900);
  check(await row(0).getAttribute('data-state') === 'paused', 'old response cannot undo pause');
  await row(0).click({ button: 'right' });
  await page.getByRole('dialog', { name: '任务操作' }).getByRole('button', { name: '删除', exact: true }).click();
  await page.getByRole('button', { name: '刷新列表', exact: true }).click();
  await page.waitForFunction(() => !document.querySelector('[data-task-id="perf-0"]'));
  check(await page.locator('.queueSegments').innerText().then((value) => value.includes('999')), 'deletion updates rows and global counts');
  check(errors.length === 0, `no browser errors: ${errors.join('; ')}`);
  return { passed: results.length, checks: results };
}
