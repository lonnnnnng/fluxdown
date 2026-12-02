import { spawn, spawnSync } from 'node:child_process';
import { resolve } from 'node:path';

const serial=process.argv[2];
if(!serial || !/^[a-zA-Z0-9:-]+$/.test(serial)) throw new Error('需要明确的 Android 设备 serial');
const root=resolve(import.meta.dirname,'..');
// 作者: long。沿用包名隔离构建守卫，在测试就绪的准确时刻注入系统分享，避免人工等待错过短测试窗口。
const child=spawn(process.execPath,[resolve(root,'scripts/verify-android-integration.mjs'),serial,'integration_test/persistent_inbox_test.dart'],{cwd:root,stdio:['ignore','pipe','pipe']});
let output='',sent=false,failed=false;
child.stdout.on('data',chunk=>{
  process.stdout.write(chunk); output=(output+chunk).slice(-8192);
  if(!sent && output.includes('INBOX_READY_FOR_ANDROID_SHARE')) {
    sent=true;
    const command="am start -a android.intent.action.SEND -t text/plain -p dev.fluxdown.mobile.validation --es android.intent.extra.TEXT 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=fluxdown-inbox-persistence-smoke'";
    const result=spawnSync('adb',['-s',serial,'shell',command],{encoding:'utf8'});
    process.stdout.write(result.stdout); process.stderr.write(result.stderr);
    failed=result.status!==0 || /Error:/.test(result.stdout+result.stderr);
  }
});
child.stderr.on('data',chunk=>process.stderr.write(chunk));
child.on('exit',code=>{process.exitCode=code || (!sent || failed ? 1:0);});
