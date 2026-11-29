import assert from 'node:assert/strict';
import { mkdtemp, mkdir, readFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve, basename } from 'node:path';
import { createServer } from 'node:http';
import { spawn, spawnSync } from 'node:child_process';

const work = await mkdtemp(join(tmpdir(), 'fluxdown-hls-audio-'));
const media = join(work, 'source'); const output = join(work, 'downloads');
await mkdir(media); await mkdir(output);
function ffmpeg(args) {
  const result = spawnSync('ffmpeg', ['-nostdin', '-hide_banner', '-loglevel', 'error', ...args], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
}
ffmpeg(['-f','lavfi','-i','testsrc2=size=160x90:rate=15','-t','2','-an','-c:v','libx264','-preset','ultrafast','-g','15','-f','hls','-hls_time','1','-hls_segment_filename',join(media,'video%d.ts'),join(media,'video.m3u8')]);
for (const [name, frequency] of [['en',440],['fr',880]]) {
  ffmpeg(['-f','lavfi','-i',`sine=frequency=${frequency}:sample_rate=44100`,'-t','2','-c:a','aac','-f','hls','-hls_time','1','-hls_segment_filename',join(media,`${name}%d.ts`),join(media,`${name}.m3u8`)]);
}
await writeFile(join(media,'master.m3u8'),'#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="en"\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="French",LANGUAGE="fr",URI="fr"\n#EXT-X-STREAM-INF:BANDWIDTH=200000,AUDIO="audio"\nvideo\n');
let requests = 0;
const server = createServer(async (request, response) => {
  try {
    const name = basename(new URL(request.url, 'http://localhost').pathname);
    const file = ['video','en','fr'].includes(name) ? `${name}.m3u8` : name;
    const data = await readFile(join(media,file));
    requests++;
    response.writeHead(200, {'Content-Length':data.length, ETag:'"fixture-v1"'});
    response.end(request.method === 'HEAD' ? undefined : data);
  } catch { response.writeHead(404).end(); }
});
await new Promise((resolve) => server.listen(0,'127.0.0.1',resolve));
try {
  const source=`http://127.0.0.1:${server.address().port}/master.m3u8`;
  const cli=resolve(process.env.FLUXDOWN_BIN ?? 'target/debug/fluxdown');
  const run = spawn(cli,['download',source,'--output',output,'--hls-audio-language','fr'],{stdio:['ignore','pipe','pipe']});
  let stdout='',stderr='';run.stdout.on('data',data=>stdout+=data);run.stderr.on('data',data=>stderr+=data);
  const timer=setTimeout(()=>run.kill(),30000);
  const code=await new Promise(resolve=>run.on('close',resolve));clearTimeout(timer);
  assert.equal(code,0,stderr);
  const result=JSON.parse(stdout);
  const probe=spawnSync('ffprobe',['-v','error','-show_streams','-show_format','-of','json',result.output_path],{encoding:'utf8'});
  assert.equal(probe.status,0,probe.stderr);const info=JSON.parse(probe.stdout);
  assert.ok(info.streams.some(stream=>stream.codec_type==='video'));
  assert.ok(info.streams.some(stream=>stream.codec_type==='audio'));
  assert.ok(Number(info.format.duration)>1.8 && Number(info.format.duration)<2.5);
  const pcm=spawnSync('ffmpeg',['-v','error','-i',result.output_path,'-map','0:a:0','-ac','1','-ar','44100','-f','s16le','pipe:1'],{maxBuffer:1024*1024});
  assert.equal(pcm.status,0,pcm.stderr.toString());
  let crossings=0;for(let sample=4410;sample<48510;sample++)if(pcm.stdout.readInt16LE((sample-1)*2)<=0&&pcm.stdout.readInt16LE(sample*2)>0)crossings++;
  assert.ok(crossings>850&&crossings<910,`wrong language frequency: ${crossings}`);
  console.log(JSON.stringify({work,source,output:result.output_path,requests,streams:info.streams.map(stream=>stream.codec_type),duration:info.format.duration,selectedAudioHz:crossings},null,2));
} finally { await new Promise(resolve=>server.close(resolve)); }
