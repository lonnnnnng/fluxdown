#!/usr/bin/env python3
"""作者: long。通过真实桌面任务行验证下载中暂停、应用重启和 Range 续传。"""
import argparse
import hashlib
import http.server
import importlib.util
import json
import os
import pathlib
import signal
import sys
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('mac_gui_regression', ROOT / 'scripts/verify-macos-desktop-gui-protocols.py')
gui = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = gui
spec.loader.exec_module(gui)


def click_task(driver, name):
    driver.activate()
    rect = driver._osascript([
        'tell application "System Events"',
        driver.process_tell,
        'repeat with element in (entire contents of window 1)',
        'try',
        f'if name of element is {json.dumps(name, ensure_ascii=False)} then return {{position of element, size of element}}',
        'end try', 'try',
        'if value of element is "pause.bin" then return {position of element, size of element}',
        'end try', 'try',
        f'if description of element is {json.dumps(name, ensure_ascii=False)} then return {{position of element, size of element}}',
        'end try', 'end repeat', 'end tell', 'end tell',
    ])
    if not rect:
        # 作者: long
        # 当前 WebKit 的 article 不提供 AX 名称；已通过 downloading.png 核对单任务行
        # 在窗口中的位置，使用相对坐标点击，随后仍必须以队列 paused/running 状态证明交互成功。
        rect = driver._osascript(['tell application "System Events"',
            driver.process_tell + ' to return {position of window 1, size of window 1}', 'end tell'])
        x, y, width, height = [int(part.strip()) for part in rect.split(',')]
        driver._osascript(['tell application "System Events"',
            f'click at {{{x + int(width * 0.28)}, {y + int(height * 0.42)}}}', 'end tell'])
        return
    x, y, width, height = [int(part.strip()) for part in rect.split(',')]
    driver._osascript(['tell application "System Events"', f'click at {{{x + width // 3}, {y + height // 2}}}', 'end tell'])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--work-dir', required=True, type=pathlib.Path)
    parser.add_argument('--app', type=pathlib.Path, default=ROOT/'target/debug/fluxdown-desktop')
    parser.add_argument('--fluxdown', type=pathlib.Path, default=ROOT/'target/debug/fluxdown')
    args = parser.parse_args()
    root = args.work_dir.resolve()
    root.mkdir(parents=True, exist_ok=True)
    payload = bytes(index % 251 for index in range(4 * 1024 * 1024))
    digest = hashlib.sha256(payload).hexdigest()
    ranges = []
    requests = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_HEAD(self):
            self.send_response(200)
            self.send_header('Content-Length', str(len(payload)))
            self.send_header('ETag', f'"{digest}"')
            self.end_headers()

        def do_GET(self):
            requests.append(self.headers.get('Range'))
            start = 0
            if self.headers.get('Range'):
                start = int(self.headers['Range'].split('=')[1].split('-')[0])
                ranges.append(start)
            if start >= len(payload):
                # 作者: long。完成字节已经落盘但 UI 尚未更新时暂停，完整断点应收到合法 416。
                self.send_response(416)
                self.send_header('Content-Length', '0')
                self.send_header('Content-Range', f'bytes */{len(payload)}')
                self.send_header('ETag', f'"{digest}"')
                self.end_headers()
                return
            self.send_response(206 if start else 200)
            self.send_header('Content-Length', str(len(payload) - start))
            # 作者: long。暂停后的 Range 必须绑定相同实体，不能再用无身份的旧测试服务证明续传。
            self.send_header('ETag', f'"{digest}"')
            if start:
                self.send_header('Content-Range', f'bytes {start}-{len(payload)-1}/{len(payload)}')
            self.end_headers()
            try:
                for offset in range(start, len(payload), 16384):
                    self.wfile.write(payload[offset:offset+16384])
                    self.wfile.flush()
                    time.sleep(0.04)
            except (BrokenPipeError, ConnectionResetError):
                pass

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    ctx = gui.MacContext(app=args.app.resolve(), fluxdown=args.fluxdown.resolve(),
        work_dir=root, keep_work_dir=True, output_json=root/'result.json', queue_screenshot=root/'queue.png')
    try:
        driver = gui.launch_app(ctx)
        output = root/'downloads'
        case = gui.win.GuiCaseSpec('pause-resume', 'http', f'http://127.0.0.1:{server.server_port}/pause.bin',
            'pause.bin', digest, None, '真实任务行暂停、重启后继续并校验 Range 与 SHA-256')
        driver.add_task(case, output)
        task = gui.wait_for_task(ctx.store_path, output, None, timeout=10)
        if task['state'] == 'queued':
            driver.start_queue()
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            task = gui.find_task(ctx.store_path, output)
            if task and task['state'] == 'running' and task['downloaded_bytes'] > 0:
                break
            time.sleep(0.1)
        driver.screenshot_window(root/'downloading.png')
        click_task(driver, '点击暂停：pause.bin')
        paused = gui.wait_for_task(ctx.store_path, output, {'paused'}, timeout=10)
        assert 0 < paused['downloaded_bytes'] < len(payload), paused
        driver.screenshot_window(root/'paused.png')
        os.killpg(ctx.app_process.pid, signal.SIGTERM)
        ctx.app_process.wait(timeout=10)
        driver = gui.launch_app(ctx)
        assert gui.find_task(ctx.store_path, output)['state'] == 'paused'
        click_task(driver, '点击开始：pause.bin')
        finished = gui.wait_for_task(ctx.store_path, output, {'finished', 'failed'}, timeout=35)
        assert finished['state'] == 'finished', finished
        actual = hashlib.sha256((output/'pause.bin').read_bytes()).hexdigest()
        assert actual == digest and any(start > 0 for start in ranges)
        # 作者: long。已完成任务再次点击必须清理旧产物后完整下载，不能把前一轮完整长度误认成新一轮成功。
        previous_finished = finished['finished_at_ms']
        # 作者: long。磁盘终态先于 WebView 的下一轮刷新，先刷新真实界面再执行重下，避免点到旧运行态。
        driver._osascript(['tell application "System Events"', driver.process_tell,
            'repeat with element in (entire contents of window 1)', 'try',
            'if role of element is "AXButton" and name of element is "刷新列表" then',
            'click element', 'exit repeat', 'end if', 'end try', 'end repeat', 'end tell', 'end tell'])
        time.sleep(1)
        click_task(driver, '点击重新下载：pause.bin')
        restarted = gui.wait_for_task(ctx.store_path, output, {'running'}, timeout=10)
        assert restarted['started_at_ms'] > previous_finished
        finished = gui.wait_for_task(ctx.store_path, output, {'finished', 'failed'}, timeout=35)
        assert finished['state'] == 'finished', finished
        assert requests[-1] is None, requests
        assert hashlib.sha256((output/'pause.bin').read_bytes()).hexdigest() == digest
        driver.screenshot_window(ctx.queue_screenshot)
        result = {'status':'passed', 'pausedBytes':paused['downloaded_bytes'], 'bytes':len(payload),
            'sha256':actual, 'resumeRangeStarts':ranges, 'redownloadFullRequest':requests[-1] is None,
            'taskId':finished['id'], 'source':case.source}
        ctx.output_json.write_text(json.dumps(result, indent=2))
        print(json.dumps(result), flush=True)
    finally:
        server.shutdown()
        server.server_close()
        if ctx.app_process and ctx.app_process.poll() is None:
            os.killpg(ctx.app_process.pid, signal.SIGTERM)
            ctx.app_process.wait(timeout=10)


if __name__ == '__main__':
    main()
