# 1.0.32 发布与产物回验

日期：2026-11-29（北京时间）。本报告区分发布前功能验证、CI 构建与最终公开附件验证。

## 源码与发布过程

- 功能与版本提交：`9522548793ac323e686a1ecf33f1ce9ad0b1f07f`。
- 发布源码：`86efb8a0813bd93c1dedcd8f2d1245419a61701d`，标签 `v1.0.32`。
- 首次构建 [46240563674](https://github.com/lonnnnnng/fluxdown/actions/runs/46240563674) 的 Windows FFI 测试有 4 项失败。测试手工拼接 JSON，Windows 临时路径反斜杠未转义，导致请求解析失败；未进入队列存储逻辑。已改为 `serde_json::json!` 编码，并补充响应成功断言以暴露原始错误。
- 修复后本机 FFI 17 项通过；额外使用含反斜杠的临时目录，12 项队列相关测试通过。经用户明确授权，将未发布标签更新到修复提交，启动 [46241873907](https://github.com/lonnnnnng/fluxdown/actions/runs/46241873907)。同标签并发规则取消了旧构建。
- 普通推送及标签推送不触发打包；以上两次均为明确授权后的手动正式发布。

## 发布前验证

Rust 工作区 287 项通过，9 项按条件忽略（8 项外部环境、1 项单独执行的性能测量）。Flutter 181 项通过、2 项缺夹具跳过，静态分析无问题；桌面 Node 5 项及 TypeScript/Vite 构建通过。发布配置、资产策略及 FFI 导出回归共 27 项通过。

红米 Note 8 Pro 独立验证包覆盖双 HTTP 共享限速、文件一致性、备份与删除记录、清理预览、HLS 外置音轨合并、基本 UI 与冷/热启动文本分享。Mac CLI 本地 Torrent/Magnet 选择下载及文件摘要通过。原始证据、性能测量和使用限制见 [产品优化与功能验收](product-improvements-20261129.md)。

最终 Android 包已核对 27 个 Rust FFI 导出、arm64-v8a、正式签名和所有原生库 16 KB 对齐；iOS 模拟器及未签名真机应用也通过构建与同一套 27 个导出检查。

## 最终产物状态

第二次构建 `46241873907` attempt 1 的 10 个必要作业全部成功，Android 专用预发布作业按正式模式跳过。[v1.0.32](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.32) 已发布为非草稿、非预发布的 latest。

10 个公开附件全部回下载，与内部 provenance 清单及 GitHub API digest 的名称、大小、SHA-256 一致；同时核对源码提交、构建编号和 attempt。公开 APK/DMG 与下述 CI 验证文件逐字节相同，公开 macOS CLI 解压后也与本机实测二进制一致。Release 页面只有下载表格，没有文件校验表格；加 GitHub 自动源码包共 12 项。见 [产物回验结果](artifacts/runtime-1.0.32/published-assets.json)。

- 第二次构建的 Windows、Linux、macOS Release CLI 已在各自 runner 实际运行 `detect/add/pause/resume/run/list/download`，版本均为 `1.0.32`，各完成 8 次 Range 请求。下载 262,144 B，SHA-256 均为 `31a1f9dea0169551092d05e8bf4a446228c8c3eb4c9b713c66adcb7fd53c89be`。报告已回下载到本地 `artifacts/release-1.0.32/cli-smoke-*/report.json`。
- 同次构建 macOS DMG 已回下载并通过镜像 CRC 与 `.app` 严格资源签名校验。应用为 arm64、版本 `1.0.32`，签名为 ad-hoc；DMG 保留指向 `/Applications` 的安装入口，只读挂载已卸载。
- CI Android APK 回下载为 52,097,783 B，包名 `dev.fluxdown.mobile`、版本 `1.0.32 (2034)`、仅 arm64-v8a。证书 SHA-256 `4945a55f7683a1f8876a746f9942be9dd44afbfbe0defd6165acbfee53c96079` 与上一版一致；10 个原生库 ELF/ZIP 16 KB 对齐、27 个 FFI 导出均通过。APK SHA-256 `94f9d91c28547bfaba7aa22fe79fb5e6e0602d22d72ee1470b68e272d0d9a5cb`，与最终公开附件一致。
- CI 生成的 macOS CLI 已在本机用独立队列复跑同一下载流程通过，结果见本地 `artifacts/release-1.0.32/local-cli-smoke.json`。

## 验证边界

本次发布操作未覆盖安装手机正式应用，不把之前独立 Debug 包的功能验证表述为本次正式 APK 真机验收。Windows/Linux GUI、iPhone、16 KB 内核设备、完整通知与进程回收、复杂文件关联、长期混合协议吞吐和内存仍待补验。iOS 外置音轨合并尚未实现；macOS ad-hoc 签名不等于 Apple 公证。
