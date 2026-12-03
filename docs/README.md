# FluxDown 文档索引

本目录记录 FluxDown 当前版本的产品、业务、技术、交付和运维安全信息。文档基于当前代码库编写，描述已经落地的能力、已知限制和下一步建设方向。

## 文档目录

- [1.0.33 发行说明](releases/1.0.33.md)：任务编辑与预约、持久收件箱、HLS 完整下载与窗口快照、磁盘预检和队列性能优化。

- [2026-12-03 HLS、队列与导入回归](reliability-20261203.md)：开发版五项修复、移动与大队列性能、磁盘预检、CLI 窗口快照与红米验收边界。

- [2026-12-01 可靠性与产品优化](improvements-20261201.md)：七项优先修复、异步队列/metadata 取消、搜索与多文件分享，以及 POCO 定向验证和剩余清单。
- [2026-12-02 可靠性、恢复性能与导入收件箱](improvements-20261202.md)：CLI 路径绑定、混合备份事务、预约唤醒、持久导入收件箱和 watch NDJSON 的实现及验证边界。
- [1.0.32 发行说明](releases/1.0.32.md)：大队列性能、批量操作、总限速、多音轨 HLS、备份及存储管理。
- [1.0.32 发布与产物回验](runtime-release-1.0.32.md)：Windows 测试路径修复、跨平台构建、10 个公开附件与 Android/DMG/CLI 核验。

- [2026-11-29 产品优化与功能验收](product-improvements-20261129.md)：O1–O9、F1–F8实施状态，批量/增量/总限速/多音轨/维护功能、红米与Mac定向验证及未验收边界。

- [1.0.30 后续可靠性修复](reliability-hardening-1.0.30-20261129.md)：路径/续传/异常恢复、桌面设置与更新、TS 媒体保护的修复清单，已纳入 1.0.31 发行范围。
- [1.0.31 两端运行报告](runtime-release-1.0.31.md)：Android 真机与 macOS Release GUI 的本次定向验收及产物回验记录。

