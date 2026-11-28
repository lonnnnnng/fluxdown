# 主线可靠性修复验收

日期：2026-11-28。源码基线：`main@a3a071f`，版本保持 `1.0.28`。本报告随可靠性修复一并提交；未推送、发布、安装手机或操作用户队列。此报告记录后续审查的修复，不替换此前真机报告。

## P1 文件与协议完整性

| 问题 | 实现与边界 | 验证 |
| --- | --- | --- |
| 无归属同名文件被覆盖、符号链接越界写入 | Rust 拒绝无归属目标，重下也不能接管；按打开句柄检查普通文件/硬链接/重解析点，Unix 使用 O_NOFOLLOW。HLS 缓存也纳入归属保护。Dart HTTP/FTP/SFTP/HLS 使用归属锁及独立暂存后发布，控制器不再提前删除旧文件 | CLI 哨兵 KEEP 保持不变，链接外目标保持不变；单元测试覆盖重下、缓存目录与跨任务冲突 |
| FTP/FTPS/SFTP 不可信续传 | Rust 检查来源摘要、修改时间、总量、可信前缀 SHA-256；不匹配或无可信记录从零下载。Dart FTP/SFTP 回退从零写暂存文件，成功后发布 | FTP 实际控制/数据连接：旧 OL 最终成为 NEW!，未发送 REST；来源变更和本地篡改回归；本地 SFTP 实传/主机指纹回归 |
| Dart HTTP 416/206 完整性 | If-Range、来源/最终地址摘要、前缀 SHA、206 起止/总量/正文长度校验；416 重新取完整响应；受信前缀之后的多余尾部不保留；检查点不写明文凭据 | 无归属/链接、可信断点尾部、416 同长度、错误 206、停滞暂停五组回归；Rust 主机 FFI 下载/重启/续传回归 |
| 加密 HLS MAP | Rust 使用 MAP 声明时的密钥，要求显式 IV；后续 KEY 切换不会改变初始化段密钥。Dart 回退不支持时明确失败 | 真实 FFmpeg 生成 fMP4，AES-128 加密 init/media 后下载；成品逐字节等于解密原始数据且 ffprobe 成功；密钥时序回归 |

HTTP/FTP/SFTP 的实体标识仍依赖服务器如实提供 ETag/修改时间；这些校验不等于对未知资源提供数字签名。首次升级碰到无归属旧文件会提示冲突，应改名或另选目录，不能自动猜测归属。

## P2 状态、取消与交付

| 项目 | 本轮处理 | 验证边界 |
| --- | --- | --- |
| HLS 范围与内存 | 206 核对 start/end，HLS 允许未知 total；200 忽略 Range 流式跳过前缀，目标区间之外不常驻内存。Rust/Dart 单分片 32 MiB；Rust 多任务共享 128 MiB 载荷预算，密文/解密副本计入预留；metadata 8 MiB，key 16 B | 错误等长范围拒绝且不发布，200 回退范围正确；预算不是整个进程的 RSS 上限 |
| 停滞暂停 | FTP 各控制/数据阶段可取消且有超时；SFTP 解析/连接先异步处理，取消关闭 socket 唤醒阻塞 SSH；Dart HTTP AbortableRequest，FTP/SFTP ConnectionGuard；最终哈希可取消 | 原 FTP 卡住夹具暂停后约 0.2 秒退出；Rust/Dart FTP/SFTP 停滞握手及 HTTP 停滞回归 |
| 队列仲裁 | revision 单调递增；终态基于锁内最新版本提交；同毫秒和旧版本快照拒绝。暂停/继续与路径迁移原子检查写入 | 状态/进度/终态版本、快速暂停继续、并发槽位、重下等待和旧快照回归 |
| 重复 ID | enqueue 拒绝重复，批量重复 ID 整批拒绝；读取损坏重复队列不写回 | FFI 真实重复 add 明确报错，保留一个任务；批量事务文件不变 |
| 手机启动恢复 | 失败页说明原数据保留并提供重试，不持续显示加载动画 | Widget 在隔离目录写坏 JSON，验证报错/重试和原始字节不变 |
| 手机后台保护 | 手动继续、重试与队列共享 DownloadRunTracker；前台服务先启动，快速继续的后继 Future 也被追踪 | 重叠下载/服务通道及快速暂停继续测试；本轮没有测量 Android 真实后台存活 |
| 桌面列表 | 一个在途刷新，操作代次淘汰过时结果；隐藏窗口每五秒查询并保留通知，回前台立即刷新；离屏行跳过布局绘制 | TypeScript/Vite/ESLint 通过；未进行 GUI 点击验收 |
| Torrent 定位 | 完成时保存核心确认的相对产物路径；有 metadata 时用选择路径，检查 canonical 包含关系；不再递归按 basename 查找 | 两目录同名文件不会串任务，越界路径拒绝；旧任务无可靠路径时打开保存目录 |
| HLS 外置音轨 | 当前不实现多轨合并；检测到所选 variant 的外置音轨明确报错，不能显示成功却没有声音 | 外置音轨拒绝回归；完整音视频合并仍待实现 |
| 桌面更新 | 检查/连接/读取超时，弹框关闭可取消；只信任固定仓库资产，重取最新元数据，核 URL/名称/大小/SHA-256。独立临时目录，Unix 权限 0700，校验失败/取消清理 | 安装包哈希/长度拒绝、来源白名单、独立目录权限/清理测试；未真实升级或运行安装器 |
| FFI 回收 | 观察者失败后后台回收；Rust 终态最长五分钟后移除，TTL 弱引用不延长已释放报告寿命 | weak 引用生命周期回归；正常运行、轮询、forget 测试 |
| 发布保护 | release 仅稳定标签，mobile-release 仅预发布且拒绝改已有正式 Release；发布缺 Android 密钥失败并核 APK 证书。package 保留测试签名路径 | 25 项发布/资产策略检查通过；本轮未触发 GitHub Actions，不表示验证了远端 secrets 或其他端正式签名 |

