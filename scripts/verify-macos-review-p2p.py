#!/usr/bin/env python3
"""作者: long。复用手机 LAN 做种夹具，通过真实桌面二次确认只选一个文件。"""
import argparse
import importlib.util
import json
import os
import pathlib
import signal
import sys
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('review_gui', ROOT / 'scripts/verify-macos-desktop-gui-protocols.py')
gui = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = gui
spec.loader.exec_module(gui)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--fixture', required=True)
    parser.add_argument('--work-dir', required=True, type=pathlib.Path)
    parser.add_argument('--app', type=pathlib.Path, default=ROOT/'target/debug/fluxdown-desktop')
    parser.add_argument('--fluxdown', type=pathlib.Path, default=ROOT/'target/debug/fluxdown')
    args = parser.parse_args()
    with urllib.request.urlopen(args.fixture + '/config', timeout=10) as response:
        config = json.load(response)
    root = args.work_dir.resolve()
    root.mkdir(parents=True, exist_ok=True)
    ctx = gui.MacContext(app=args.app.resolve(), fluxdown=args.fluxdown.resolve(),
        work_dir=root, keep_work_dir=True, output_json=root/'result.json', queue_screenshot=root/'queue.png')
    try:
        driver = gui.launch_app(ctx)
        original_click = driver._click_dialog_button

        def confirm(name, torrent_like, **kwargs):
            if name == '确认并加入队列':
                driver.screenshot_window(root/'selection.png')
                result = driver._osascript([
                    'tell application "System Events"', driver.process_tell,
                    'repeat with element in (entire contents of window 1)', 'try',
                    'if role of element is "AXCheckBox" and name of element contains "b-skipped.bin" then',
                    'if value of element is 1 then click element', 'return "unselected"',
                    'end if', 'end try', 'end repeat', 'end tell', 'end tell',
                ])
                if result != 'unselected':
                    # 作者: long。当前 WebKit 未暴露复选框名称；本轮 selection.png 已确认第二行位置，结果仍须以持久化 indices=[0] 核实。
                    rect = driver._osascript(['tell application "System Events"',
                        driver.process_tell + ' to return {position of window 1, size of window 1}', 'end tell'])
                    x, y, width, height = [int(value.strip()) for value in rect.split(',')]
                    driver._osascript(['tell application "System Events"',
                        f'click at {{{x + int(width * 0.184)}, {y + int(height * 0.587)}}}', 'end tell'])
            return original_click(name, torrent_like, **kwargs)

        driver._click_dialog_button = confirm
        for protocol in ('torrent', 'magnet'):
            source = config['torrentUrl' if protocol == 'torrent' else 'magnet']
            # 作者: long。多文件任务不能配置单文件摘要，完成后独立检查所选文件与未选占位文件。
            case = gui.win.GuiCaseSpec(f'mac-{protocol}-selection', protocol, source, 'alignment-bundle',
                None, None, '真实桌面二次确认、部分文件下载及哈希校验', timeout=180)
            output = root/'downloads'/case.id
            driver.add_task(case, output)
            created = gui.wait_for_task(ctx.store_path, output, None, timeout=10)
            assert created['torrent_file_indices'] == [0], created
            if created['state'] == 'queued': driver.start_queue()
            task = gui.wait_for_task(ctx.store_path, output, {'finished', 'failed'}, timeout=180)
            assert task['state'] == 'finished', task
            actual = output/'alignment-bundle/a-selected.bin'
            skipped = output/'alignment-bundle/b-skipped.bin'
            assert gui.sha256_file(actual) == config['sha256']
            assert actual.stat().st_size == config['size']
            assert not skipped.exists() or skipped.stat().st_size == 0
            ctx.results.append(gui.MacCaseResult(id=case.id, protocol=protocol, source=source, status='passed',
                gui_state=task['state'], output_path=str(actual), bytes_written=actual.stat().st_size,
                sha256=gui.sha256_file(actual), started_at_ms=task['started_at_ms'], finished_at_ms=task['finished_at_ms'],
                expectation=case.expectation))
            gui.write_results(ctx)
            print(f'PASS {protocol} selected=[0] bytes={actual.stat().st_size} sha256={config["sha256"]}', flush=True)
        driver.screenshot_window(ctx.queue_screenshot)
    finally:
        gui.write_results(ctx)
        if ctx.app_process and ctx.app_process.poll() is None:
            os.killpg(ctx.app_process.pid, signal.SIGTERM)
            ctx.app_process.wait(timeout=10)


if __name__ == '__main__':
    main()
