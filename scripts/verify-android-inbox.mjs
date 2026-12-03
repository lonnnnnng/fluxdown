import { spawn, spawnSync } from 'node:child_process';
import { resolve } from 'node:path';

const serial=process.argv[2];
if(!serial || !/^[a-zA-Z0-9:-]+$/.test(serial)) throw new Error('需要明确的 Android 设备 serial');
const root=resolve(import.meta.dirname,'..');
const profile=process.argv[3]==='--queue-profile';
const entry=profile?'integration_test/queue_progress_device_test.dart':'integration_test/persistent_inbox_test.dart';
// 作者: long。沿用包名隔离构建守卫，在测试就绪的准确时刻注入系统分享，避免人工等待错过短测试窗口。
const foreground=profile && process.env.FLUXDOWN_PROFILE_ALLOW_NOTIFICATIONS==='1';
const child=spawn(process.execPath,[resolve(root,'scripts/verify-android-integration.mjs'),serial,entry,...(foreground?['--dart-define=FLUXDOWN_REQUIRE_FOREGROUND=true']:[])],{cwd:root,env:{...process.env,FLUXDOWN_ANDROID_TEST_MODE:profile?'profile':'debug'},stdio:['ignore','pipe','pipe']});
let output='',sent=false,failed=false;
child.stdout.on('data',chunk=>{
  process.stdout.write(chunk); output=(output+chunk).slice(-8192);
  const url=profile
    ? output.match(/QUEUE_UI_SHARE_READY (http:\/\/127\.0\.0\.1:(\d+)\/redmi-progress-\2\.bin)(?=\s)/)?.[1]
    : output.includes('INBOX_READY_FOR_ANDROID_SHARE') && 'magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=fluxdown-inbox-persistence-smoke';
  if(!sent && url) {
    sent=true;
    if(foreground) {
      // 作者: long。仅对已核名的隔离包预授权，采样前排除系统弹框遮挡；普通分享验收保留系统默认权限。
      const version=spawnSync('adb',['-s',serial,'shell','getprop','ro.build.version.sdk'],{encoding:'utf8'});
      if(version.status!==0) {failed=true; return;}
      if(Number(version.stdout.trim())>=33) {
        const grant=spawnSync('adb',['-s',serial,'shell','pm','grant','dev.fluxdown.mobile.validation','android.permission.POST_NOTIFICATIONS'],{encoding:'utf8'});
        if(grant.status!==0) {process.stderr.write(grant.stderr);failed=true;return;}
      }
    }
    const command=`am start -a android.intent.action.SEND -t text/plain -p dev.fluxdown.mobile.validation --es android.intent.extra.TEXT '${url}'`;
    const result=spawnSync('adb',['-s',serial,'shell',command],{encoding:'utf8'});
    process.stdout.write(result.stdout); process.stderr.write(result.stderr);
    failed=result.status!==0 || /Error:/.test(result.stdout+result.stderr);
  }
});
child.stderr.on('data',chunk=>process.stderr.write(chunk));
child.on('exit',code=>{process.exitCode=code || (!sent || failed ? 1:0);});
