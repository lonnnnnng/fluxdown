# Android 与 macOS 审查修复运行验收

日期：2026-11-28。产品源码提交：`7179bcc`。用户先要求提交修复，再开展两端验证；本轮未推送和发版。

## 环境与隔离

- Android：用户指定的 Redmi Note 8 Pro，serial `wsvwypiz7xwslvl7`，Android 16，4 KB 内核。只操作该设备，未操作同时连接的 POCO。
- Flutter 3.41.9，应用 `dev.fluxdown.mobile`，版本 `1.0.28-alpha.1 (29)`。测试前该包未安装；集成用例使用应用临时目录内的独立队列与文件，不写用户默认下载任务。
- macOS：本次源码编译的 `target/debug/fluxdown-desktop`，启用 `tauri/custom-protocol` 嵌入当前前端。AppleScript 实际操作原生窗口，辅助功能绑定本轮进程 PID，队列隔离在 `artifacts/runtime-7179bcc/*/xdg`。
- 测试资源为电脑生成的真实小文件、H.264/AAC HLS 和 Transmission 做种数据，通过 LAN `192.168.1.11` 访问。HTTP 暂停/并发用例的 loopback 服务运行在被测设备本身，不把手机的 127.0.0.1 当成电脑。

## 结果

| 平台/入口 | 已验证内容 | 结果 |
| --- | --- | --- |
| Android `mainline_regression_test.dart` | 旧任务迁移、native orphan、无 FFI 回退读取、实际 HTTP 收到字节后暂停及重建控制器恢复、混合凭据队列分流、HLS 迟到结果、正确/错误/清空 SFTP 指纹、原生 TS 转 MP4 与错误 SHA 拒绝 | 8/8 通过，无跳过 |
| Android `review_runtime_test.dart` | Keystore 密码/私钥引用、原生 libtorrent 的 Torrent/Magnet、正式 Rust controller 的 Torrent/Magnet、并发 1 下重下排队、普通队列/设置/新建弹框 UI | 8/8 通过，无跳过 |
| macOS 原生 GUI HTTP/HLS | 界面填链接、文件名、目录、创建任务，实际落盘与校验；HLS 包含 H.264/AAC、正时长 | 2/2 通过 |
| macOS 原生 GUI 队列控制 | 下载中点击暂停，关闭本轮 App 后重新启动，点击继续发非零 Range，最终哈希一致；完成后再次点击重下发完整 GET | 通过 |
| macOS 原生 GUI Torrent/Magnet | 新建弹框获取 metadata，二次确认取消选择 b-skipped.bin，仅保留 index 0，完成后所选文件哈希正确、未选项没有数据 | 2/2 通过 |

集成测试结束后重新构建并安装普通入口 APK，在红米前台通过新建弹框下载本轮 HTTP 文件 `sftp.bin`，显示 44 B/44 B、已完成；长按菜单包含分享/属性，属性页打开并显示真实链接、路径与大小。设置页显示 `v1.0.28-alpha.1`，与 `dumpsys package` 一致。系统 `pageSizeCompat=0`，普通 APK 的 10 个原生库 ELF/ZIP 16 KB 检查通过；APK SHA-256 仍为 `a3f63942aaa49e02f44f77c45a9eda7f1d07ec187bbb50413a198f7174bf942d`。

所有 P2P 用例均实际从 Transmission 传输。选中文件 `a-selected.bin` 为 2097152 字节，SHA-256 `91d3beb88a9b2f778a6c44a1c53b63d3c79931845a9aef84b3fb414610bd1938`；Android 两种引擎的 Torrent/Magnet 均在 32768 字节时暂停后恢复。测试期间上传限速 128 KiB/s 用于保留暂停窗口，不是应用吞吐性能成绩。

Android 最终 HLS MP4：41412 字节，H.264/AAC、3.065034 秒，SHA-256 `dfd66f778b7c9f8fc0730a8a6c1700c8a7edbc0eb51effa9fde4ff25be235cdc`。macOS HLS：24687 字节、2.043356 秒；不是同一编码夹具，不要求两端字节相同。

