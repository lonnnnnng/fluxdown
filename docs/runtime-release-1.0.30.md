# 1.0.30 Android / macOS 定向运行验收

日期：2026-11-29（北京时间）。本版包含 `d723961` 可靠性修复、`72326e0` 队列与媒体优化。测试使用本地 1.0.30 源码构建，下面的实际结果不替代全协议或全平台 Release 验收。

## 环境与隔离

- Android：Redmi Note 8 Pro、Android 16，serial `wsvwypiz7xwslvl7`。同时连接的 POCO 未操作。
- Flutter 3.41.9 / Rust 1.99.0 / NDK 28.2.13676358，Android arm64-v8a。
- 新增 `FLUXDOWN_ANDROID_VALIDATION=1`，仅对 Debug 生成独立包 `dev.fluxdown.mobile.validation`，拒绝 Release 使用。测试未卸载或清除原 `dev.fluxdown.mobile` 的 1.0.29 正式签名应用和任务数据。
- macOS 原生 Tauri Release 1.0.30，所有 GUI 场景使用独立 XDG 队列，未改动用户默认队列。

## Android 证据

| 入口 | 结果 | 实际覆盖 |
| --- | --- | --- |
| `mainline_regression_test.dart` | 8/8 | 旧任务迁移/恢复、真实 Rust HTTP 暂停/Range 继续、混合私钥路由、HLS 待收尾状态、SFTP 正确/错误/清空指纹、原生 TS→MP4 与错误最终摘要 |
| `reliability_regression_test.dart` | 7/7 | 同名/链接保护、可信断点、416、错误 206、HTTP 等待/FTP/SFTP 握手取消 |
| `streaming_remux_test.dart` | 1/1 | 真机直接调用新 Dart 转封装，超过 64 MiB 的真实 TS、完整回传与取消清理 |
| `review_runtime_test.dart` | 8/8 | 系统安全凭据；libtorrent/Rust 两套 Torrent/Magnet 选择、暂停/继续、哈希；并发 1 的重下等待；普通 UI/主题/固定标题 |

另新增 `shared_storage_test.dart` **1/1 通过**，验证公共 FUSE 目录的 Dart/Dart 与 Dart/Rust 互斥、释放锁后真实 HTTP 下载成功。设备回归共 **25 项通过**（24 项原组加修复后 1 项专项，无跳过）。四条 P2P 链路均仅下载 2 MiB 的 `a-selected.bin`，暂停于 32,768 B；未选文件无数据，最终摘要与 macOS P2P 相同。限速发生在测试做种器，不能用这些下载耗时评估客户端吞吐。

普通入口通过系统选择器创建 `/storage/emulated/0/FluxDown-1.0.30-Validation`，完成系统授权、写入探针与设置回显，但初次 HTTP 下载失败。实际应用 UID 下的原生探针确认 `flock=-1, errno=38 (ENOSYS)`，而 OFD 锁返回 0。Rust/Dart 已同步仅在 ENOSYS/EOPNOTSUPP 时回退 OFD；修复后的专项在同一公共文件系统确认竞争被拒绝、哨兵保持不变、释放后下载 `DONE`。主机输出安全 9 项与存储 23 项回归通过。未把初次失败隐去或算作成功；授权拒绝、撤权和强杀仍未做完整 UI 矩阵。

Flutter 集成测试结束会卸载其测试包，因此每轮独立测试需重新授权公共存储；曾有一次探针因新测试包未授权而出现 EPERM，重新通过系统页面授权后才得到上述 OFD 结果。正式应用始终未卸载。

修复后普通 Debug 入口再次验证：重装独立包并恢复同一测试包的存储授权，从实际新建弹框输入 HTTP/HLS，输出到上述公共目录。HTTP 44 B 的 SHA-256 为 `abfb9675f6a8c733cc032630fec0ecb2c721de9661a7b5002f902bbacc7587c9`，与源文件一致；HLS 41,412 B MP4 回下载经 ffprobe 确认为 H.264/AAC、3.065034 秒。设置授权界面先前已实际走通，此次复验通过 ADB 恢复测试包授权；不把它写成第二次手工系统授权操作。

![Android 公共目录真实 HTTP/HLS 下载](artifacts/runtime-1.0.30/android-downloads.png)

大媒体源：74,961,052 B，成品 3,305,098 B；测试报告时间 2,022 ms（含上传，不是纯封装耗时），Debug 进程峰值 RSS 471,179,264 B（包含 Flutter/测试运行时，不是 Dart 载荷上限）。MP4 回传主机完整解码，音画分别与源 TS 一致：视频解码 SHA-256 `0669da9aa7cd6af92a499ecbeac7b554ba97e01c255c6e1126a82de5338c2fab`，音频解码 SHA-256 `3b621df5531a7485f91a943591bc488dbf1176cd3c24c08ed199833142befa77`。

Android 正常 HLS 收尾使用 MediaMuxer；新增用例特意直接调用 Dart 路径，避免把系统封装通过误称为新代码验证。原生 HLS 成品为 H.264/AAC、3.065034 秒、41,412 B。

## macOS 证据

