# 1.0.31 Android / macOS 定向运行验收

日期：2026-11-29（北京时间）。基础修复提交 `0c03602`，发行源码为本报告随附的 1.0.31 提交。验收限定本次修复相关链路，不代替所有公网资源或全平台验证。

## Android

目标为 Redmi Note 8 Pro、Android 16、serial `wsvwypiz7xwslvl7`。另一台 POCO 未操作。测试使用 `FLUXDOWN_ANDROID_VALIDATION=1` 独立 Debug 包 `dev.fluxdown.mobile.validation`，原正式应用及其旧任务保留。

| 入口 | 结果 | 覆盖 |
| --- | --- | --- |
| mainline regression | 8/8 | 实际 Rust HTTP 暂停/恢复、旧队列迁移、混合私钥路由、SFTP 三种指纹状态、原生 HLS 封装与最终摘要 |
| reliability regression | 8/8 | 输出保护、可信断点、416、错误 206、旧 Last-Modified 完整重下、HTTP/FTP/SFTP 停滞取消 |
| hardening regression | 11 通过、1 平台限定跳过 | 跨 isolate/真实 Rust 输出锁、凭据归属、HLS 收尾保护、损坏 TS 保留、真实多音轨/截断媒体拒绝；非 Android 的超限平台回退用例跳过 |
| review runtime | 8/8 | 系统凭据、libtorrent 与 Rust 的 Torrent/Magnet 文件选择/暂停/继续/哈希、并发上限重下、主题/固定标题/新建弹框 |
| streaming remux | 1/1 | 真机 Dart 大媒体流式封装、取消保留和临时文件回收 |

合计 36 项通过，1 项平台限定跳过。四条 P2P 路径只选 `a-selected.bin`，2,097,152 B，未选文件无数据；均暂停于 32,768 B 后恢复，最终 SHA-256 `91d3beb88a9b2f778a6c44a1c53b63d3c79931845a9aef84b3fb414610bd1938`。做种器限速是为稳定测试暂停窗口，不用于评估客户端下载速度。

大媒体 TS 74,961,052 B → MP4 3,305,098 B，手机记录 1,643 ms（含上传，不是纯封装耗时）、Debug 进程峰值 RSS 469,696,512 B。成品回传完整解码，视频 SHA-256 `0669da9aa7cd6af92a499ecbeac7b554ba97e01c255c6e1126a82de5338c2fab`、音频 `3b621df5531a7485f91a943591bc488dbf1176cd3c24c08ed199833142befa77` 与源一致。这里特意运行 Dart 路径，Android 正常 Rust HLS 收尾仍优先系统 MediaMuxer。

## macOS

- 原生 Tauri Release 1.0.31，从真实新建弹框下载 HTTP、HTTPS、WebDAV、WebDAVS、FTP、显式 FTPS、HLS、SFTP、SMB，9 类全部完成且摘要一致，HLS 通过 ffprobe。见 [协议结果](artifacts/runtime-1.0.31/mac-protocols.json)。
- Torrent/Magnet 的真实二次确认只选 `[0]`，两项均完成 2 MiB 文件、未选文件无数据、摘要与手机相同。见 [P2P 结果](artifacts/runtime-1.0.31/mac-p2p.json)。
- HTTP 4 MiB 下载中点击任务行暂停，退出独立进程后重启继续；可信 Range 从 688,128 B 恢复，最终摘要一致；重新下载发送完整 GET，新的开始时间正确。见 [队列控制](artifacts/runtime-1.0.31/mac-controls.json)。
- 队列脚本最初因磁盘终态先于 WebView 刷新而误点旧状态，另一次因长时间等待 AX 名称导致完整断点触发夹具错误响应；已修复测试脚本的刷新时序和完整断点 416 响应，最终完整流程通过。未修改产品逻辑来迎合测试。
- Release CLI 1.0.31 的 detect/add/pause/resume/run/list/download 通过，262,144 B、8 次 Range、摘要一致，见 [CLI 结果](artifacts/runtime-1.0.31/cli-smoke.json)。
- `.app` 严格 ad-hoc 资源签名通过，DMG 镜像校验通过，包含拖入 Applications 的安装入口；不是 Apple 公证。

![macOS 下载及重下完成](artifacts/runtime-1.0.31/mac-queue.png)

## 构建与边界

Rust 工作区 270 通过、8 项既有外部环境测试未运行；桌面前端构建、25 项发行配置/资产策略、4 项 Node 回归、Flutter analyze 通过。Android arm64 Rust Release 库已按 1.0.31 重编，16 KB ELF 对齐通过。主机上一轮完整 Flutter 与媒体证据见 [修复报告](reliability-hardening-1.0.30-20261129.md)。

未新增 Windows/Linux GUI、iPhone、16 KB 内核设备、系统强杀/长期后台、隐式 FTPS 真 TLS 数据通道及真实安装器交接验收；这些不以主机测试替代。测试服务为本机生成媒体和局域网 Transmission，不能证明任意公开磁力资源都可完成。原始日志 `/tmp/fluxdown-131-*.log`，独立数据 `artifacts/runtime-1.0.31/`。

正式产物回验将在 CI 发布后追加。
