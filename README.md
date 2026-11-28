# FluxDown

[English](README.en.md)

FluxDown 是一款面向桌面端和移动端的多协议下载器。当前源码版本为 [1.0.28-alpha.1](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.28-alpha.1)，这是仅移动端的 Alpha 发布；桌面稳定版仍为 [1.0.27](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.27)。以下功能说明以当前源码为准，历史验证单独标注。

开发说明（2026-11-28）：Kotlin 重写版已独立为 [KDown](https://github.com/lonnnnnng/KDown)。本仓库继续维护 Rust、桌面 GUI、CLI 和 Flutter 移动端。主线源码已回迁 HTTP 416、HLS 缓存与内存、Torrent 进度和队列竞态修复，尚未发布新版本；范围及验证见 [共享 Rust 修复回迁记录](docs/rust-backport-20261128.md)。本次审查进一步补齐续传身份校验、同名任务输出保护、停滞暂停、重下并发和移动端异常恢复，并将失效的插件依赖本地化，见 [审查修复与验证](docs/code-review-fixes-20261128.md)。

### 主线收尾（2026-11-28，未发布）

已接通 Flutter → Rust 的 SFTP 主机指纹校验；修复旧 Torrent/Magnet 迁移后丢失；HLS 下载后进入移动端转封装与最终 SHA-256 校验，支持暂停和重启后继续收尾。macOS 原生 GUI 下载/暂停重启续传、红米 Note 8 Pro 的 7 项定向回归已通过，见 [Flutter 主线回归报告](docs/flutter-mainline-verification-20261128.md)。Android 的 libtorrent 已从源码重编为 16 KB 对齐，Debug/Release APK 与 AAB 原生库检查通过，红米启动警告消除，种子/磁力文件选择与暂停恢复真机回归通过；尚未验证 16 KB 内核设备，见 [修复报告](docs/android-16kb-verification-20261128.md)。

### 1.0.28-alpha.1 移动端 Alpha（2026-09-28）

将 Android/iOS 的 Torrent/Magnet metadata 获取和文件选择迁移到 Rust FFI；Rust 失败时直接显示错误，不再回退到 Dart metadata 解析。该版本只发布 Android arm64-v8a 移动包，桌面端不重新发布。详见 [发行说明](docs/releases/1.0.28-alpha.1.md)。

### 1.0.27 更新（2026-09-27）

补齐移动端输入校验、启动恢复竞态和 iOS Simulator UI smoke，修正 Torrent/Magnet 详情页的文件级状态指标，并同步 P1 验收记录。P2-06 正式签名与合规分发仍按环境条件保留为未完成项。详见 [发行说明](docs/releases/1.0.27.md)。

### 1.0.26 更新（2026-09-26）

补强 Android Release 协议验收取证、Torrent/Magnet 独立目录与 SHA-256 校验，并同步 macOS 当前 GUI 回归报告和跨平台验证文档。详见 [发行说明](docs/releases/1.0.26.md)。

## 当前状态

- 桌面端支持 Windows、macOS、Linux，包含 `fluxdown` CLI 和 Tauri + React GUI。
- 移动端支持 Android 和 iPhone，使用 Flutter App。
- 桌面端 GUI 收敛为下载列表和设置两页，并采用紧凑的状态侧栏、传输指标栏和任务表格；移动端首页保留任务队列和设置入口。
- 桌面任务行支持点击开始/暂停，右键、长按或三点按钮打开操作菜单；菜单集中提供复制、打开、分享、属性、重新下载和删除。
- 新建任务支持输入链接、自动识别协议、自动命名、另存文件名和保存位置；桌面、CLI 和移动端均支持可选 SHA-256 文件校验，移动端还支持扫码和剪切板填入链接。
- 设置项包含下载保存位置、并发下载数、下载线程数、自动重试数和最大下载网速。
- 桌面端支持系统托盘、关闭窗口驻留、单实例、完成/失败通知和可关闭的剪贴板监听；包含检查更新、下载安装包和窗口尺寸恢复。
- 桌面任务显示预计剩余时间（ETA），支持每任务限速；每任务配置优先于全局限速。移动端目前仍使用全局下载设置。
- 支持 HTTP/HTTPS、WebDAV/WebDAVS、FTP/FTPS、m3u8/HLS、SFTP、SMB、`.torrent`、Magnet 和 ed2k 移交。
- Torrent/Magnet 获取 metadata 后会展示真实文件名；桌面新建弹框会展示文件树并支持多选，移动端支持文件选择和文件夹详情，CLI/Tauri command 支持按文件编号选择。桌面详情面板展示文件、tracker、peer 和会话速率，完成文件可直接打开；当前源码已补齐运行中分文件进度，静态 metadata 不冒充下载进度。
- HLS 支持 master 清晰度编号、分片缓存恢复和可选保留 TS；桌面、CLI 与移动端新建任务均可配置，默认按平台能力转封装为 `.mp4`，失败时安全回退为 `.ts`。
- 移动端限速、暂停取消、FTP/SFTP/SMB/HLS 分块取消和 Torrent 速度配置已接入统一下载控制器；ed2k 外部移交成功后使用 `handedOff` 状态，不冒充 FluxDown 内建下载完成。
- CLI 和桌面端会脱敏 URL 中的用户名和密码，并支持使用系统凭据库引用避免把新凭据写入队列；另存文件名会规范化为单文件名。Android/iOS 设置页已通过 Keystore/Keychain 保存并选择凭据引用，密码凭据只在运行时临时注入 Rust 或 Dart 请求，不把密码写入任务 JSON。
- 移动端协议识别通过 FFI 调用 Rust，Torrent/Magnet metadata 预览统一由 Rust 提供；Rust metadata 接口不可用或解析失败时新建任务直接报错。native 库可用时 HTTP/HTTPS/WebDAV(S)/HLS，以及完成 metadata 选择的 Torrent/Magnet 优先走 Rust 队列，SFTP 私钥和 ed2k 仍由 Dart/移动原生适配器执行。
- 普通提交和 tag 推送不会触发 GitHub Actions；只有明确打包或发版时才手动运行流水线。

### 1.0.20 更新（2026-09-12）

修复 iOS simulator 构建缺少 `libtorrent_flutter` 模拟器静态库和 Swift 异步回调生命周期标注的问题；新增构建前 simulator slice 自动补齐与 `lipo` 完整性校验，并统一 CocoaPods UTF-8 环境。详见 [发行说明](docs/releases/1.0.20.md)。

### 1.0.21 更新（2026-09-12）

修复 CI 在尚未生成 `ios/.symlinks` 时无法准备 `libtorrent_flutter` simulator slice 的问题：构建脚本现在会从锁定版本对应的 Pub 缓存包回退处理，再执行上游 slice 补齐与 `lipo` 校验。桌面端、Android、CLI 和 iOS 构建流程保持不变。详见 [发行说明](docs/releases/1.0.21.md)。

### 1.0.23 更新（2026-09-25）

修复 Android Torrent/Magnet 多文件任务完成状态可能停留在 `0 B` 或重启后回退为暂停的问题：增加原生状态低频轮询并等待文件落盘后再持久化最终状态。补充真实 Android 真机 Torrent/Magnet metadata、多文件选择、取消不建任务、详情页和进程重启恢复验证。详见 [发行说明](docs/releases/1.0.23.md) 和 [验证记录](docs/download-verification.md)。

### 1.0.24 更新（2026-09-26）

修复 iOS 发布流水线对 Git 依赖 `libtorrent_flutter 2.0.1` 的 Pub 缓存目录识别错误：构建脚本现在按锁定的 `resolved-ref` 查找 Git checkout，并兼容 hosted 包与 Flutter 插件链接。详见 [发行说明](docs/releases/1.0.24.md)。

### 1.0.22 更新（2026-09-12）

修复 iOS Release 流水线只补齐 simulator slice、未补齐 `ios-arm64` 真机 slice 的问题；现在会同时恢复并校验 device 与 simulator 两套静态库，确保 simulator 和 unsigned device 构建都能完成。详见 [发行说明](docs/releases/1.0.22.md)。

### 1.0.19 更新（2026-09-12）

新增移动端当前版本检查、Release Notes 展示和 Android APK 下载入口；优化更新弹框的长文案滚动和三按钮布局。同步桌面与移动端 Torrent/Magnet metadata、多文件选择、目录详情和暂停/继续/取消验证，并升级移动端 `libtorrent_flutter` 至 `2.0.0`。此前的跨端下载、异常恢复、默认参数和发行资产精简继续保留。详见 [发行说明](docs/releases/1.0.19.md)。

### 1.0.17 更新（2026-09-08）

修复 Windows 桌面程序被错误编译为 Console 子系统的问题，启动应用不再同时显示命令行窗口，关闭无关控制台也不会连带退出应用。后台可选后端探测在 Windows 下不再闪出控制台；新增真实 EXE 的 PE 子系统发布门禁，桌面程序必须为 GUI，CLI 继续保留 Console。详见 [发行说明](docs/releases/1.0.17.md) 和 [验证记录](docs/download-verification.md)。

### 1.0.16 更新（2026-09-08）

iOS FFI 链接、移动端 JSON 解码/内存释放、桌面 Torrent 分文件进度及队列跨进程写入竞态已修复。公开 Assets 精简为 11 个上传文件，加源码包共 13 项；新增保守的二进制裁剪、Dart 符号分离与安装包压缩，`1.0.16` 历史包保留当时的 Android 三种架构。详见 [发行说明](docs/releases/1.0.16.md)、[包体优化记录](docs/release-size-optimization.md) 和 [修复验证报告](docs/bugfix-verification-20260908.md)。

## 界面截图

以下截图均来自 `v1.0.17`，展示 Windows、macOS 与 Android 三端的下载列表、新建任务和设置界面。

### Windows 桌面端

| 下载列表 | 新建任务 | 设置 |
| --- | --- | --- |
| <img src="img/v1.0.17/windows/download-list.png" alt="Windows 下载列表" width="320"> | <img src="img/v1.0.17/windows/new-task.png" alt="Windows 新建任务" width="320"> | <img src="img/v1.0.17/windows/settings.png" alt="Windows 设置" width="320"> |

### macOS 桌面端

| 下载列表 | 新建任务 | 设置 |
| --- | --- | --- |
| <img src="img/v1.0.17/macos/download-list.png" alt="macOS 下载列表" width="320"> | <img src="img/v1.0.17/macos/new-task.png" alt="macOS 新建任务" width="320"> | <img src="img/v1.0.17/macos/settings.png" alt="macOS 设置" width="320"> |

### Android 端

| 下载列表 | 新建任务 | 设置 |
| --- | --- | --- |
| <img src="img/v1.0.17/android/download-list.png" alt="Android 下载列表" width="220"> | <img src="img/v1.0.17/android/new-task.png" alt="Android 新建任务" width="220"> | <img src="img/v1.0.17/android/settings.png" alt="Android 设置" width="220"> |

## 验证边界

| 平台 | 已验证 | 仍需补充 |
| --- | --- | --- |
| macOS 桌面/CLI | release CLI 覆盖 HTTP/HLS/FTP/FTPS/SFTP/SMB/Torrent/Magnet 和队列控制；桌面 GUI 前台已完成 12 类协议真实验证；Tauri command 覆盖 HTTP/HLS/WebDAV/FTP/FTPS/SFTP/SMB/Torrent/Magnet。 | ed2k 仍按产品定义移交外部客户端；WebDAV/WebDAVS 已验证传输映射，完整目录遍历仍需单独补。 |
| Windows 桌面/CLI | CI 产物已发布；Windows 开发机完成 CLI 12 协议真实用例验证和原生 Tauri GUI 前台 12 协议验证，ed2k 按产品定义完成系统移交验证。`1.0.11` 又用公网真实资源（Cloudflare、curl.se、Apple BipBop、Rebex、Debian）复验了 CLI 与原生 GUI 的 HTTP/HTTPS、FTP、SFTP、HLS、队列控制和限速，见 [Windows 真实资源验证报告](docs/windows-real-resource-verification.md)。 | ed2k 不是 FluxDown 内建下载完成；GUI 验证使用 E2E 专用窗口和隔离队列。FTPS 对强制 TLS 会话复用的服务器（vsftpd 默认配置、Rebex）暂不支持数据传输，由 suppaftp 引擎上游限制决定（[suppaftp#93](https://github.com/veeso/suppaftp/issues/93)）。 |
| Linux 桌面/CLI | CI 已生成 Linux CLI、GUI 可执行文件、`.deb`、`.rpm` 并做非空检查。 | 尚未在 Linux 桌面环境安装 GUI 并完成真实下载。 |
| Android App | 上一版 `1.0.26 (27)` Release 已安装启动，Rust FFI 队列真机用例覆盖 HTTP、HLS TS、master variant/fMP4，四个任务均完成；本版继续保留移动端输入校验和启动恢复修复。Flutter 全量测试和 host Rust FFI 回归通过。 | ed2k 仍按外部 handler 边界处理；扫码、目录授权、iOS/Android 长时间后台和正式签名分发仍需按环境补验。 |
| iOS App | 当前 simulator 已完成 HTTP、fMP4/BYTERANGE/TS HLS smoke，并通过 `verify:ios:ui` 完成任务页/设置页切换和存储统计检查；unsigned device app 构建通过，最终二进制均检查到 8 个 FFI 导出符号。 | 签名 IPA、iPhone 真机扫码、文件选择、分享/打开仍待补；Release 不提供普通用户可安装的 iOS 包。 |

上表中的历史下载验证不能替代当前版本回归。完整证据见 [下载验证状态](docs/download-verification.md)。

## 快速开始

### CLI

```sh
cargo run -p fluxdown-cli -- doctor
cargo run -p fluxdown-cli -- detect "https://example.com/file.zip"
cargo run -p fluxdown-cli -- download "https://example.com/file.zip" --output ./downloads
cargo run -p fluxdown-cli -- add "https://example.com/file.zip" --output ./downloads
cargo run -p fluxdown-cli -- run --concurrency 2
# HLS 主播放列表选择第 2 个 variant，并保留 TS 原始输出
cargo run -p fluxdown-cli -- download "https://example.com/master.m3u8" --output ./downloads --hls-variant-index 1 --hls-keep-ts
```

`download` 会立即执行下载并打印 JSON 摘要；`add` 会写入队列；`run` 按并发数执行队列。`--sha256 <64位hex>` 可用于校验最终文件。HLS 命令支持 `--hls-variant-index <下标>`（从 0 开始）和 `--hls-keep-ts`；`download`/`add` 用于保存任务配置，`start`/`run` 可临时指定 variant 或启用 TS 输出。

### 桌面端

```sh
npm ci
npm run desktop:build
```

macOS 构建产物位于 `target/release/bundle/macos/FluxDown.app`；运行 `npm run desktop:dmg` 可生成标准拖拽安装镜像。打开 DMG 后将 `FluxDown.app` 拖到“应用程序”目录，安装后直接点击 `/Applications/FluxDown.app` 启动。原生开发调试运行 `npm run desktop:dev`；仅预览前端运行 `npm run desktop:web`。

### Android

```sh
cd apps/mobile
flutter analyze
flutter test
flutter build apk --debug
flutter build apk --release --split-per-abi --target-platform android-arm64
cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk build/app/outputs/flutter-apk/app-release.apk
flutter build appbundle --release
```

上述 Flutter 命令不会自动编译 Android Rust 库。要验证 FFI 路径，先按 [移动端 FFI 构建](docs/build-release.md#移动端-rust-ffi) 生成 `jniLibs`；未打包时协议识别回退 Dart，不能据此判定 FFI 可用。

### iOS

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
cd apps/mobile
flutter build ios --simulator
LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 flutter build ios --no-codesign
```

Runner 构建阶段自动编译并静态链接 Rust FFI，最低部署版本为 iOS 15.0。签名 IPA 还需要 Apple certificate、provisioning profile、Team ID 和 keychain 密码，详见 [构建与发布](docs/build-release.md)。

## 发布产物

`v1.0.16` 与 `v1.0.17` 的 Release 页面共有 11 个上传文件。从 `v1.0.18` 起精简为以下 10 个公开文件，加上 GitHub 自动提供的 ZIP/TAR.GZ 源码包后共 12 项：

| 用途 | 下载内容 |
| --- | --- |
| 手机安装 | Android release APK |
| 桌面安装 | Windows x64 Setup EXE、macOS ARM64 DMG、Linux x64 DEB/RPM |
| 命令行 | Windows x64 CLI ZIP、macOS ARM64 / Linux x64 CLI TAR.GZ |
| 许可说明 | LICENSE、第三方许可证清单 |

Debug APK、AAB、iOS 验证包、MSI、裸桌面程序和 macOS App 目录继续保留在对应构建的 Actions Artifacts，不进入普通用户下载区。移动端 Alpha 的签名与验证边界见 [发行说明](docs/releases/1.0.28-alpha.1.md)，桌面稳定版边界见 [1.0.27 发行说明](docs/releases/1.0.27.md)。

发布 manifest 继续在流水线内部生成和校验，但不再作为公开附件或展示在 Release 页面；三个 ZIP/TAR.GZ 是独立 CLI 版本，不是桌面安装包的重复副本。

CLI 解压后运行 `fluxdown` / `fluxdown.exe`，Unix 可执行权限已保留。后续 Android Release APK/AAB 仅提供 `arm64-v8a`，以避免重复携带三套 Rust 原生库；Release 启用 R8，Dart 符号和 R8 mapping 单独保存在 Actions Artifacts，不是从 App 删除功能。历史版本的 ABI 范围以对应发行说明为准。

Release 页面：[移动端 Alpha 1.0.28-alpha.1](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.28-alpha.1) · [桌面稳定版 1.0.27](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.27)。

## 文档

- [文档索引](docs/README.md)
- [需求文档](docs/requirements.md)
- [技术架构](docs/architecture.md)
- [协议支持矩阵](docs/protocols.md)
- [下载验证状态](docs/download-verification.md)
- [2026-09-08 修复验证与文档差异](docs/bugfix-verification-20260908.md)
- [构建与发布](docs/build-release.md)
- [第三方许可证清单](docs/third-party-licenses.md)
- [运维与安全](docs/operations-security.md)
- [路线图](docs/roadmap.md)

## 许可证

FluxDown 自有代码采用 MIT License，见 [LICENSE](LICENSE)。移动端 torrent/magnet 使用的 `libtorrent_flutter` 包含 GPL 许可原生组件，正式分发商店版本前需要完成许可证义务审查；详情见 [第三方许可证清单](docs/third-party-licenses.md)。