- [需求文档](requirements.md)：产品目标、平台范围、用户流程、验收标准和非目标。
- [业务文档](business.md)：产品定位、用户场景、价值主张、发布渠道、合规与运营边界。
- [技术架构](architecture.md)：仓库结构、核心模块、队列模型、协议调度、端侧边界和关键依赖。
- [协议支持矩阵](protocols.md)：HTTP、FTP、BitTorrent、Magnet、ed2k、m3u8/HLS、SFTP、SMB 等协议在桌面端和移动端的支持状态。
- [下载验证状态](download-verification.md)：区分构建/产物校验和真实下载端到端验证，记录各端与各协议当前验证边界。
- [2026-09-08 修复验证与文档差异](bugfix-verification-20260908.md)：iOS 构建、移动 FFI、桌面 Torrent 分文件进度的修复与本地验证，区分源码能力、发布产物和未验证项。
- [任务模型与 FFI](task-schema.md)：Rust 任务格式、FFI 请求/返回值和 Flutter 独立队列的实际边界。
- [Apple 目标验收清单](apple-verification.md)：聚焦 macOS 桌面、macOS CLI 和 iOS 当前目标的通过项、待执行项和推荐命令。
- [协议端到端测试用例](protocol-e2e-test-cases.md)：跨平台复用的 10 MB 以下协议下载测试矩阵。
- [Android 真机协议测试报告](android-real-device-protocol-report.md)：Android 真机协议下载实测结果和未覆盖项。
- [Windows CLI 12 协议真实下载验证报告](protocol-e2e-windows-report-20260630.md)：Windows 开发机上 12 种协议的真实用例、落盘 hash 和验证结论。
- [Windows 原生 Tauri GUI 12 协议真实下载验证报告](protocol-e2e-windows-desktop-gui-report-20260630.md)：Windows 原生桌面窗口前台操作的 12 协议验证、设置页验证和截图证据。
- [macOS 原生桌面端 12 协议验证报告](macos-desktop-protocol-e2e-report-20260805.md)：macOS 原生 Tauri 前台窗口下 11 类真实下载和 ed2k 系统移交证据。
- [macOS `1.0.26` GUI 回归结果（历史证据）](artifacts/macos-desktop-gui-protocol-e2e-20260927.json)：`.app` 前台协议回归及 SHA-256 结果。
- [跨平台协议测试资源清单](protocol-test-resources.md)：保留公网小资源、动态实验室地址、复跑方式和跨端复用边界。
- [构建与发布](build-release.md)：本地构建命令、CI 作业、发布产物、签名配置和版本发布流程。
- [1.0.30 发行说明](releases/1.0.30.md)：队列读取、低内存 HLS 转封装、目录授权、输出安全与异常恢复。
- [1.0.30 两端运行验收](runtime-release-1.0.30.md)：Android 隔离测试包、真实大媒体及 macOS Release GUI 下载证据。
- [1.0.29 历史验收](runtime-release-1.0.29.md)：上一正式版的设备回归与 CI 资产回验。
- [1.0.28 发行说明](releases/1.0.28.md)：下载可靠性、16 KB 对齐、FlClash 风格界面、主题切换及验证边界。
- [Android / macOS 定向运行验收](android-macos-runtime-review-20261128.md)：主线修复后的真实下载、暂停恢复、迁移和 P2P 选择证据。
- [后续可靠性修复验收](reliability-fixes-20261128.md)：文件归属、协议完整性、取消与版本仲裁、批量同步、更新/发布门禁的本地验证与剩余边界。
- [桌面大队列优化](desktop-queue-optimization-20261129.md)：差量快照、动态行高虚拟列表、交互回归与性能测量边界。
- [1.0.29 后续审查修复](reliability-followup-20261129.md)：SMB、HLS 收尾/缓存、跨引擎输出锁、目录授权和错误恢复，纳入 1.0.30。
- [队列与媒体优化](queue-media-optimization-20261129.md)：解析缓存、样本外排、内存基准与行为回归，纳入 1.0.30。
- [1.0.27 发行说明](releases/1.0.27.md)：移动端输入校验、启动恢复、iOS Simulator UI smoke 和 Torrent/Magnet 详情指标修复。
- [1.0.28-alpha.1 移动端 Alpha 发行说明](releases/1.0.28-alpha.1.md)：将 Torrent/Magnet metadata 获取和文件选择迁移到 Rust FFI，仅发布 Android arm64-v8a。
- [1.0.20 发行说明](releases/1.0.20.md)：修复 iOS simulator 的 libtorrent 静态库、Swift 编译和 CocoaPods 编码问题。
- [1.0.21 发行说明](releases/1.0.21.md)：修复 CI 尚未生成 Flutter iOS 插件 symlink 时的 simulator slice 准备问题。
- [1.0.22 发行说明](releases/1.0.22.md)：同时补齐并校验 iOS device 与 simulator 静态库，修复 unsigned device 构建失败。
- [1.0.26 发行说明](releases/1.0.26.md)：补强 Android Release 协议验收取证、Torrent/Magnet 校验和 macOS GUI 回归记录。
- [1.0.24 发行说明](releases/1.0.24.md)：修复 iOS 发布流水线识别 `libtorrent_flutter` Git checkout 的问题。
- [1.0.19 发行说明](releases/1.0.19.md)：移动端版本检查、更新弹框、Torrent/Magnet 跨端同步与 libtorrent 升级。
- [1.0.17 发行说明](releases/1.0.17.md)：Windows 桌面控制台修复、PE 子系统发布门禁及验证边界。
- [1.0.16 发行说明](releases/1.0.16.md)：精简公开资产策略、FFI/桌面修复及签名边界。
- [包体优化记录](release-size-optimization.md)：R8、Rust/Flutter 裁剪、CLI 压缩包、实际大小对比和验证边界。
- [第三方许可证清单](third-party-licenses.md)：项目自有许可证、主要直接依赖和移动端 GPL 风险边界。
- [运维与安全](operations-security.md)：本地数据、凭据处理、第三方后端、许可证、隐私假设和排障入口。
- [路线图](roadmap.md)：已有功能与各端差异、当前版本验证缺口，以及近期/中期/长期任务和验收标准。
- [P2 阶段完成记录](p2-completion-20260927.md)：P2-01 至 P2-05 的实现边界、证据和未承诺能力。
- [P1 推进记录](p1-progress-20260927.md)：第二、第三优先级的当前验收结果、代码缺口和后续任务清单。

## 当前产品面

FluxDown 是一个跨平台下载器工作区：

- 桌面端：Windows、macOS、Linux，包含 CLI 和 Tauri + React GUI。
- 移动端：Android 和 iPhone，使用 Flutter App。
- 共享核心：Rust core crate 提供协议检测、任务模型、任务存储、队列运行器和桌面下载执行能力。
- 移动 FFI：协议识别和 Torrent/Magnet metadata 预览统一复用 Rust；native metadata 不可用或失败时直接阻止新建 Torrent/Magnet 任务。native 库可用时 HTTP/HTTPS/WebDAV(S)/HLS 和完成 metadata 选择的 Torrent/Magnet 优先由 Rust 队列执行，SFTP 私钥和 ed2k 仍由 Dart/移动原生适配器执行。

当前源码版本为 `1.0.33`，覆盖桌面 GUI、三平台 CLI 与 Flutter Android arm64-v8a；iOS 继续保留构建验证，Kotlin 重写版由独立 KDown 仓库维护。标准公开 Assets 为 10 个附件，加 GitHub 源码包共 12 项；内部调试、商店和 iOS 验证产物保留在 Actions Artifacts。发布流水线支持手动选择 `run_mode=package`、`run_mode=release` 或 `run_mode=mobile-release`，普通代码推送和 `v*` 标签推送都不会自动执行。各次构建与运行证据见 [下载验证状态](download-verification.md)。

## 当前版本重点

