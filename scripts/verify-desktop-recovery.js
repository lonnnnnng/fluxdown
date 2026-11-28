// 作者: long。只在隔离浏览器注入 IPC 夹具，不访问真实下载队列；模拟失败读取和迟到操作响应。
async (page) => {
  const origin = new URL(page.url()).origin;
  if (!/^http:\/\/(127\.0\.0\.1|localhost):\d+$/.test(origin)) throw new Error('Local preview required');
  await page.addInitScript(() => {
    localStorage.setItem('fluxdown.desktop.settings.v2', JSON.stringify({ refreshIntervalMs: 300, notifyOnFinish: false }));
    const task = {id:'review',source:'https://example.invalid/a.bin',protocol:'http',support:{protocol:'http',backend:'built-in',executable:true},state:'running',output_dir:'/isolated',file_name:'a.bin',total_bytes:1024,downloaded_bytes:512,current_speed_bytes_per_second:12,created_at_ms:1,updated_at_ms:1,revision:1};
    const fixture = window.__recovery = { task, calls:0, pause:null, start:null };
    window.__TAURI_INTERNALS__ = {invoke:async (command) => {
      if(command==='list_downloads_delta') {
        if (++fixture.calls===1) throw new Error('temporary store read failure');
        return {base_cursor:null,cursor:String(fixture.calls),reset:true,changed:[{...task}],removed:[],order:[task.id]};
      }
      if(command==='default_output_dir') return '/isolated';
      if(command==='doctor') return {backends:[],protocols:[]};
      if(command==='pause_download') {
        task.state='paused'; task.revision++;
        const snapshot={...task};
        await new Promise(resolve=>fixture.pause=resolve);
        return snapshot;
      }
      if(command==='start_download_with_options') {
        task.state='running'; task.revision++;
        await new Promise(resolve=>fixture.start=resolve);
        return {task:{...task},summary:null};
      }
      if(command==='check_update') return {current_version:'1.0.29',latest_version:'1.0.29',has_update:false,release_url:'https://example.invalid/releases'};
      return null;
    }};
  });
  await page.goto(origin);
  await page.getByRole('alert').waitFor();
  await page.waitForFunction(()=>window.__recovery.calls>=2);
  const row=page.locator('[data-task-id="review"]');
  await row.waitFor();
  if(await page.getByRole('alert').count()) throw new Error('Recovered query retained error');
  await row.click();
  await page.waitForFunction(()=>typeof window.__recovery.pause==='function');
  await page.getByRole('button',{name:'刷新列表',exact:true}).click();
  await page.waitForFunction(()=>document.querySelector('[data-task-id="review"]')?.dataset.taskState==='paused');
  await row.click();
  await page.waitForFunction(()=>typeof window.__recovery.start==='function');
  await page.evaluate(()=>window.__recovery.pause());
  await page.waitForTimeout(500);
  if(await row.getAttribute('data-task-state')!=='running') throw new Error('Late pause overwrote newer start');
  await page.getByRole('button',{name:'检查更新',exact:true}).click();
  await page.getByRole('dialog',{name:'检查更新'}).waitFor();
  if(await page.evaluate(()=>document.activeElement?.getAttribute('data-testid'))!=='update-header-close') throw new Error('Update focus missing');
  await page.keyboard.press('Escape');
  if(await page.getByRole('dialog',{name:'检查更新'}).count()) throw new Error('Escape did not close update');
  await page.evaluate(()=>window.__recovery.start());
  return {passed:['initial failure visible','idle queue retries','success clears error','late pause does not undo start','update initial focus','Escape closes update']};
}