macOS 队列最终回归：507904 字节快照时暂停，实际 Range 从 622592 开始；进度节流与暂停收尾导致两值不同。最终 4194304 字节，SHA-256 `a117210941a0b00dcb2d8577e680d84b6fa0eaf760d2afc654c953b9859d54fa`；重下请求不带 Range。

## 遇到的问题与处理

1. 旧 GUI 暂停脚本点击位置停留在改版前，第一次未暂停而正常完成；依据本轮截图修正后，暂停/重启/恢复/重下均通过。未修改产品下载逻辑。
2. WebKit 没暴露二次确认复选框的名称。脚本保留截图并使用已核对的第二行位置，随后必须断言 canonical `torrent_file_indices == [0]` 和未选文件没有数据，不能仅凭点击成功判定通过。
3. 旧移动 libtorrent 夹具省略 Tracker 的 complete/incomplete。原生 libtorrent 接受，锁定的 `librqbit-tracker-comms 3.0.0` 解析器要求这两个字段，导致首次 Rust 两端测试不前进。补齐夹具统计字段后，同一 infohash/数据重跑全部通过。该结果不证明 Rust 兼容所有省略统计字段的公网 Tracker，真实服务兼容性仍有此边界。
4. Android `run-as` 被设备 SELinux 拒绝，本轮没有通过 root 绕过；下载状态和哈希由应用内集成测试输出，HLS 产物上传本轮本地证据服务后由 ffprobe 复核。

## 证据与复跑

- [macOS HTTP/HLS JSON](artifacts/runtime-review-20261128/mac-http-hls.json)
- [macOS 暂停/恢复/重下 JSON](artifacts/runtime-review-20261128/mac-queue.json)
- [macOS Torrent/Magnet JSON](artifacts/runtime-review-20261128/mac-p2p.json)
- [macOS P2P 任务截图](artifacts/runtime-review-20261128/mac-p2p.png)
- [macOS 队列完成截图](artifacts/runtime-review-20261128/mac-queue.png)
- [Android 普通入口真实完成任务](artifacts/runtime-review-20261128/android-task.png)
- [Android 长按菜单](artifacts/runtime-review-20261128/android-menu.png)
- [Android 任务属性](artifacts/runtime-review-20261128/android-properties.png)
- [Android 当前版本](artifacts/runtime-review-20261128/android-version.png)

本机完整输出保存于 `artifacts/runtime-7179bcc/`：`android-mainline.log`、`android-runtime-final.log`、`mac-http-hls.log`、`mac-queue-final.log`、`mac-p2p-final.log`。失败日志仍保留，没有覆盖成通过记录。

本轮服务与桌面测试进程在验收后停止，JSON 中 LAN 地址为可追溯测试来源，不能当作永久下载地址。手机保留普通 FluxDown 与手工创建的真实完成记录，临时集成队列已经由各用例清理。

复跑先用 `scripts/mobile-mainline-fixture.py` 和 `scripts/mobile-libtorrent-fixture.py` 创建新目录、新端口。真机运行：

`review_runtime_test.dart` 最后的普通界面用例会加载默认队列；本轮在空默认队列上执行。复跑前需确认没有会自动开始的用户任务，不能把该 UI 用例当作完全隔离的存储测试。

```sh
flutter test --no-pub integration_test/mainline_regression_test.dart -d <serial> --dart-define=FLUXDOWN_FIXTURE_BASE=<mainline-url>
flutter test --no-pub integration_test/review_runtime_test.dart -d <serial> --dart-define=FLUXDOWN_LIBTORRENT_FIXTURE=<p2p-url>
```

macOS 使用 `scripts/verify-macos-desktop-gui-protocols.py --protocols http,m3u8 --skip-docker`、`scripts/verify-macos-gui-queue-controls.py`、`scripts/verify-macos-review-p2p.py --fixture <p2p-url>`。每次提供新的 `--work-dir`，保留独立队列和证据。

## 验收边界

本轮是审查修复的定向 Debug/开发构建验收，不是全部协议 Release 验收。未重跑 HTTPS/WebDAV/FTP/FTPS/SMB/ed2k 全矩阵、相机实拍、长期后台、Windows/Linux/iPhone；4 KB 红米也不能代替 16 KB 内核运行测试。私钥 Keystore 存取和队列分流通过，不等同本轮真实私钥 SFTP 握手通过。
