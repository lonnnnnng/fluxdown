# FluxDown 主线共享 Rust 修复回迁

日期：2026-11-28。基线：`main` / `446d759efdf04921b6d6ecb1de9985330652efac`。
本轮保持版本 `1.0.28-alpha.1`，仅提交和推送源码，不打标签或发布。

## 仓库边界

- Kotlin 重写版在独立的 [KDown](https://github.com/lonnnnnng/KDown) 仓库维护。本轮核对其 `main` 为 `fd6d352`，本地与远端跟踪分支一致、工作区干净。
- 原 FluxDown 已切回 `main`，删除本地 `android-kotlin-migration` 分支；远端分支和历史 Release 保留。
- 旧分支历史、未提交改动和未跟踪源码已保存在本地 Git stash 和仓库外 `../fluxdown-migration-backup-20261128/workspace.bundle`；bundle 验证通过。旧 `apps/android` 构建残留移至同一备份目录。
- 保留 `apps/mobile` Flutter Android/iOS 工程、通用构建缓存和 `artifacts/` 历史下载证据。KDown 的源码、名称、签名和资源不混入主线。

## 筛选与实现

从 Kotlin 阶段 `c5dd734`、`d928a02`、`dd7262e`、`bc74d17`、`b1df01b` 的共享改动中按文件和功能提取，并拆出未提交的 HLS 全管线取消及暂停进度保护。没有整分支合并。

| 范围 | 回迁行为与补强 | 实现 |
| --- | --- | --- |
| HTTP | 并行 Range 416 回退单连接；旧断点 416 在长度可证实时完成，否则无 Range 重试；HEAD 从 Content-Length 取长度；成功响应前保留旧文件；连接瞬断可重试 | `downloader.rs` |
| HLS 缓存 | 来源/正文摘要防串源，分片长度和 SHA-256 验证；临时文件提交；缓存清单原子替换、按秒批量提交；空播放列表报错 | `downloader.rs`、`store.rs` |
| HLS 内存与取消 | 并发仅保留当前分片，64 KiB 缓冲顺序合并；playlist/key/转封装均可取消；FFmpeg 随 future 取消终止；完成产物前不删除缓存 | `downloader.rs` |
| Torrent/Magnet | HTTP 种子先取 bytes；metadata 90 秒期限覆盖种子请求与 session 加入；选中文件总量和进度从真实 metadata 计算；初始化不冒充下载或触发无活动超时；原始 info 字典计算 info-hash | `downloader.rs`、`torrent_details.rs` |
| 节点发现 | announce 成功后的 Tracker 刷新设为 30 秒；90 秒无有效字节活动或 10 分钟无选中文件进度时报告停滞；不把已连接但无数据算作进展 | `downloader.rs`、`torrent_details.rs` |
| 队列 | 有活动任务时持续扫描新任务；系统任务执行锁防重复传输；队列锁内原子领取及容量核验；瞬态重试遇容量占满时等待；收尾保留用户暂停/继续/删除；持锁任务不被过期恢复误伤 | `runner.rs`、`store.rs` |
| 断点与重下 | Torrent/HLS 暂停不从预分配或临时产物长度反推已下载量；显式重新下载由引擎统一清理产物及 HLS 缓存；自动重试保留断点 | `runner.rs`、`downloader.rs` |

Tracker 失败后的退避由 librqbit 管理，不能将 30 秒刷新描述成所有 Tracker 失败均每 30 秒重试。HLS 当前仍为 VOD；单个超大分片的内存占用没有改为流式解密。

## 未合入内容

- Kotlin UI、JNI crate、包名、签名、发布工作流、KDown 品牌资源。
- HLS 多音轨选择、额外音轨输出和分片进度字段。
- Rust 私钥凭据 FFI、新错误码契约及其端侧本地化。

这些后两类属于新增能力或需端侧字段适配的契约演进，不是本轮稳定性回迁的前置条件。Rust schema、C ABI、Flutter 和桌面任务模型保持现有格式，避免新增字段被旧端回写丢弃。

## 验证

环境：macOS arm64，Rust 1.99.0，Flutter 3.50.0 / Dart 3.14.0。

| 命令或检查 | 结果 | 证据边界 |
| --- | --- | --- |
| `cargo test --workspace --locked` | 215 通过，8 跳过，0 失败：core 125、CLI 41、desktop 38、FFI 11 | 8 项为原本依赖外部 SFTP/FTPS/SMB/P2P 环境的桌面用例；不等同全部 GUI 验收 |
| `npm --workspace apps/desktop run build` | 通过 | TypeScript 与 Vite 构建，没有启动 GUI |
| `cargo build -p fluxdown-ffi -p fluxdown-cli --locked` | 通过 | 本机 Debug 动态库与 CLI，不是 Release 制品 |
| `flutter test --dart-define=FLUXDOWN_FFI_TEST_LIBRARY=<本轮 dylib 绝对路径>` | 118 通过 | 包含真实 native FFI 调用，未安装到手机 |
| `flutter test --no-pub --dart-define=FLUXDOWN_FFI_TEST_LIBRARY=<本轮 dylib 绝对路径> test/core_ffi_test.dart` | 25 通过 | 复核最终媒体修复后的 FFI 行为 |
| `FLUXDOWN_BIN=target/debug/fluxdown npm run verify:macos-cli-http-hls` | 通过 | HTTP Range、队列、HLS、BYTERANGE 真实落盘及 SHA-256 |
| `FLUXDOWN_BIN=target/debug/fluxdown npm run verify:macos-cli-p2p` | 两轮通过 | 本机 Tracker + Transmission，Torrent/Magnet 单文件及多文件选择；校验选中文件 SHA-256，确认未选文件未写入有效内容 |
| `git diff --check` | 通过 | 没有引入 Cargo.lock、任务模型、Flutter 或桌面 UI 改动 |

新增回归覆盖：同任务双执行器竞争、跨调度器容量认领、暂停后立即继续、删除与收尾、自动重试容量等待/用户取消、持执行锁的旧时间戳任务、HTTP 416 无 Content-Range、HLS 慢播放列表/密钥取消、等长缓存内容损坏。

首次联合测试抓到跨 CLI 删除任务后旧协程报告仍为 running，已由原子收尾修复，最终 CLI 全部通过。Flutter 运行时自动更新的锁文件和 analysis_options 已恢复，不将 SDK 引发的依赖变更混入回迁；Flutter 结果对应本机 SDK 解析后的测试依赖，不是旧 SDK 锁定环境验收。

本轮日志保存在本地 `../fluxdown-migration-backup-20261128/`，包含 `workspace-final-tests.log`、`desktop-web-build.log`、`flutter-tests.log`、`flutter-ffi-final.log`、`http-hls-runtime.log`、`p2p-runtime-final.log`。

## 下一步

2026-11-28 后续进展：下列 Flutter 三项已修复，并完成 macOS GUI 与红米定向回归，见 [Flutter 主线报告](flutter-mainline-verification-20261128.md)。本页保留共享 Rust 回迁当时的范围和证据。

1. Flutter Rust SFTP 的 known_hosts 透传及错误指纹拒绝验证。
2. 无 metadata 的旧 Torrent/Magnet 队列迁移和重启持久化回归。
3. Rust HLS 与移动原生 TS→MP4 转封装衔接。
4. macOS GUI 与 Flutter Android 的定向真运行验收。Windows/Linux/iPhone 和正式签名按已有决定后置。

本轮本地 fixture 下载不代表公网任意种子完成、Android 16 KB 兼容、后台长时运行或其他平台全部验证通过。
