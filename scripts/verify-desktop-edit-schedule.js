// 作者: long。隔离前端契约测试不连接用户队列，真实下载由核心和设备测试单独校验。
async (page) => {
  await page.addInitScript(() => {
    localStorage.setItem('fluxdown.desktop.settings.v2', JSON.stringify({autoStart: false, notifyOnFinish: false, outputDir: '/isolated'}));
    const task = {id:'editable',revision:1,source:'https://example.invalid/old.bin',file_name:'old.bin',state:'paused',output_dir:'/isolated',protocol:'https',support:{protocol:'https',backend:'built-in',executable:true},downloaded_bytes:0,created_at_ms:1,updated_at_ms:1};
    const fixture = window.__editProbe = { tasks:[task], runs:[], edits:[], reject:true };
    window.__TAURI_INTERNALS__ = {invoke:async(command,args)=> {
      if(command==='list_downloads_delta') throw Error('unknown command');
      if(command==='list_downloads') return fixture.tasks.map(task=>({...task}));
      if(command==='default_output_dir') return '/isolated';
      if(command==='peek_incoming_downloads') return [];
      if(command==='edit_download') {
        fixture.edits.push(args.edit);
        if(fixture.reject) throw Error('下载仍在停止，请稍后保存');
        const value=fixture.tasks.find(t=>t.id===args.edit.id);
        Object.assign(value,{source:args.edit.source,file_name:args.edit.fileName,output_dir:args.edit.outputDir,scheduled_at_ms:args.edit.scheduledAtMs,revision:value.revision+1,state:args.edit.scheduledAtMs?'queued':'paused'});
        return {...value};
      }
      if(command==='run_queue_with_options') {
        fixture.runs.push(args.taskIds);
        for(const t of fixture.tasks) if(args.taskIds?.includes(t.id)) {t.state='finished';t.scheduled_at_ms=null;}
        return {started:args.taskIds.length,finished:args.taskIds.length,failed:0,handed_off:0};
      }
      return null;
    }};
  });
  await page.reload();
  await page.getByText('old.bin',{exact:true}).first().waitFor();
  await page.getByTestId('task-more-button').click();
  await page.getByRole('button',{name:'属性',exact:true}).click();
  await page.getByRole('button',{name:'编辑与预约',exact:true}).click();
  const dialog=page.getByRole('dialog',{name:'编辑与预约'});
  await dialog.getByRole('textbox',{name:'下载链接',exact:true}).fill('https://example.invalid/renewed.bin');
  await dialog.getByRole('button',{name:'保存',exact:true}).click();
  await dialog.getByRole('alert').getByText('下载仍在停止，请稍后保存').waitFor();
  if(await dialog.getByRole('button',{name:'保存',exact:true}).isDisabled()) throw Error('error leaves dialog busy');
  await page.evaluate(()=>window.__editProbe.reject=false);
  await dialog.getByRole('textbox',{name:'预约开始',exact:true}).fill('2020-01-01T00:00');
  await dialog.getByRole('button',{name:'保存',exact:true}).click();
  await dialog.getByRole('alert').getByText('预约时间必须晚于当前时间').waitFor();
  const local = new Date(Date.now()+3600000);
  const pad=n=>String(n).padStart(2,'0');
  const value=`${local.getFullYear()}-${pad(local.getMonth()+1)}-${pad(local.getDate())}T${pad(local.getHours())}:${pad(local.getMinutes())}`;
  await dialog.getByRole('textbox',{name:'预约开始',exact:true}).fill(value);
  await page.waitForTimeout(350);
  await page.screenshot({path:'output/playwright/edit-schedule-dialog.png'});
  await dialog.getByRole('button',{name:'保存',exact:true}).click();
  await page.getByText('预约中',{exact:true}).waitFor();
  if(await page.evaluate(()=>window.__editProbe.runs.length)) throw Error('schedule started early');
  await page.evaluate(()=>window.__editProbe.tasks[0].scheduled_at_ms=Date.now()-1);
  await page.getByRole('button',{name:'刷新列表',exact:true}).click();
  await page.waitForFunction(()=>window.__editProbe.runs.length===1);
  if(JSON.stringify(await page.evaluate(()=>window.__editProbe.runs[0]))!=='["editable"]') throw Error('schedule scope expanded');
  await page.getByText('已完成',{exact:true}).first().waitFor();
  return {result:'PASS',checks:['edit error recovery','past date rejection','future schedule','due task scope']};
}
