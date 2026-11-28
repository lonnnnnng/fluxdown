# Flutter 主线收尾与定向回归

日期：2026-11-28。基线：`main` / `7f3aaeb` 加本轮修复，版本保持 `1.0.28-alpha.1+29`。修复已纳入主线提交 `587df95`，尚未发布。

## 修复内容

1. SFTP：设置导入的 known_hosts 正文现在为每次运行生成独立文件；单任务和队列都传入 Rust。配置清空后不再使用旧策略，路径/正文不进入任务 JSON。运行异常退出而未确认句柄终态时保留策略快照，避免在仍握手时删除文件。
2. 旧任务：无 metadata 的 Torrent/Magnet 保留在 Flutter 例外投影；合并先计算再清空列表，修复原级联 clear 导致的丢失。native 不可用时也按时间戳/终态合并，保留 tombstone，避免删除记录复活或已完成任务再次下载。
3. HLS：新增默认 false 的 `hls_pending_finalize` 与本次运行选项 `hlsNativeFinalize`。Flutter 请求平台收尾时，Rust 先保存 TS/fMP4，不校验中间 TS 的 MP4 hash、不提前 finished；平台封装与最终校验成功后再持久化文件名、大小、完成时间并清理 TS。
4. Android：MediaMuxer 必须成功 stop/release 后才发布文件；每轮独立临时路径与 operationId 取消。失败/暂停保留源媒体，重启继续只做收尾；失败 hash 重启仍保持失败。转封装不阻塞其他 Rust 任务的轮询。
5. 验证入口：新增可复用主机/真机回归、一次性 LAN SFTP/HLS fixture 和 macOS GUI 暂停重启脚本；既有 GUI 协议脚本增加 `--protocols` 子集，不再为 HTTP/HLS 检查关闭第三方下载器。

任务 JSON 新字段在 Rust、FFI、Dart 之间完整读写，旧文件缺字段按 false。C ABI 仍为 1、Rust schema 仍为 2。普通桌面/CLI 没有启用移动收尾选项，原输出行为不变。Android `.so` 已从本轮源码重编，SHA-256 为 `23ae700040d0730b44517d71415f289390ed08b571632e4707c8cc4b2ac35730`。

## 环境

- macOS arm64，Rust 1.99.0。
- Flutter 3.41.9 / Dart 3.11.5，AGP 8.11.1，Gradle 8.14；`pub get --enforce-lockfile` 通过，未改依赖锁文件。
- 本机全局 Flutter 3.50 先出现 `ApplicationExtension.getDefaultConfig()` 不兼容；使用仓库外独立 SDK `../fluxdown-flutter-sdk-3.41.9`，不降级全局 SDK、不升级项目 AGP。
- Android：红米 Note 8 Pro，serial `wsvwypiz7xwslvl7`，Android 16。只操作该设备；本轮使用 `dev.fluxdown.mobile` Flutter Debug 包，KDown 未改动。
- SFTP/HLS fixture 在 Mac `192.168.1.11` 的随机端口提供，手机通过 LAN 访问。HTTP 续传测试由手机自身 `HttpServer` 监听 loopback，因此该用例的 `127.0.0.1` 指手机，不是电脑。

## 结果

| 检查 | 结果 | 实际覆盖 |
| --- | --- | --- |
| `cargo test --workspace --locked` | 216 通过，8 跳过 | core 125、CLI 41、desktop 38、FFI 12；8 项为原有外部环境桌面测试 |
| Flutter `analyze --no-pub` | 无问题 | 排除生成 build/平台目录后静态检查 |
| Flutter 全量测试，指定本轮 host FFI 与 LAN fixture | 125 通过 | 控制器/UI/存储/FFI 和新增 7 项定向用例 |
| Redmi `integration_test/mainline_regression_test.dart` | 两轮各 7 通过 | 真实 Rust FFI 与 Android 媒体通道；最后一轮包含失败 hash 重启保留 |
| macOS 原生 Tauri GUI HTTP/HLS | 2 项通过 | 界面新建、真实落盘、SHA-256、HLS ffprobe；独立 XDG 队列 |
| macOS 原生 GUI 暂停/重启/续传 | 通过 | 4 MiB 文件，507904 字节快照时暂停；应用进程退出后重启，Range 从 589824 开始，最终 SHA 一致 |
| macOS CLI queue controls | 通过 | 真实下载中暂停/继续、删除、持久化和 SHA-256 |
| 普通 Flutter arm64 Debug APK | 构建、安装、启动通过，存在兼容警告 | 当前源代码的普通主入口，不是仅测试入口 |

手机 7 项用例分别验证：

