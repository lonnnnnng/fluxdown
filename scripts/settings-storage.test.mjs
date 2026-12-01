import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import ts from 'typescript';

const source = readFileSync(new URL('../apps/desktop/src/settingsStorage.ts', import.meta.url), 'utf8');
const { outputText } = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.ESNext } });
const { persistSettings, stripSftpJumpPassword } = await import(`data:text/javascript;base64,${Buffer.from(outputText).toString('base64')}`);

test('backup common settings convert mobile KiB/s and shared bytes without importing mobile paths', async () => {
  const source=readFileSync(new URL('../apps/desktop/src/backupSettings.ts',import.meta.url),'utf8');
  const {outputText}=ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.ESNext}});
  const {desktopBackupSettings,exportBackupSettings}=await import(`data:text/javascript;base64,${Buffer.from(outputText).toString('base64')}`);
  const mobile={concurrency:3,threads:12,retries:2,speedLimitKbps:1536,outputFolder:'/phone'};
  const restored=desktopBackupSettings(mobile);
  assert.equal(restored.threadCount,12); assert.equal(restored.retryAttempts,2); assert.equal(restored.speedLimitMbps,1.5); assert.equal(restored.outputDir,undefined);
  const native={concurrency:5,threadCount:16,retryAttempts:3,speedLimitMbps:2,outputDir:'/desktop'};
  const roundTrip=desktopBackupSettings(exportBackupSettings(native));
  for(const key of Object.keys(native)) assert.equal(roundTrip[key],native[key]);
  assert.throws(()=>desktopBackupSettings({format:'fluxdown-settings',version:99}));
});

test('backup envelope rejects oversized task counts, future wrappers and unsupported mobile projections', async () => {
  const source=readFileSync(new URL('../apps/desktop/src/backupCodec.ts',import.meta.url),'utf8');
  const {outputText}=ts.transpileModule(source,{compilerOptions:{module:ts.ModuleKind.ESNext}});
  const {validateBackupEnvelope}=await import(`data:text/javascript;base64,${Buffer.from(outputText).toString('base64')}`);
  const value={format:'fluxdown-desktop',version:1,queue:{tasks:Array(10000).fill({})}};
  assert.equal(validateBackupEnvelope(value).queue.tasks.length,10000);
  assert.throws(()=>validateBackupEnvelope({...value,queue:{tasks:Array(10001).fill({})}}));
  assert.throws(()=>validateBackupEnvelope({...value,version:2}));
  assert.throws(()=>validateBackupEnvelope({...value,mobileTasks:[{}]}));
});

test('incomplete and malformed jump URLs never persist their passwords', () => {
  for (const value of ['sftp://user:secret@', 'sftp://user:secret@[', 'sftp://user:secret@host:bad', 'https://user:secret@host', 'user:secret@host']) {
    assert.equal(stripSftpJumpPassword(value), '');
    let stored;
    assert.equal(persistSettings({ sftpJump: value, concurrency: 5 }, { setItem: (_, raw) => { stored = JSON.parse(raw); } }, 'settings'), null);
    assert.equal(stored.sftpJump, '');
    assert.equal(stored.concurrency, 5);
  }
  assert.equal(stripSftpJumpPassword('sftp://user:secret@host:22'), 'sftp://user@host:22');
  assert.equal(stripSftpJumpPassword('sftp://user@host'), 'sftp://user@host');
});

test('storage failure is reported and retry saves current settings', () => {
  const settings = { sftpJump: 'sftp://user:secret@host', concurrency: 7 };
  const failure = persistSettings(settings, { setItem: () => { throw new Error('quota'); } }, 'settings');
  assert.match(failure, /未能保存/);
  let stored;
  assert.equal(persistSettings(settings, { setItem: (_, value) => { stored = value; } }, 'settings'), null);
  assert.equal(JSON.parse(stored).concurrency, 7);
  assert.ok(!stored.includes('secret'));
});
