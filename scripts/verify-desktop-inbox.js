// 作者: long。隔离 IPC 夹具验证确认消费；不读取用户队列，不把浏览器内存任务当成真实下载。
async (page) => {
  const origin=new URL(page.url()).origin;
  await page.addInitScript(()=>{
    localStorage.setItem('fluxdown.desktop.settings.v2',JSON.stringify({autoStart:false,notifyOnFinish:false,outputDir:'/isolated'}));
    const source='https://example.invalid/shared.torrent';
    const state=window.__inboxTest={sources:[source],acks:[],tasks:[],rejected:1,read:0};
    window.__TAURI_INTERNALS__={invoke:async(command,args)=>{
      if(command==='incoming_download_status') return {sources:[...state.sources],rejected:state.rejected,rejected_read:state.read};
      if(command==='mark_incoming_rejections_read') {state.rejected++;state.read=Math.max(state.read,args.through);return state.read;}
      if(command==='peek_incoming_downloads') return [...state.sources];
      if(command==='acknowledge_incoming_downloads') {state.acks.push(args.sources);state.sources=state.sources.filter(source=>!args.sources.includes(source));return null;}
      if(command==='list_downloads_delta') return null;
      if(command==='list_downloads') return state.tasks;
      if(command==='default_output_dir') return '/isolated';
      if(command==='metadata_preview') return {runtime:false,name:'shared',files:[{index:0,path:'sample.txt',name:'sample.txt',size:4,is_streamable:false}],trackers:[]};
      if(command==='detect') return {protocol:'torrent',support:{protocol:'torrent',backend:'built-in',executable:true}};
      if(command==='enqueue_download') {const task={...args.payload,id:'created-'+state.tasks.length,created_at_ms:1,updated_at_ms:1,protocol:'torrent',support:{protocol:'torrent',backend:'built-in',executable:true},state:'queued',downloaded_bytes:0,total_bytes:4};state.tasks.push(task);return task;}
      return null;
    }};
  });
  await page.goto(origin);
  await page.getByTestId('new-task-dialog').waitFor();
  if(await page.evaluate(()=>window.__inboxTest.acks.length)) throw Error('acknowledged before confirmation');
  await page.getByTestId('new-task-cancel').click();
  await page.waitForTimeout(1300);
  if(await page.getByTestId('new-task-dialog').count()) throw Error('deferred draft reopened automatically');
  if(await page.evaluate(()=>window.__inboxTest.sources.length)!==1) throw Error('cancel lost draft');
  await page.getByTestId('incoming-open').click();
  await page.getByRole('dialog',{name:'待处理导入'}).waitFor();
  await page.waitForTimeout(400);
  await page.screenshot({path:'output/playwright/desktop-inbox-20261202.png'});
  await page.getByRole('button',{name:'打开导入',exact:true}).click();
  await page.getByTestId('new-task-create').click();
  await page.getByTestId('torrent-selection-dialog').waitFor();
  await page.getByTestId('torrent-selection-confirm').click();
  await page.waitForFunction(()=>window.__inboxTest.sources.length===0);
  if(await page.evaluate(()=>window.__inboxTest.tasks.length)!==1) throw Error('task count incorrect');
  await page.evaluate(()=>window.__inboxTest.sources.push('https://example.invalid/original.torrent'));
  await page.getByTestId('new-task-dialog').waitFor();
  await page.getByTestId('new-task-source').fill('https://example.invalid/replacement.torrent');
  await page.getByTestId('new-task-create').click();
  await page.getByTestId('torrent-selection-confirm').click();
  await page.waitForFunction(()=>window.__inboxTest.tasks.length===2);
  if(!await page.evaluate(()=>window.__inboxTest.sources.includes('https://example.invalid/original.torrent'))) throw Error('edited draft acknowledged original');
  await page.getByTestId('incoming-open').click();
  await page.getByRole('button',{name:'舍弃导入'}).click();
  await page.getByRole('button',{name:'标为已读'}).click();
  await page.waitForFunction(()=>window.__inboxTest.read===1);
  await page.getByText('1 项未接收',{exact:false}).waitFor();
  console.log('PASS: defer, confirm, edited source retained, independent rejection acknowledgement');
}
