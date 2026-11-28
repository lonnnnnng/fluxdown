#!/usr/bin/env python3
"""作者: long。隔离临时目录验收文件保护、真实加密 fMP4、队列冲突和批量同步；不操作用户队列。"""
import ctypes
import hashlib
import json
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]
WORK = Path(tempfile.mkdtemp(prefix='fluxdown-integrity-'))
CLI = ROOT / 'target/debug/fluxdown'
routes = {'/small.bin': (200, {}, b'NEW!')}
results = {}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        status, headers, body = routes.get(self.path, (404, {}, b''))
        self.send_response(status)
        self.send_header('Content-Length', str(len(body)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def cli(*args):
    return subprocess.run([str(CLI), '--store', str(WORK/'queue.json'), *args], capture_output=True, timeout=30)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f'http://127.0.0.1:{server.server_port}'
    try:
        for kind in ['existing-file', 'symlink']:
            out = WORK/kind
            out.mkdir()
            sentinel = WORK/f'{kind}-sentinel'
            sentinel.write_bytes(b'KEEP')
            target = out/'small.bin'
            if kind == 'symlink':
                target.symlink_to(sentinel)
            else:
                target.write_bytes(b'KEEP')
            run = cli('download', base+'/small.bin', '--output', str(out), '--threads', '1')
            assert run.returncode != 0 and target.read_bytes() == b'KEEP' and sentinel.read_bytes() == b'KEEP'
            results[kind] = 'protected'

        ftp = socket.socket()
        ftp.bind(('127.0.0.1', 0))
        ftp.listen()
        source = f'ftp://127.0.0.1:{ftp.getsockname()[1]}/file.bin'
        commands = []

        def serve_ftp():
            control, _ = ftp.accept()
            control.settimeout(10)
            control.sendall(b'220 fixture\r\n')
            stream = control.makefile('rb')
            passive = None
            try:
                for raw in stream:
                    command = raw.decode().strip()
                    commands.append(command)
                    verb = command.split(' ', 1)[0]
                    if verb == 'USER': reply = '331 password'
                    elif verb == 'PASS': reply = '230 logged in'
                    elif verb == 'TYPE': reply = '200 binary'
                    elif verb == 'SIZE': reply = '213 4'
                    elif verb == 'MDTM': reply = '213 20261128000000'
                    elif verb == 'EPSV':
                        passive = socket.socket()
                        passive.bind(('127.0.0.1', 0))
                        passive.listen()
                        reply = f'229 Entering Extended Passive Mode (|||{passive.getsockname()[1]}|)'
                    elif verb == 'RETR':
                        control.sendall(b'150 data\r\n')
                        data, _ = passive.accept()
                        data.sendall(b'NEW!')
                        data.close()
                        passive.close()
                        reply = '226 complete'
                    elif verb == 'QUIT':
                        control.sendall(b'221 bye\r\n')
                        break
                    else: reply = '502 unsupported'
                    control.sendall((reply+'\r\n').encode())
            finally:
                stream.close()
                control.close()
                ftp.close()

        worker = threading.Thread(target=serve_ftp, daemon=True)
        worker.start()
        out = WORK/'ftp'
        out.mkdir()
        (out/'file.bin').write_bytes(b'OL')
        (out/'.file.bin.fluxdown-owner').write_text(sha(f'direct\n{source}'.encode()))
        run = cli('download', source, '--output', str(out))
        worker.join(timeout=2)
        assert run.returncode == 0, run.stderr.decode()
        assert (out/'file.bin').read_bytes() == b'NEW!'
        assert not any(command.startswith('REST ') for command in commands)
        results['ftp-untrusted-prefix'] = 'full-download-NEW!'

        media = WORK/'media'
        media.mkdir()
        subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=blue:s=64x64:r=10', '-t', '1', '-an', '-c:v', 'libx264', '-f', 'hls', '-hls_time', '1', '-hls_segment_type', 'fmp4', '-hls_playlist_type', 'vod', str(media/'index.m3u8')], check=True)
        init = (media/'init.mp4').read_bytes()
        segment = next(media.glob('*.m4s')).read_bytes()
        key = b'0123456789abcdef'
        iv = '00000000000000000000000000000001'
        def encrypt(data):
            return subprocess.run(['openssl', 'enc', '-aes-128-cbc', '-K', key.hex(), '-iv', iv], input=data, capture_output=True, check=True).stdout
        routes.update({'/key': (200, {}, key), '/init': (200, {}, init), '/enc-init': (200, {}, encrypt(init)), '/enc-media': (200, {}, encrypt(segment))})
        playlist = f'#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n#EXT-X-KEY:METHOD=AES-128,URI="key",IV=0x{iv}\n#EXT-X-MAP:URI="enc-init"\n#EXTINF:1,\nenc-media\n#EXT-X-ENDLIST\n'
        routes['/aes.m3u8'] = (200, {}, playlist.encode())
        run = cli('download', base+'/aes.m3u8', '--output', str(WORK/'aes'))
        output = WORK/'aes/aes.mp4'
        assert run.returncode == 0, run.stderr.decode()
        assert output.read_bytes() == init+segment
        subprocess.run(['ffprobe', '-v', 'error', str(output)], check=True)
        results['encrypted-fmp4'] = {'sha256': sha(output.read_bytes()), 'ffprobe': 'passed', 'size': output.stat().st_size}
        routes['/wrong-range'] = (206, {'Content-Range': f'bytes 0-{len(segment)-1}/{len(segment)+4}'}, b'BAD!'+segment[:-4])
        routes['/range.m3u8'] = (200, {}, f'#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:1\n#EXT-X-MAP:URI="init"\n#EXTINF:1,\n#EXT-X-BYTERANGE:{len(segment)}@4\nwrong-range\n#EXT-X-ENDLIST\n'.encode())
        run = cli('download', base+'/range.m3u8', '--output', str(WORK/'range'))
        assert run.returncode != 0 and not (WORK/'range/range.mp4').exists()
        results['wrong-hls-range'] = 'rejected-without-publication'

        library = ctypes.CDLL(str(ROOT/'target/debug/libfluxdown_ffi.dylib'))
        library.fluxdown_string_free.argtypes = [ctypes.c_void_p]
        def ffi(name, *args, allow_error=False):
            fn = getattr(library, name)
            fn.argtypes = [ctypes.c_char_p]*len(args)
            fn.restype = ctypes.c_void_p
            ptr = fn(*[str(arg).encode() for arg in args])
            try: reply = json.loads(ctypes.string_at(ptr))
            finally: library.fluxdown_string_free(ptr)
            if allow_error: return reply
            assert reply['ok'], reply
            return reply['data']
        store = WORK/'ffi.json'
        payload = json.dumps({'taskId': 'same-id', 'source': base+'/small.bin', 'outputDir': str(WORK/'ffi-output')})
        seed = ffi('fluxdown_queue_add', store, payload)
        assert not ffi('fluxdown_queue_add', store, payload, allow_error=True)['ok']
        assert len(ffi('fluxdown_queue_list', store)) == 1
        results['duplicate-id'] = 'rejected'
        task = {**seed, 'state': 'finished', 'updated_at_ms': seed['updated_at_ms']+1000, 'downloaded_bytes': 4}
        ffi('fluxdown_queue_upsert', store, json.dumps(task))
        ffi('fluxdown_queue_upsert', store, json.dumps({**task, 'state': 'queued'}))
        assert ffi('fluxdown_queue_list', store)[0]['state'] == 'finished'
        results['stale-upsert'] = 'finished-preserved'
        timings = []
        for count in [50, 200, 500]:
            path = WORK/f'batch-{count}.json'
            tasks = [{**seed, 'id': f'task-{i}'} for i in range(count)]
            tasks = ffi('fluxdown_queue_upsert_many', path, json.dumps(tasks))
            tasks = [{**task, 'state': 'finished', 'updated_at_ms': task['updated_at_ms']+1000} for task in tasks]
            started = time.perf_counter()
            saved = ffi('fluxdown_queue_upsert_many', path, json.dumps(tasks))
            timings.append({'tasks': count, 'seconds': round(time.perf_counter()-started, 4)})
            assert all(task['state'] == 'finished' for task in saved)
        results['debug-macos-batch-sync'] = timings
    finally:
        server.shutdown()
        server.server_close()
    (WORK/'results.json').write_text(json.dumps(results, ensure_ascii=False, indent=2))
    print(json.dumps({'directory': str(WORK), 'results': results}, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
