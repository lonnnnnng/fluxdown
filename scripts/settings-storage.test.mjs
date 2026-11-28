import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import ts from 'typescript';

const source = readFileSync(new URL('../apps/desktop/src/settingsStorage.ts', import.meta.url), 'utf8');
const { outputText } = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.ESNext } });
const { persistSettings, stripSftpJumpPassword } = await import(`data:text/javascript;base64,${Buffer.from(outputText).toString('base64')}`);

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
