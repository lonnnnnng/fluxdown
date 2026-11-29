#!/usr/bin/env python3
"""作者: long。同机独立进程与相同本地资源比较 Release 峰值 RSS，不访问用户队列。"""
import argparse
import hashlib
import http.server
import json
import pathlib
import re
import subprocess
import tempfile
import threading
import time

parser = argparse.ArgumentParser()
parser.add_argument('--binary', required=True, type=pathlib.Path)
parser.add_argument('--report', required=True, type=pathlib.Path)
args = parser.parse_args()
chunk = bytes(range(256)) * 256
segment_bytes = 24 * 1024 * 1024
segments = 4
expected_hash = hashlib.sha256()
for _ in range(segment_bytes * segments // len(chunk)):
    expected_hash.update(chunk)

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/index.m3u8':
            body = ('#EXTM3U\n#EXT-X-TARGETDURATION:1\n' + ''.join(
                f'#EXTINF:1,\npart-{index}.ts\n' for index in range(segments)) + '#EXT-X-ENDLIST\n').encode()
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(200)
            self.send_header('Content-Length', str(segment_bytes))
            self.end_headers()
            for _ in range(segment_bytes // len(chunk)):
                self.wfile.write(chunk)

    def log_message(self, *_):
        pass

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
samples = []
try:
    for _ in range(3):
        with tempfile.TemporaryDirectory(prefix='fluxdown-memory-') as directory:
            started = time.monotonic()
            result = subprocess.run(['/usr/bin/time', '-l', str(args.binary.resolve()),
                'download', f'http://127.0.0.1:{server.server_port}/index.m3u8',
                '--output', directory, '--threads', '16', '--hls-keep-ts'], capture_output=True, text=True)
            if result.returncode:
                raise RuntimeError(result.stderr)
            summary = json.loads(result.stdout)
            output = pathlib.Path(summary['output_path'])
            digest = hashlib.sha256()
            with output.open('rb') as stream:
                while data := stream.read(65536):
                    digest.update(data)
            assert output.stat().st_size == segment_bytes * segments
            assert digest.hexdigest() == expected_hash.hexdigest()
            samples.append({'peak_rss_bytes': int(re.search(r'(\d+)\s+maximum resident set size', result.stderr)[1]),
                'seconds': round(time.monotonic() - started, 3), 'bytes': output.stat().st_size, 'sha256': digest.hexdigest()})
finally:
    server.shutdown()
    server.server_close()
args.report.parent.mkdir(parents=True, exist_ok=True)
args.report.write_text(json.dumps({'scenario': '4 x 24 MiB plain HLS, keep TS, threads=16',
    'binary': str(args.binary.resolve()), 'samples': samples}, indent=2) + '\n')
print(json.dumps(samples))
