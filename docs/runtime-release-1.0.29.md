# 1.0.29 Android / macOS 定向运行验收

日期：2026-11-29（北京时间）。代码包含可靠性修复 `e0d87f3`、桌面大队列优化 `8fd2c54` 和本版发布准备。以下为本版本实际执行结果，不以历史全协议报告替代。

## 环境与结论

- Android：Redmi Note 8 Pro，Android 16，设备 `wsvwypiz7xwslvl7`；未操作同时连接的 POCO。
- Flutter 3.41.9、Rust 1.99.0、NDK 28.2.13676358；Android 仅构建 arm64-v8a。
- macOS：Apple Silicon，原生 Tauri Release `.app` 和 Release CLI，版本均为 `1.0.29`。
- Android 设备集成测试 **23/23 通过，无跳过**；普通 Release APK 另行安装，从实际新建弹框完成 HTTP 和 HLS 下载。
- macOS Release GUI 的 HTTP、HLS、Torrent、Magnet、暂停/退出/重启/继续及重新下载均通过；CLI smoke 通过。
- 本地普通 Android Release 使用测试证书，源版本 `1.0.29+31`，split APK 实际 versionCode `2031`。公开 APK 必须由 CI 使用既有正式证书重新生成，不能把本地测试签名包当作正式资产。

## Android 真机

| 测试入口 | 数量 | 实际覆盖 |
| --- | ---: | --- |
| `integration_test/mainline_regression_test.dart` | 8 | 旧 Torrent/Magnet 队列迁移、孤儿恢复、无 FFI 回退；Rust HTTP 暂停/重启控制器/Range 续传；混合私钥 SFTP 调度；HLS 迟到回调；真实 SFTP 正确/错误/清空指纹；HLS 经 Android 原生转 MP4 与错误 SHA 失败 |
| `integration_test/reliability_regression_test.dart` | 7 | 无归属文件/符号链接保护、可信前缀与未记录尾部、检查点凭据脱敏、416 重取、错误 206 拒绝、HTTP 等待及 FTP/SFTP 握手停滞取消 |
| `integration_test/review_runtime_test.dart` | 8 | 系统安全存储；vendored libtorrent 与生产 Rust 两套 Torrent/Magnet 选中文件下载/暂停/继续/哈希；并发 1 下重下等待；普通 UI、主题、固定标题及新建弹框 |

集成测试使用 Debug 测试入口；混合队列的私钥执行器为测试替身，只证明调度路由，不是新的私钥 SFTP 网络验收。SFTP 指纹用例使用真实 SSH 服务。

Torrent/Magnet 每次仅选择 `a-selected.bin`，下载 2,097,152 B，暂停点 32,768 B，未选文件没有数据。四条链路 SHA-256 均为 `91d3beb88a9b2f778a6c44a1c53b63d3c79931845a9aef84b3fb414610bd1938`。做种端限制上传速度以便观察暂停，不是客户端下载性能成绩。

HLS 集成测试回传 MP4 由 `ffprobe` 验证为 H.264/AAC、3.065034 秒、41,412 B。普通 Release 界面另行完成 HTTP 44 B 和 `playlist.mp4` 40.4 KB；普通入口 smoke 以界面终态为证，不冒充独立文件哈希校验。

手工输入 `/storage/emulated/0/Android/data/dev.fluxdown.mobile/files/Download/runtime-1.0.29` 时设备拒绝写入，任务明确失败；默认私有目录下载正常。本轮未验收任意外部文本路径的可写性，外部目录应通过系统选择器授权。截图保留失败任务，未改成成功数据。

普通 APK 首次构建因测试残留的 `GeneratedPluginRegistrant` 引用 `integration_test` 失败。执行 `flutter pub get --enforce-lockfile` 后，用普通 `flutter build apk`（不跳过 pub）重新生成配置并构建成功，没有手改生成 Java。10 个原生库 ELF LOAD 和 ZIP 16 KB 对齐全部通过；这不是 16 KB 内核设备运行测试。

## macOS Release GUI 与 CLI

| 场景 | 结果与证据 |
| --- | --- |
| HTTP / HLS | 两项 finished，逐项 SHA-256 一致，见 [结果](artifacts/runtime-1.0.29/mac-http-hls.json) |
| 暂停与重启续传 | 4 MiB 文件暂停于 720,896 B；退出后重启并从同偏移 Range 续传，最终 SHA 一致；重新下载发起完整 GET，见 [结果](artifacts/runtime-1.0.29/mac-controls.json) |
| Torrent / Magnet 文件选择 | 新建弹框取消选择第二个文件，canonical 索引 `[0]`；两种协议均完成 2 MiB 文件，SHA 与 Android 一致，见 [结果](artifacts/runtime-1.0.29/mac-p2p.json) |
| CLI | `detect/add/pause/resume/run/list/download` 通过；262,144 B，8 次 Range，SHA `31a1f9dea0169551092d05e8bf4a446228c8c3eb4c9b713c66adcb7fd53c89be` |
| DMG | 本地生成 `FluxDown_1.0.29_aarch64.dmg`，ad-hoc 签名结构与 `hdiutil verify` 通过；远端正式产物另行核验 |

桌面 GUI 使用独立 XDG 队列和本次启动的 Release 进程，未修改用户默认下载队列。

## 复跑与证据

