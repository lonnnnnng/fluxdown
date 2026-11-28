#!/usr/bin/env python3
"""作者: long。独立 LAN 做种服务，用真实 Transmission 检验 Android 重编译桥接库。"""
import argparse
import hashlib
import http.server
import json
import pathlib
import signal
import socket
import struct
import subprocess
import time
import urllib.parse


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def free_port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--host', required=True)
    parser.add_argument('--directory', required=True, type=pathlib.Path)
    args = parser.parse_args()
    root = args.directory.resolve()
    seed = root / 'seed'
    bundle = seed / 'alignment-bundle'
    bundle.mkdir(parents=True, exist_ok=True)
    selected = bytes(range(256)) * (8 * 1024)
    (bundle / 'a-selected.bin').write_bytes(selected)
    (bundle / 'b-skipped.bin').write_bytes(bytes(range(255, -1, -1)) * 512)
    peer_port, rpc_port = free_port(), free_port()
    config = {'size': len(selected), 'sha256': hashlib.sha256(selected).hexdigest()}

    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *params, **kwargs):
            super().__init__(*params, directory=str(root), **kwargs)

        def do_GET(self):
            if self.path.startswith('/announce?'):
                # 作者: long
                # 只返回本次测试做种器，排除公网 Tracker/DHT 的不确定性；数据仍经 BitTorrent TCP 传输。
                peer = socket.inet_aton(args.host) + struct.pack('>H', peer_port)
                # 作者: long。夹具同时供 Rust 与 libtorrent 使用，包含完整种子/下载者统计，避免严格解析器把简化响应当成失败。
                body = b'd8:completei1e10:incompletei1e8:intervali5e12:min intervali1e5:peers6:' + peer + b'e'
            elif self.path == '/config':
                body = json.dumps(config).encode()
            else:
                super().do_GET()
                return
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = http.server.ThreadingHTTPServer(('0.0.0.0', 0), Handler)
    base = f'http://{args.host}:{server.server_port}'
    tracker = base + '/announce'
    torrent = root / 'bundle.torrent'
    run('transmission-create', '-o', str(torrent), '-s', '32', '-t', tracker, str(bundle))
    info_hash = next(line.split()[-1] for line in run('transmission-show', str(torrent)).splitlines() if 'Hash v1:' in line)
    config.update(baseUrl=base, torrentUrl=base + '/bundle.torrent',
                  magnet=f'magnet:?xt=urn:btih:{info_hash}&tr={urllib.parse.quote(tracker, safe="")}')
    log = (root / 'transmission.log').open('w')
    daemon = subprocess.Popen(['transmission-daemon', '-g', str(root / 'transmission'),
                               '-w', str(seed), '-p', str(rpc_port), '-P', str(peer_port),
                               '-r', '127.0.0.1', '-a', '127.0.0.1', '--no-dht', '--no-portmap',
                               '--foreground'], stdout=log, stderr=subprocess.STDOUT)
    endpoint = f'127.0.0.1:{rpc_port}'
    signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
    try:
        for _ in range(50):
            if subprocess.run(['transmission-remote', endpoint, '-l'], capture_output=True).returncode == 0:
                break
            time.sleep(0.2)
        else:
            raise RuntimeError('Transmission RPC did not become ready')
        run('transmission-remote', endpoint, '-a', str(torrent))
        # 作者: long
        # 限制做种上传使暂停断言有稳定窗口，避免 LAN 小文件在点击前就已完成。
        run('transmission-remote', endpoint, '-u', '128')
        (root / 'fixture.json').write_text(json.dumps(config, indent=2) + '\n')
        print(base, flush=True)
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        daemon.terminate()
        daemon.wait(timeout=15)
        log.close()


if __name__ == '__main__':
    main()
