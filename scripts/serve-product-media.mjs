import { createServer } from 'node:http';
import { createWriteStream } from 'node:fs';
import { mkdir, readFile } from 'node:fs/promises';
import { resolve, basename, join } from 'node:path';
import { pipeline } from 'node:stream/promises';
const directory=resolve(process.argv[2]);
const evidence=resolve(process.argv[3]);await mkdir(evidence,{recursive:true});
const server=createServer(async(request,response)=>{
  try {
    const url=new URL(request.url,'http://localhost');
    if(request.method==='POST'&&url.pathname==='/evidence/android-multitrack.mp4') {
      if(Number(request.headers['content-length'])>16*1024*1024){response.writeHead(413).end();return;}
      await pipeline(request,createWriteStream(join(evidence,'android-multitrack.mp4')));response.end('ok');return;
    }
    const name=basename(url.pathname);
    const file=['video','en','fr'].includes(name)?`${name}.m3u8`:name;
    const content=await readFile(join(directory,file));
    response.writeHead(200,{'Content-Length':content.length,'ETag':'"fixture-v1"'});response.end(request.method==='HEAD'?undefined:content);
  }catch{response.writeHead(404).end();}
});
server.listen(4321,'127.0.0.1',()=>console.log('Product fixture http://127.0.0.1:4321'));
