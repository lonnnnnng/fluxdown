// 作者: long。隔离浏览器夹具只验证交互时序，不连接用户队列、不伪装真实下载证据。
async (page) => {
  const origin = new URL(page.url()).origin;
  if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(origin)) throw new Error('Local preview required');
  await page.addInitScript(() => {
    localStorage.setItem('fluxdown.desktop.settings.v2', JSON.stringify({autoStart:false,notifyOnFinish:false,outputDir:'/isolated'}));
    const fixture = window.__followup = {runs:[], incoming:[], hold:false, resolve:null, tasks:[
      {id:'a',state:'paused',file_name:'selected.bin'}, {id:'b',state:'queued',file_name:'unselected.bin'}, {id:'c',state:'finished',file_name:'finished.bin'},
    ].map(t=>({...t,source:`https://example.invalid/${t.file_name}`,protocol:'http',support:{protocol:'http',backend:'built-in',executable:true},output_dir:'/isolated',created_at_ms:1,updated_at_ms:1,downloaded_bytes:0,total_bytes:100}))};
    window.__TAURI_INTERNALS__ = {invoke:async(command,args)=>{
      if(command==='list_downloads_delta') throw Error('unknown command');
      if(command==='list_downloads') return fixture.tasks.map(t=>({...t}));
      if(command==='default_output_dir') return '/isolated';
      if(command==='operate_downloads') return fixture.tasks.filter(t=>args.ids.includes(t.id)&&((args.action==='resume'&&t.state==='paused')||(args.action==='retry'&&t.state==='failed'))).map(t=>{t.state='queued';return {...t};});
      if(command==='run_queue_with_options') {fixture.runs.push(args.taskIds);for(const t of fixture.tasks) if(args.taskIds?.includes(t.id)) t.state='finished';return {started:args.taskIds?.length??0,finished:args.taskIds?.length??0,failed:0,handed_off:0};}
      if(command==='peek_incoming_downloads') {if(fixture.hold){fixture.hold=false;await new Promise(resolve=>fixture.resolve=resolve);}return [...fixture.incoming];}
      if(command==='acknowledge_incoming_downloads'){fixture.incoming=fixture.incoming.filter(s=>!args.sources.includes(s));return null;}
      if(command==='queue_maintenance'&&args.action==='preview') return {total:0,conflicts:0};
      if(command==='detect') return {protocol:'magnet',support:{protocol:'magnet',backend:'built-in',executable:true}};
      if(command==='metadata_preview') return {runtime:false,files:[],error:'isolated fixture'};
      return null;
    }};
  });
  await page.goto(origin);
  await page.getByRole('button',{name:'多选',exact:true}).click();
  await page.getByRole('checkbox',{name:'选择 selected.bin',exact:true}).check();
  await page.getByRole('button',{name:'继续',exact:true}).click();
  await page.waitForFunction(()=>window.__followup.runs.length===1);
  const first=await page.evaluate(()=>window.__followup.runs[0]);
  if(JSON.stringify(first)!=='["a"]') throw Error('batch scope expanded');
  await page.getByRole('button',{name:'重试失败任务',exact:true}).click();
  await page.waitForTimeout(400);
  if(await page.evaluate(()=>window.__followup.runs.length)!==1) throw Error('empty action started queue');
  await page.getByRole('button',{name:'退出多选',exact:true}).click();
  await page.getByRole('button',{name:'备份与诊断',exact:true}).click();
  const dialog=page.getByRole('dialog',{name:'备份与诊断'});
  await dialog.locator('input[type=file]').setInputFiles({name:'first.json',mimeType:'application/json',buffer:Buffer.from(JSON.stringify({format:'fluxdown-desktop',version:1,queue:{format:'fluxdown-queue',version:1,tasks:[]}}))});
  await dialog.getByRole('button',{name:'确认恢复'}).waitFor();
  await dialog.locator('input[type=file]').setInputFiles({name:'broken.json',mimeType:'application/json',buffer:Buffer.from('invalid')});
  await dialog.getByText('备份文件：broken.json').waitFor();
  if(await dialog.getByRole('button',{name:'确认恢复'}).count()) throw Error('old backup confirmation survived');
  await page.waitForTimeout(400);
  await page.screenshot({path:'output/playwright/followup-backup-error.png'});
  await dialog.getByRole('button',{name:'关闭',exact:true}).last().click();
  await page.evaluate(()=>{window.__followup.incoming=['magnet:?xt=urn:btih:1111111111111111111111111111111111111111'];window.__followup.hold=true;});
  await page.waitForFunction(()=>window.__followup.resolve!==null);
  await page.getByRole('button',{name:'新建',exact:true}).click();
  await page.evaluate(()=>window.__followup.resolve());
  await page.waitForTimeout(1200);
  await page.getByRole('dialog',{name:'新建任务'}).getByRole('button',{name:'关闭',exact:true}).click();
  await page.waitForFunction(()=>document.querySelector('textarea')?.value.includes('1111111111111111111111111111111111111111'));
  console.log('PASS: scoped batch, empty action, replaced backup, delayed incoming across dialog switch');
}
