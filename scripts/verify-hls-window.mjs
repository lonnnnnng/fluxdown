import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import fs from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';

const repo = path.resolve(import.meta.dirname, '..');
const cli = process.env.FLUXDOWN_BIN ?? path.join(repo, 'target/debug/fluxdown');
const run = promisify(execFile);
const root = await fs.mkdtemp(path.join(os.tmpdir(), 'fluxdown-hls-window-'));
const payload = await fs.readFile(path.join(repo, 'apps/mobile/test/fixtures/hls-video.ts'));
let segments = 0;
const server = http.createServer((req, res) => {
  if (req.url === '/window.m3u8') res.end('#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:1,\nwindow.ts\n');
  else if (req.url === '/window.ts') { segments++; res.end(payload); }
  else { res.setHeader('Content-Length', '10000000000000000'); res.end(); }
});
try {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const download = (file, ...extra) => run(cli, ['--store', path.join(root, 'queue.json'), 'download',
    `http://127.0.0.1:${server.address().port}/${file}`, '-o', root, '--threads', '1', ...extra], {timeout:15000});
  await assert.rejects(download('window.m3u8', '--hls-keep-ts'), /尚未结束/);
  assert.equal(segments, 0);
  const { stdout } = await download('window.m3u8', '--hls-current-window', '--hls-keep-ts');
  const snapshot = JSON.parse(stdout);
  assert.equal(snapshot.scope, 'current-window');
  assert.deepEqual(await fs.readFile(snapshot.output_path), payload);
  assert.equal(segments, 1);
  await assert.rejects(download('large.bin'), /磁盘空间不足/);
  assert(!(await fs.readdir(root)).includes('large.bin'));
  console.log(`HLS_WINDOW_OK bytes=${payload.length} segments=${segments} oversized_output_absent=true`);
} finally {
  server.closeAllConnections();
  await new Promise(resolve => server.close(resolve));
  await fs.rm(root,{recursive:true,force:true});
}