Android 使用 Flutter 3.41.9，在 `apps/mobile` 执行 `flutter test --no-pub integration_test/<上表文件> -d <serial>`。mainline 另传 `--dart-define=FLUXDOWN_FIXTURE_BASE=<fixture-url>`；review_runtime 另传 `--dart-define=FLUXDOWN_LIBTORRENT_FIXTURE=<p2p-fixture-url>`。服务由 `scripts/mobile-mainline-fixture.py` 和项目 libtorrent fixture 脚本提供。

桌面使用 `scripts/verify-macos-desktop-gui-protocols.py`、`scripts/verify-macos-gui-queue-controls.py`、`scripts/verify-macos-review-p2p.py`，显式指定 `--app target/release/bundle/macos/FluxDown.app/Contents/MacOS/fluxdown-desktop --fluxdown target/release/fluxdown`。CLI 使用 `scripts/verify-release-cli-smoke.mjs`。

本次动态资源：`http://192.168.1.11:51027/sftp.bin`、`http://192.168.1.11:51027/hls/playlist.m3u8`、`http://192.168.1.11:51013/bundle.torrent`；Magnet infohash `e1716e47e9dd7b962f5717ab7a5059a0f9967277`，使用同端口本地 tracker。地址仅在 fixture 运行期间有效。

完整本地日志及媒体：`artifacts/runtime-1.0.29/`、`/tmp/fluxdown-129-*.log`。仓库保留精简 JSON 和截图：

![Android 普通 Release HTTP 与 HLS](artifacts/runtime-1.0.29/android-release.png)

![macOS Release 下载列表](artifacts/runtime-1.0.29/mac-queue.png)

## 发布过程

首次远端构建 `46167534054` 在 Android 安装 NDK 阶段因 `sdkmanager: command not found` 退出；尚未编译应用或创建 Release。已将安装命令改为使用 `ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager` 并检查可执行性，避免依赖 runner PATH。

用户明确批准后，未发布的 `v1.0.29` 标签更新到 `75003f9ad73b1e2d5a5405566f77c1ac24c6414f`。第二次构建 `46168607165` 全部必需作业成功，Android、三平台桌面/CLI、iOS simulator/unsigned app 构建门禁通过，已创建 [v1.0.29 正式 Release](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.29)，非草稿、非预发布，并确认是 latest。

公开 10 个附件全部回下载，名称、大小、SHA-256 与 GitHub API digest 一致；公开 APK/DMG 与下文实测的 CI 产物逐字节一致。公开 macOS CLI 解压后再次完成 smoke。Release 页面没有文件校验表格。机器结果见 [附件回验记录](artifacts/runtime-1.0.29/published-assets.json)。本轮 HTTP/SFTP/P2P fixture 已停止，动态局域网链接不再保持服务。

## CI 产物补验

修复提交 `75003f9` 的 [构建 46168607165](https://github.com/lonnnnnng/fluxdown/actions/runs/46168607165) 生成的 Android APK 已回下载，包名 `dev.fluxdown.mobile`、版本 `1.0.29 (2031)`、仅 arm64-v8a，大小 51,310,791 B，SHA-256 `26f3732c2f6f6a649f008255acf9d376e821f970a20915b22c97b6ceafa70c14`。证书 SHA-256 为 `4945a55f7683a1f8876a746f9942be9dd44afbfbe0defd6165acbfee53c96079`，与上一正式版一致；全部 10 个原生库对齐检查通过。

仅卸载本轮新装的测试签名版后，在同一红米安装 CI 正式签名 APK，通过实际新建弹框完成 HTTP 44 B 与 HLS→MP4 40.4 KB；抓取的进程日志没有 `FATAL EXCEPTION`、`Fatal signal` 或 `E/flutter`。保留此正式签名版供后续使用。

CI macOS DMG 经 `hdiutil verify` 验证并只读挂载，确认内含 v1.0.29 arm64 应用和指向 `/Applications` 的安装链接，`codesign --verify --deep --strict` 通过。从镜像直接运行应用，在隔离队列中再次完成 HTTP/HLS，哈希和 `ffprobe` 检查通过，见 [CI 应用运行结果](artifacts/runtime-1.0.29/mac-ci-smoke.json)。验证后已退出本次进程并卸载镜像。

三平台 Release CLI 在对应 GitHub runner 实际执行 smoke，均为 v1.0.29、`passed`、262,144 B、8 次 Range，SHA-256 均为 `31a1f9dea0169551092d05e8bf4a446228c8c3eb4c9b713c66adcb7fd53c89be`。这补充了本版 Windows/Linux **CLI** 运行证据，仍不能替代其桌面 GUI 验收。

![CI 正式签名 APK](artifacts/runtime-1.0.29/android-ci-release.png)

## 未覆盖范围

- 两端定向回归不等于 12 类协议全量 Release 验收，也不能证明任意公网 P2P 资源可下载。
- Windows/Linux 桌面 GUI 和 iPhone 真运行、长期后台、16 KB 内核设备、大媒体与更多编码未覆盖。
- HLS 外置音轨和多初始化段切换明确拒绝，尚不支持合并。
- Flutter analyze、桌面 lint、队列合并及 CI 配置测试通过；大队列浏览器/后端测试见 [专项报告](desktop-queue-optimization-20261129.md)。