## 性能与维护

移动端 `fluxdown_queue_upsert_many` 一次锁定、解析、写入整个变化集；按 ID 建索引。Flutter 缓存已保存载荷，只同步变化项，Rust 进度不再投回 Rust。旧动态库无批量符号时保留逐项兼容；iOS 链接配置显式保留两个 upsert 符号。串行 HTTP 最终 SHA 校验复用下载过程摘要。

同一台 macOS、Debug FFI 的隔离队列测量，不是手机性能结论：

| 任务数 | 审查时逐项同步 | 本轮批量修改并保存 |
| --- | ---: | ---: |
| 50 | 0.381 s | 0.0149 s |
| 200 | 2.441 s | 0.0427 s |
| 500 | 10.990 s | 0.0861 s |

前者使用审查脚本的逐项调用，后者实际修改状态并提交整批；两者不是严谨基准测试，主要用于确认逐任务重写整份 JSON 的路径已经移除。

工具链固定 Rust 1.99.0、NDK 28.2.13676358、cargo-ndk 4.1.2、Flutter 3.41.9。新增 `safe_output.rs`、`hls_integrity.rs`、`safe_download_output.dart`、`connection_guard.dart`、`download_run_tracker.dart` 分离安全/生命周期逻辑。

大队列的完整虚拟列表、后端差量查询以及剩余巨型入口的进一步拆分仍属于后续优化；本轮只完成离屏绘制优化、查询合并/降频、批量持久化和上述职责拆分。没有把这些写成全面完成。

## 最终验证

- Rust 工作区：242 项通过，8 项依赖外部环境的桌面测试跳过；另新增的外置音轨拒绝测试通过。
- Flutter：148 项全部通过，加载本轮 host FFI 并启用本地 SFTP/HLS 夹具，没有环境跳过项。
- `flutter analyze`、TypeScript/Vite、ESLint、Rust 格式、发布策略检查通过；macOS desktop/CLI/FFI 编译通过。
- `scripts/verify-integrity-regressions.py` 用真实 CLI/FFI 完成同名/链接保护、FTP 换版、加密 fMP4、错误范围、重复 ID、旧快照及批量性能验证。
- 真实加密 fMP4：1955 字节，SHA-256 `808e81ee38d7dff2f2dbc64fe044e2ffa68c02a1f991f4a3cf52264537934b4c`，ffprobe 成功；Flutter HLS 收尾输出 57699 字节、3.046444 秒，ffprobe 成功。
- Android arm64 Rust Release 库和最终 Debug APK 构建通过，APK 中 10 个原生库 ELF/ZIP 16 KB 对齐全部通过。APK SHA-256：`4b550581f80a61dfe39cda291ab3a71f3f110e18bfaf29978d8a868d25dec0d3`；Rust `.so`：`64b2f0bcc9b5f49279a43d1645908218afee9bcfef8bd853357c1c69406dd11b`。

原始日志与 JSON 保存在本地 `output/verification/reliability-20261128/`。所有下载夹具使用临时目录/本次专用目录，验证后停止本次 HTTP/SFTP 服务。复跑核心真实验证：

```sh
cargo build --locked -p fluxdown-cli -p fluxdown-ffi
python3 scripts/verify-integrity-regressions.py
```

本轮不代表 Android Release 真机全协议、iPhone、Windows/Linux 或 macOS GUI 完整验收。外置音轨仍是显式不支持；Dart FTP/SFTP 回退在暂停/失败后会完整重下，Rust 可信续传不受此限制。旧 Torrent 无可靠产物路径时打开保存目录，不猜测其他文件。
