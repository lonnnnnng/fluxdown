# FluxDown

[English](README.en.md) · [下载应用](https://github.com/lonnnnnng/fluxdown/releases/latest) · [使用文档](docs/README.md) · [版本说明](https://github.com/lonnnnnng/fluxdown/releases) · [路线图](docs/roadmap.md)

FluxDown 是一款开源多协议下载器，提供 Windows、macOS、Linux 桌面应用、Android 应用与命令行工具。桌面与移动端围绕「任务」和「设置」组织界面，支持批量排队、暂停恢复、Torrent 文件选择和 HLS 视频下载。

共享下载核心使用 Rust，桌面界面使用 Tauri + React，移动界面使用 Flutter。iOS 源码和构建流程已包含在仓库中，目前不提供面向普通用户的可安装包。Kotlin Android 客户端由独立项目 [KDown](https://github.com/lonnnnnng/KDown) 维护。

## 下载与安装

前往 [GitHub Releases](https://github.com/lonnnnnng/fluxdown/releases/latest)，按设备选择安装包：

| 平台 | 文件 | 使用方式 |
| --- | --- | --- |
| Android ARM64 | `FluxDown-<版本>-android-release.apk` | 在手机上安装 APK，仅支持 `arm64-v8a` |
| Windows x64 | `FluxDown-<版本>-windows-x86_64-setup.exe` | 运行安装向导 |
| macOS Apple Silicon | `FluxDown-<版本>-macos-aarch64.dmg` | 将 FluxDown 拖入「应用程序」，之后从应用图标启动 |
| Linux x64 | `.deb` / `.rpm` | 使用发行版对应的软件包管理器安装 |
| 命令行 | `fluxdown-<版本>-<平台>.zip` / `.tar.gz` | 解压后运行 `fluxdown` 或 `fluxdown.exe` |

标准 Release 提供 10 个附件：5 个应用安装包、3 个 CLI 压缩包和 2 份许可证说明。GitHub 另附 2 个源码压缩包；CLI 压缩包不是桌面安装包的重复副本。AAB、调试包、符号与 iOS 构建验证包保留在 Actions Artifacts。

当前尚未完成全部平台的正式签名与商店分发配置。Android 签名取决于发布配置，Windows Authenticode、macOS 公证与 iOS 签名安装的具体状态见对应[版本说明](docs/releases/)。

## 界面

以下为 2026-11-28 主线开发构建的实际界面截图，截图内版本号可能为发布前版本。任务示例来自真实下载验证，截图不代表所有协议均已验收。

### 桌面端

<img src="docs/artifacts/flclash-ui-20261128/macos-native-queue.png" alt="macOS 下载任务页面" width="1000">

| 新建任务 | 设置 |
| --- | --- |
| <img src="docs/artifacts/flclash-ui-20261128/macos-native-new.png" alt="macOS 新建下载" width="480"> | <img src="docs/artifacts/flclash-ui-20261128/macos-native-settings.png" alt="macOS 设置" width="480"> |

Windows、macOS 和 Linux 使用同一套桌面界面；上图来自 macOS 原生应用。

### Android

| 下载任务 | 新建任务 | 浅色设置 | 深色设置 |
| --- | --- | --- | --- |
| <img src="docs/artifacts/flclash-ui-20261128/android-queue-light.png" alt="Android 下载任务" width="220"> | <img src="docs/artifacts/flclash-ui-20261128/android-new-light.png" alt="Android 新建下载" width="220"> | <img src="img/current/android-settings-light.png" alt="Android 浅色主题设置" width="220"> | <img src="img/current/android-settings-dark.png" alt="Android 深色主题设置" width="220"> |

## 主要功能

- **统一队列**：状态筛选、真实进度与时间、多选暂停/继续/重试/移除；等待任务支持优先级与队首/队尾调整。完成任务显示完成时间，Torrent 文件进度来自引擎，未知进度显示 `--`。
- **便捷新建**：自动识别协议与文件名，可修改保存名称、目录并填写 SHA-256；支持多行链接或 TXT 批量预览去重，再逐项确认。移动端支持剪贴板、二维码和 Android 系统分享；桌面可接收拖放种子和系统文件/磁力关联。
- **Torrent / Magnet**：先获取元数据和文件清单，确认所选文件后创建任务；以目录组织多文件下载，并提供资源详情。
- **HLS 视频**：支持 VOD、清晰度/音轨语言选择、AES-128、fMP4、BYTERANGE 和缓存恢复；桌面/CLI 用 FFmpeg、Android 用系统媒体接口合并外置音轨为 MP4。iOS 外置音轨合并尚未接入，保留 TS 与外置音轨合并不能同时选择。
- **下载控制**：并发排队、多线程、失败重试、所有任务共享的总下载限速；单任务上限同时生效。Android 通知可暂停/继续，下载结束可显示完成提醒。
- **外观与系统集成**：浅色、深色与跟随系统；移动端使用悬浮导航，设置标题固定。桌面端支持托盘、关窗驻留、单实例、通知、窗口恢复和可关闭的剪贴板监听。
- **持久化与凭据**：本地保存队列与设置，支持恢复旧任务；可使用系统安全存储中的凭据引用，SFTP 可配置主机指纹校验。
- **维护工具**：主动备份/恢复队列和设置，导出不含链接、路径及原始错误的诊断摘要；预览任务文件与缓存大小，可仅移除记录，或确认删除受管文件。备份包含原始链接和路径，不包含下载文件或安全凭据库。

支持任务编辑与一次性预约：排队、暂停或失败任务可在属性中编辑，替换失效链接会重新核验资源；已有下载数据暂不迁移文件名/目录。预约依赖应用进程运行，不承诺系统停止应用后唤醒，也不等同每日时间窗口。详见[任务编辑与预约说明](docs/improvements-followup-20261201.md)。

提供桌面/Android 待处理导入收件箱、混合队列恢复事务和 CLI `watch` 事件流；关闭导入弹框可稍后继续，未确认资源重启保留。详见[收件箱与恢复说明](docs/improvements-20261202.md)。

### 常用设置

| 设置 | 默认值 | 可选范围 |
| --- | --- | --- |
| 最大并发 | 5 | 1–30，超出数量排队 |
| 最大下载线程 | 16 | 1–32，实际并行能力取决于协议与服务器 |
| 自动重试 | 3 次 | 0–10，0 表示不自动重试 |
| 最大下载网速 | 不限速 | 可填写 `MB/s`，按字节计量 |
| 移动端主题 | 跟随系统 | 深色 / 浅色 / 跟随系统，选择后保存 |

## 协议支持

| 类型 | 能力与边界 |
| --- | --- |
| HTTP / HTTPS | 文件下载、条件续传、范围校验与服务器允许时的多连接下载 |
| WebDAV / WebDAVS | 通过 HTTP(S) 下载文件，不提供目录同步或上传 |
| FTP / FTPS | 文件下载；强制 TLS 数据会话复用的部分 FTPS 服务器仍受后端限制 |
| SFTP | 文件下载、密码凭据与主机指纹；移动端私钥握手由端侧适配器执行 |
| SMB | 文件下载，不承诺递归目录下载 |
| Torrent / Magnet | 元数据、多文件选择、下载与恢复；速度和可用性依赖 peer、tracker 和网络 |
| m3u8 / HLS | 点播分片下载与转封装；不支持 DRM、直播录制或多 `EXT-X-MAP` 切换合并 |
| ed2k | 移交已安装的外部客户端，FluxDown 不内建 eD2k 下载引擎 |

HTTP 来源缺少强 ETag 时，为避免拼接不同版本文件，使用单连接并可能重新完整下载；仅有 Last-Modified 不作为可信续传身份。下载不主动限速不等于任意来源都能跑满带宽。详见[协议矩阵](docs/protocols.md)。

## 开始使用

1. 打开设置，确认下载保存位置、并发和限速。
2. 在任务页点击新建，粘贴链接；手机上也可以扫码。
3. 检查名称和选项。Torrent/Magnet 需等待元数据，再选择所需文件。
4. 在任务列表查看进度，点击暂停或继续；完成后从菜单打开或分享文件。

CLI 示例中的 URL 是占位符，请替换为实际资源：

```sh
fluxdown doctor
fluxdown detect "https://example.com/file.zip"
fluxdown download "https://example.com/file.zip" --output ./downloads
fluxdown add "https://example.com/file.zip" --output ./downloads
fluxdown run --concurrency 5
fluxdown list
```

`download` 立即执行，`add` 写入队列，`run` 执行队列。HLS 可加 `--hls-variant-index 1` 选择清单原始索引为 1 的正片轨，或 `--hls-keep-ts` 保留 TS；单文件可加 `--sha256 <64位十六进制值>` 校验最终内容。其余参数运行 `fluxdown --help` 查看。

可用 `fluxdown watch --interval-ms 1000` 输出脱敏 NDJSON 队列事件。新任务自动固定本地路径；旧相对路径任务需 `fluxdown bind-paths <id> --base-dir <原工作目录>` 明确绑定后再执行，不会猜测旧文件位置。

普通 HLS 下载只保存已结束的媒体清单；仅需截取当前可见窗口时使用 `fluxdown download <m3u8链接> --hls-current-window`，这不是持续录制。详见[语义与验证范围](docs/reliability-20261203.md)。

## 从源码构建

需要 Rust **1.99.0**（由 `rust-toolchain.toml` 固定）、Node.js 22/npm；移动端使用 Flutter **3.41.9 / Dart 3.11.5**。Android 需要 JDK 17、Android SDK 和 NDK **28.2.13676358**，Apple 目标需要 macOS、Xcode 与 CocoaPods。

```sh
git clone https://github.com/lonnnnnng/fluxdown.git
cd fluxdown

# CLI
cargo build --release -p fluxdown-cli

# 桌面开发
npm ci
npm run desktop:dev

# 桌面打包
npm run desktop:build
```

移动端构建前必须准备对应目标的 Rust FFI 原生库。完整命令、Android arm64 打包、16 KB 检查和 iOS 构建见[构建与发布](docs/build-release.md)。Torrent 插件源码及原生依赖保存在 `vendor/`，不再依赖已失效的上游 Git 仓库。

普通代码或标签推送不会自动打包；流水线仅在明确需要打包或发版时手动运行。

## 验证与文档

Android 红米 Note 8 Pro 与 macOS 已有定向真实下载、暂停恢复、队列迁移和 P2P 文件选择证据。Windows/Linux/iPhone 的当前版本运行回归仍有待补项；Android 16 KB 静态对齐检查通过，16 KB 内核设备运行仍待验证。构建通过不等同于所有协议和设备均已验收。

- [文档索引](docs/README.md) · [架构](docs/architecture.md) · [任务模型与 FFI](docs/task-schema.md)
- [下载验证状态](docs/download-verification.md) · [Android / macOS 定向运行报告](docs/android-macos-runtime-review-20261128.md)
- [跨平台测试用例](docs/protocol-e2e-test-cases.md) · [可复用测试资源](docs/protocol-test-resources.md)
- [路线图](docs/roadmap.md) · [版本说明目录](docs/releases/) · [GitHub Releases](https://github.com/lonnnnnng/fluxdown/releases)

README 介绍当前产品及使用方式；版本变更记录统一维护在 `docs/releases/` 和 GitHub Release 页面。

## 许可证

FluxDown 自有代码采用 [MIT License](LICENSE)。第三方组件各自遵循原许可证；移动端 Torrent 组件包含 GPL 许可代码，分发时需履行相应义务。详情见[第三方许可证清单](docs/third-party-licenses.md)。