1. 旧 Torrent/Magnet 迁移、再次加载、无 native 回退和删除 tombstone。
2. native 孤儿种子缺 metadata 时保留到例外投影。
3. native 不可用时较新 Rust 完成记录优先于旧 Flutter running。
4. 512 KiB HTTP 实际收到字节后暂停，重建 controller 加载队列，再发 Range 续传并逐字节核对。
5. HLS 待收尾阶段加载、暂停、迟到回调保护、重启后本地重试和中间 TS 清理。此项使用可控封装回调制造竞态，不冒充真实媒体性能验证。
6. Rust SFTP 正确指纹下载成功、错误指纹失败且不落文件、清空策略后恢复；覆盖单任务与队列入口。
7. 真实 3 秒 H.264/AAC MPEG-TS HLS → Android MediaMuxer → MP4；错误最终 SHA 按失败处理并保留重试所需源文件，重启不变成完成或重新下载。

手机输出 MP4：41412 字节，ffprobe 识别 H.264/AAC，时长 3.065034 秒；SHA-256 `687569f3e2b1ae0d65fff52dcb0ab5156fe6f81ff4d593c1625bf96d55ecd706`。不同平台封装字节不必相同，分别检查容器、音视频流和正时长。

## 可复用命令

从仓库根目录准备本地 fixture，`<LAN-IP>` 使用手机可达的电脑地址；脚本打印随机 HTTP URL。fixture 仅含本轮生成的测试账号/主机密钥，结束后停止该进程即可停止它创建的容器。

```sh
python3 scripts/mobile-mainline-fixture.py --host <LAN-IP> --directory artifacts/mainline-fixture
cargo build --locked -p fluxdown-ffi
cargo ndk --target arm64-v8a --platform 24 -o apps/mobile/android/app/src/main/jniLibs build --release -p fluxdown-ffi --features fluxdown-core/vendored-openssl --locked
```

在 `apps/mobile` 使用 Flutter 3.41.9：

```sh
flutter pub get --enforce-lockfile
flutter test --no-pub --dart-define=FLUXDOWN_FFI_TEST_LIBRARY=<repo>/target/debug/libfluxdown_ffi.dylib --dart-define=FLUXDOWN_FIXTURE_BASE=<fixture-url>
flutter test --no-pub integration_test/mainline_regression_test.dart -d wsvwypiz7xwslvl7 --dart-define=FLUXDOWN_FIXTURE_BASE=<fixture-url>
```

macOS GUI 使用本轮 Debug 二进制并嵌入已构建前端：

```sh
npm --workspace apps/desktop run build
cargo build -p fluxdown-desktop -p fluxdown-cli --features tauri/custom-protocol --locked
python3 scripts/verify-macos-desktop-gui-protocols.py --app target/debug/fluxdown-desktop --fluxdown target/debug/fluxdown --skip-docker --protocols http,m3u8 --keep-work-dir
python3 scripts/verify-macos-gui-queue-controls.py --work-dir artifacts/mainline-gui-controls
```

GUI 暂停脚本先尝试辅助功能定位；当前 WebKit article 不暴露预期名称时使用已核验截图的单任务行相对位置，必须由后续 paused/Range/hash 断言确认，不以点击成功代替验收。首次定位失败日志已留在本地 artifacts，最终复跑通过。

## 证据与剩余边界

- [Android 真机日志](artifacts/flutter-mainline-20261128/android-regression.log)
- [Android MP4 检查](artifacts/flutter-mainline-20261128/android-remux-probe.json)
- [macOS GUI 下载](artifacts/flutter-mainline-20261128/macos-downloads.json)
- [macOS GUI 暂停/续传](artifacts/flutter-mainline-20261128/macos-pause-resume.json)
- [Android 16 KB 系统提示](artifacts/flutter-mainline-20261128/android-16kb-warning.png)
- 全量构建日志、截图和媒体保存在本地 `artifacts/flutter-mainline-20261128/`，不提交临时密钥、fixture 配置或全目录。

本轮最初的普通 Debug 启动曾出现“应用不符合 16 KB 对齐要求”。后续逐库检查确认：10 个库中仅 `liblibtorrent_flutter.so` 的 ELF 不符合 16 KB 对齐；系统列出的其他“未知错误”没有对应的 ELF/ZIP 对齐失败。已将同版本桥接和 libtorrent 源码重新链接，Debug/Release APK 与 AAB 检查通过，红米启动 `pageSizeCompat` 从 `4` 变为 `0`，警告消除。后续修复与真实 P2P 结果见 [16 KB 报告](android-16kb-verification-20261128.md)。16 KB 内核与全协议 Release 尚未验收。

此报告原始 Debug APK SHA-256（修复对齐前）：`69ae1226ca798f59dd5d99c496bd6c92906f460ae2552dcd62bebbd013edeb37`。后续新包校验见 16 KB 报告。

未验证：iOS 真机/模拟器本轮运行、Windows/Linux、大媒体内存和全部编码组合、系统杀进程的长时后台恢复、全协议 Release。Android 的迁移重启用例重建控制器并重读文件，macOS 暂停用例真实退出进程；两种证据不混同。iOS 继续使用现有 Dart 本地封装，尚未完成大文件流式化。