- Release GUI 的 HTTP/HLS/SFTP/SMB 全部 finished、逐文件哈希一致；HLS 同时通过 ffprobe。见 [协议结果](artifacts/runtime-1.0.30/mac-protocols.json)。
- 4 MiB HTTP 经任务行暂停，界面已持久化 573,440 B；进程退出并重启后从实际可信断点 688,128 B 发起 Range。最终 SHA 一致；再次点击重新下载为完整 GET，见 [队列控制结果](artifacts/runtime-1.0.30/result.json)。界面持久化值与最终停止时的断点因进度节流可以不同。
- Torrent/Magnet 新建二次确认只选索引 `[0]`，两项均下载 2,097,152 B，未选文件无内容；SHA `91d3beb88a9b2f778a6c44a1c53b63d3c79931845a9aef84b3fb414610bd1938`，见 [P2P 结果](artifacts/runtime-1.0.30/mac-p2p.json)。
- macOS Release CLI 1.0.30 的 detect/add/pause/resume/run/list/download 通过；262,144 B、8 次 Range、SHA `31a1f9dea0169551092d05e8bf4a446228c8c3eb4c9b713c66adcb7fd53c89be`。
- 初次检查仅完成 Tauri `.app` 构建、尚未执行 DMG 打包时，只有 linker signature，资源签名校验失败。执行项目 `create-macos-dmg.mjs` 后完成 ad-hoc bundle 签名并通过严格校验；这不是 Apple 公证。生成的 DMG 包含拖入 Applications 的安装入口。

![macOS 实际下载](artifacts/runtime-1.0.30/mac-queue.png)

## 复跑与边界

主机 fixture：`scripts/mobile-mainline-fixture.py`、`scripts/mobile-libtorrent-fixture.py`。本次动态地址为 `http://192.168.1.11:53705` 和 `http://192.168.1.11:53778`，仅服务运行时可用。macOS 复用 GUI protocol、queue controls、review P2P 脚本；原始日志 `/tmp/fluxdown-130-*.log` 和 `artifacts/runtime-1.0.30/`。

Android 示例：在 `apps/mobile` 中用项目 Flutter 3.41.9 执行 `FLUXDOWN_ANDROID_VALIDATION=1 flutter test --no-pub integration_test/mainline_regression_test.dart -d wsvwypiz7xwslvl7 --dart-define=FLUXDOWN_FIXTURE_BASE=<fixture>`。P2P 使用 `FLUXDOWN_LIBTORRENT_FIXTURE`。大媒体用例需要服务根目录提供 H.264/AAC 的 `large.ts`，回传成品小于服务上传限额 32 MiB。

Windows/Linux GUI、iPhone 运行、长期后台、真实磁盘满/系统强杀及 16 KB 内核设备未覆盖。HLS 外置音轨/多 MAP 仍明确拒绝。主机回归与设备定向测试不意味着任意公网 Torrent/Magnet 可完成。

## 正式发布回验

源码 `70390a3cb67477cc2f7d3421fa6211818b94146c` 已推送 `main`，新标签 `v1.0.30` 指向同一提交。手动 [构建 46182896348](https://github.com/lonnnnnng/fluxdown/actions/runs/46182896348) 的 10 个作业全部成功；本次没有改写标签或重跑发布流水线。[v1.0.30](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.30) 为非草稿、非预发布且已成为 latest。

公开 10 个附件全部回下载，名称、字节数、SHA-256 与 GitHub API digest 和内部 `fluxdown-release-provenance` 清单一致；清单的源码提交、run 和 attempt 已核对，见 [机器结果](artifacts/runtime-1.0.30/published-assets.json)。页面未生成文件校验表格。后续文档补验提交只更新报告，不改变已发布源码或资产。

Android 公开 APK 为 `dev.fluxdown.mobile`、`1.0.30 (2032)`、仅 arm64-v8a，51,327,227 B。证书 SHA-256 `4945a55f7683a1f8876a746f9942be9dd44afbfbe0defd6165acbfee53c96079` 与上一正式版一致，APK 内 10 个原生库 ELF/ZIP 16 KB 对齐全部通过。使用 `adb install -r` 覆盖红米上的 1.0.29，原 firstInstallTime 与两项旧任务保留。正式入口新建 `release-130-http.bin`、`release-130-hls.mp4` 均完成（44 B / 40.4 KB）；此普通私有目录 smoke 以真实界面终态与服务请求为证，不冒充独立文件哈希。进程日志未发现 `FATAL EXCEPTION`、`Fatal signal` 或 `E/flutter`。独立验证包已卸载，手机保留正式 1.0.30。

![正式 APK 升级与下载](artifacts/runtime-1.0.30/android-ci-release.png)

CI macOS DMG（6,886,923 B）镜像校验、严格资源签名和 Applications 安装入口通过；只读挂载后直接运行其中的应用完成 HTTP/HLS，逐项哈希及媒体校验通过，见 [CI DMG 运行结果](artifacts/runtime-1.0.30/mac-ci-smoke.json)。公开 APK/DMG 均与已验证 CI artifact 逐字节一致。测试后退出独立应用、卸载镜像。

三平台 Release CLI 在各自 runner 实际运行 detect/add/pause/resume/run/list/download，均为 1.0.30、passed、262,144 B、8 次 Range，SHA 相同。远端 iOS simulator/unsigned app 构建通过，但没有新增 iPhone 运行证据。本轮 LAN HTTP/SFTP/P2P fixture 和临时容器已停止，文中的动态地址不再保持服务。