- GitHub 默认 README 已切换为中文，英文入口保留为 `README.en.md`。
- 桌面端已重构为紧凑的传输控制台：下载列表和设置保持两页结构，统一使用状态侧栏、指标栏、任务表格和 Lucide 图标；任务行支持点击开始/暂停，右键、长按和三点菜单打开操作面板。
- README 引用 2026-11-28 的 macOS、Android 主线界面截图；截图用于展示界面，不替代真实协议下载验收。版本变更只放独立发行说明和 Release 页面。
- Android 队列页显示任务状态、开始/结束时间、总耗时、已下载/总大小、实时速度和平均速度。
- 新建任务支持下载链接输入、自动识别、自动命名、另存文件名和保存位置选择；移动端扫码与剪切板入口已接回弹框标题栏。
- 桌面/CLI 与移动端均有可选 SHA-256 文件校验；桌面还提供 ETA、每任务限速、HLS 清晰度选择、分片缓存恢复和 TS 直出，后者不能视为已在移动 UI 同步。
- 桌面 `1.0.12`/`1.0.14` 已加入更新检查/安装包下载、窗口尺寸恢复、托盘/关窗驻留、单实例、通知和可选剪贴板监听。
- 设置页提供下载保存位置、并发下载数、下载线程数、自动重试数和最大下载网速；移动端增加深色/浅色/跟随系统主题，顶部标题固定。
- 下载执行逻辑接入并发排队、线程数、失败重试和可选限速配置。
- Torrent/Magnet 在获取 metadata 后使用真实文件名；移动端支持多文件选择和文件夹详情，桌面 CLI/Tauri command 支持按文件编号选择。桌面详情已有 tracker/peer/会话速率；运行时分文件进度 UI 与轮询竞态修复纳入 `1.0.16`。
- CLI JSON 输出、命令错误、桌面属性页和任务错误展示会脱敏 URL 用户名和密码；桌面/CLI 可用系统凭据库引用避免新任务把密码写入队列，Android/iOS 设置页也可通过 Keystore/Keychain 保存并选择凭据引用。移动端密码引用通过 Rust FFI 或 Dart 运行时临时使用，旧 URL 凭据仍保留用于下载和复制。
- CLI 和桌面端会把另存文件名规范化为单文件名，避免异常文件名写出保存目录。
- 桌面队列默认使用平台原生数据目录，macOS 会从旧版 `~/.local/share/fluxdown/queue.json` 兼容迁移到 `~/Library/Application Support/FluxDown/queue.json`。
- Android 真机已补充本地协议资源和媒体级 HLS/torrent/magnet 前台 App 验证报告。
- Windows CLI 和原生 Tauri GUI 均已补充当前支持的 12 种协议真实用例验证，HTTP/HTTPS/WebDAV/WebDAVS/FTP/FTPS/m3u8/SFTP/SMB/Torrent/Magnet 均完成真实落盘和 SHA-256 校验，ed2k 完成系统移交通路验证；GUI 验证还覆盖了设置页各菜单切换、设置项编辑、后端自检和截图证据。
- macOS CLI 已补充本地 HTTP/HLS/FTP/FTPS/SFTP/SMB/Torrent/Magnet、公网 WebDAVS/FTP/SFTP、本地自签 HTTPS/WebDAVS/FTPS 真实下载验证，也覆盖限速、重试、暂停继续和并发排队；macOS 原生 GUI 于 2026-08-05 通过真实前台窗口覆盖 12 类任务，其中 HTTP、HTTPS、WebDAV(S) transport、FTP(S)、SFTP、SMB、HLS、Torrent、Magnet 均完成落盘和 SHA-256 校验，ed2k 完成系统移交。
- iOS 已补充 Flutter 静态验证、simulator/unsigned device 构建产物、URL scheme 配置验证，以及 iOS simulator App 内 HTTP、fMP4 HLS、BYTERANGE HLS、TS HLS 下载 smoke；`verify:ios:ui` 还覆盖任务页/设置页切换和存储统计检查。签名 IPA 和 iPhone 真机能力仍待证书、profile 与设备窗口补验。
- 2026-09-08 本地验证通过 Flutter 50 项测试（含真实 host FFI）、iOS simulator/unsigned app 构建及 FFI 导出检查、桌面前端构建与 10 项隔离 UI 回归。这轮没有替代历史 Android/iOS/原生桌面协议 E2E。
- `1.0.17` 的 Windows/macOS/Linux Release CLI 均已跑通 HTTP/Range 下载、队列暂停/恢复和大小/SHA-256 smoke；Linux GUI 已构建，但仍未在 Linux 桌面环境完成真实下载验证。当前版本与历史全协议运行证据分开记录，见 [路线图](roadmap.md) 和 [下载验证状态](download-verification.md)。
- 仓库根目录已补齐 MIT `LICENSE`，第三方依赖和移动端 GPL 风险见 [第三方许可证清单](third-party-licenses.md)。

## 维护原则

- 功能文档以代码事实为准，新增协议或修改实现后同步更新 [协议支持矩阵](protocols.md)。
- 下载验证结论变化后同步更新 [下载验证状态](download-verification.md)。
- 构建脚本或 CI 作业变化后同步更新 [构建与发布](build-release.md)。
- 涉及凭据、签名、第三方原生库或许可证变化时同步更新 [运维与安全](operations-security.md) 和 [第三方许可证清单](third-party-licenses.md)。
