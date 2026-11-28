#!/usr/bin/env python3
"""作者: long。为 Flutter 真机/主机回归提供一次性 SFTP 指纹和真实 HLS 媒体。"""
import argparse
import hashlib
import http.server
import json
import pathlib
import signal
import socket
import subprocess
import time
import urllib.parse


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout.strip()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--host', required=True, help='Mac LAN address reachable from the phone')
    parser.add_argument('--directory', required=True, type=pathlib.Path)
    args = parser.parse_args()
    root = args.directory.resolve()
    root.mkdir(parents=True, exist_ok=True)
    media = root / 'hls'
    media.mkdir(exist_ok=True)
    evidence = root / 'evidence'
    evidence.mkdir(exist_ok=True)
    payload = b'FluxDown Rust SFTP host identity regression\n'
    (root / 'sftp.bin').write_bytes(payload)
    run('ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i',
        'testsrc=size=160x90:rate=15', '-f', 'lavfi', '-i', 'sine=frequency=1000:sample_rate=44100',
        '-t', '3', '-shortest', '-c:v', 'libx264', '-x264-params', 'bframes=0:keyint=15',
        '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '64k', '-f', 'hls', '-hls_time', '1',
        '-hls_playlist_type', 'vod', '-hls_segment_filename', str(media / 'seg-%03d.ts'),
        str(media / 'playlist.m3u8'))
    with socket.socket() as sock:
        sock.bind(('0.0.0.0', 0))
        sftp_port = sock.getsockname()[1]
    container = f'fluxdown-mainline-sftp-{int(time.time())}'
    started = False
    try:
        run('docker', 'run', '--rm', '-d', '--name', container, '-p', f'{sftp_port}:22',
            '-v', f'{root}/sftp.bin:/home/test/download/sftp.bin:ro', 'atmoz/sftp:latest', 'test:fixture-pass:1001')
        started = True
        known = ''
        for _ in range(30):
            result = subprocess.run(['ssh-keyscan', '-T', '1', '-t', 'ed25519', '-p', str(sftp_port), args.host],
                                    capture_output=True, text=True)
            if result.returncode == 0 and result.stdout.strip():
                known = result.stdout.strip() + '\n'
                break
            time.sleep(0.3)
        if not known:
            raise RuntimeError('local SFTP fixture did not become reachable')
        key = root / f'wrong-host-{sftp_port}'
        run('ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(key))
        wrong = f'[{args.host}]:{sftp_port} ' + ' '.join(key.with_suffix('.pub').read_text().split()[:2]) + '\n'
        config = {'knownHosts': known, 'wrongKnownHosts': wrong,
                  'sftpUrl': f'sftp://test:fixture-pass@{args.host}:{sftp_port}/download/sftp.bin',
                  'sftpSha256': hashlib.sha256(payload).hexdigest()}

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *params, **kwargs):
                super().__init__(*params, directory=str(root), **kwargs)

            def do_GET(self):
                if self.path == '/config':
                    body = json.dumps(config).encode()
                    self.send_response(200)
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    super().do_GET()

            def do_POST(self):
                name = pathlib.PurePosixPath(urllib.parse.urlparse(self.path).path).name
                length = int(self.headers.get('Content-Length', 0))
                if not self.path.startswith('/evidence/') or not name.endswith('.mp4') or not 0 < length < 32 * 1024 * 1024:
                    self.send_error(400)
                    return
                (evidence / name).write_bytes(self.rfile.read(length))
                self.send_response(200)
                self.send_header('Content-Length', '0')
                self.end_headers()

        server = http.server.ThreadingHTTPServer(('0.0.0.0', 0), Handler)
        config['baseUrl'] = f'http://{args.host}:{server.server_port}'
        (root / 'fixture.json').write_text(json.dumps(config, indent=2))
        print(config['baseUrl'], flush=True)
        signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            server.server_close()
    finally:
        if started:
            subprocess.run(['docker', 'stop', container], capture_output=True)


if __name__ == '__main__':
    main()
