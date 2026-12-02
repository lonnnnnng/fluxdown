# 技术架构

## 总览

FluxDown 是一个多语言 monorepo：

- Rust workspace：共享下载核心、任务队列、CLI 和 C ABI 桥接库。
- Tauri + React：桌面 GUI，调用 Rust core 暴露的 Tauri commands。
- Flutter：Android/iOS App，协议识别优先经 FFI 调用 Rust；本地队列与下载调度仍使用 Dart 和移动原生适配器。
- Node scripts：构建、验证、打包、Release staging 和 manifest 生成。
- GitHub Actions：多平台 CI 构建和 GitHub Release 发布。

```mermaid
flowchart TD
    UserCLI["用户 / 脚本"] --> CLI["fluxdown CLI"]
    UserDesktop["桌面 GUI 用户"] --> Desktop["Tauri + React"]
    UserMobile["移动 App 用户"] --> Mobile["Flutter App"]

    CLI --> Core["fluxdown-core"]
    Desktop --> TauriCommands["Tauri commands"]
    TauriCommands --> Core

    Core --> Protocol["协议检测与支持状态"]
    Core --> Store["桌面 JSON 队列"]
    Core --> Runner["QueueRunner"]
    Runner --> Engine["DownloadEngine"]
    Engine --> DesktopBackends["HTTP / FTP / SFTP / SMB / Torrent / HLS  / ed2k handoff"]

    Mobile --> MobileStore["移动 JSON 队列"]
    Mobile --> Detection["协议识别：FFI 优先 / Dart 回退"]
    Detection --> FFI["fluxdown-ffi C ABI"]
    FFI --> Protocol
    Mobile --> MobileRunner["MobileDownloadRunner"]
    MobileRunner --> MobileBackends["HTTP / FTP / SFTP / SMB / libtorrent / HLS  / ed2k handoff"]

    Scripts["Node 构建脚本"] --> Artifacts["Release artifacts"]
    CI["GitHub Actions"] --> Artifacts
```

## 仓库结构

| 路径 | 作用 |
| --- | --- |
| `crates/fluxdown-core` | Rust 核心库：协议检测、支持状态、任务模型、任务存储、队列运行器、桌面下载引擎。 |
| `crates/fluxdown-cli` | CLI 入口，基于 `clap` 暴露检测、诊断、下载和队列命令。 |
| `crates/fluxdown-ffi` | ABI 1：协议识别/支持、原生队列 add/list/run、运行时凭据参数和 UTF-8 结果释放；移动产品已接入混合 Rust 队列。 |
| `apps/desktop` | Tauri + React 桌面 GUI。前端在 `src`，Rust Tauri 入口在 `src-tauri`。 |
| `apps/mobile` | Flutter Android/iOS App。下载调度和协议适配在 `lib/src`。 |
| `scripts` | 本地构建、Docker 交叉构建、产物校验、发布 staging 和 manifest 脚本。 |
| `.github/workflows/build.yml` | 仅手动触发的多端打包/发布流水线，普通 push/tag 不触发。 |
| `docs` | 产品、业务、技术、发布和运维文档。 |

## Rust core

### 协议检测

`crates/fluxdown-core/src/protocol.rs` 定义：

- `Protocol`：`http`、`https`、`webdav`、`webdavs`、`ftp`、`ftps`、`torrent`、`magnet`、`ed2k`、`m3u8`、`sftp`、`smb`、`unknown`。
- `Backend`：`built-in`、`system-handoff`、`aria2`、`amule`、`smb-client`、`planned`。
- `SupportStatus` 和 `RuntimeSupportStatus`：区分“协议理论支持”和“当前机器是否可执行”。
- `DoctorReport`：汇总后端和协议运行状态。

大部分协议当前映射到 `BuiltIn` 后端。ed2k 在桌面端优先检查 aMule `ed2k` CLI，缺失时退回系统 URL handler。

### 任务模型

`crates/fluxdown-core/src/task.rs` 定义 `DownloadTask`：

- 身份：`id`。
- 来源：`source`、`protocol`、`support`。
- 状态：桌面 Rust core 使用 `queued`、`running`、`finished`、`failed`、`paused`；移动端额外使用 `handedOff` 表示 ed2k 已交给外部兼容 App，不能把外部 App 的传输结果当作 FluxDown 内建下载完成。
- 输出：`output_dir`、`file_name`。
- 一致性：`revision` 单调版本；`completed_output_path` 保存核心确认的相对产物路径。
- 校验：`expected_sha256`。
- 每任务选项：`torrent_file_indices`、`speed_limit_mbps`（历史字段名，界面单位 MB/s，实际按 1024² 字节/秒换算）、`hls_variant_index`、`hls_keep_transport_stream`。
- 进度：`total_bytes`、`downloaded_bytes`。
- 速率：`current_speed_bytes_per_second`；桌面 UI 根据剩余字节与速率计算 ETA。
- 错误：`error`。
- 时间：`created_at_ms`、`updated_at_ms`、`queued_at_ms`、`started_at_ms`、`finished_at_ms`。排队老化只计算本轮 `queued_at_ms`，暂停后继续和显式重下重新计时，旧记录回退更新时间。

这个模型被 CLI、桌面 GUI 和桌面队列运行器共享。移动端有独立 Dart `DownloadTask`，FFI 的 `FluxDownCoreTask` 是 Rust 任务的字段投影。native 可用时 Rust `rust-queue.json` 管理支持执行的任务，Flutter `queue.json` 保留 `handedOff`、无 metadata 的旧 Torrent/Magnet 等例外任务及删除 tombstone；旧双队列通过任务 ID、时间戳和迁移事务快照收敛。字段和边界见 [任务模型与 FFI](task-schema.md)。

### 队列存储

`crates/fluxdown-core/src/store.rs` 使用本地 JSON 文件保存桌面队列：

- macOS 默认路径：未设置 `XDG_DATA_HOME` 时使用 `~/Library/Application Support/FluxDown/queue.json`；如果新路径不存在且旧版 `~/.local/share/fluxdown/queue.json` 存在，会先读取旧队列并在下一次写入时迁移到新路径。
- Windows 默认路径：优先使用 `%APPDATA%/FluxDown/queue.json`，再退回用户目录下的 `AppData/Roaming/FluxDown/queue.json`。
- Linux / 其他 Unix 默认路径：`$XDG_DATA_HOME/fluxdown/queue.json`，未设置时使用 `~/.local/share/fluxdown/queue.json`，再退回当前目录。
- 写入方式：先写临时文件，再原子替换目标文件。
- 队列文件本身不能是符号链接/重解析链接，读写和执行锁统一拒绝，避免原子替换后产生两份队列；请使用实际文件路径。
- 读取每次核对实际 JSON 字节；完全一致时跨 `TaskStore` 实例复用已验证快照和 ID 索引，`get` 只复制命中任务。最多缓存 4 份队列、16 MiB 原始 JSON（不是总堆上限）；超过预算仍正常读取。外部等长同 mtime 修改、损坏、删除和旧路径回退不会被缓存隐藏；写操作仍在跨进程锁内读取最新字节。
- 新增重复 ID 或读取包含重复 ID 的队列时明确报错。快照 upsert 使用版本与时间双重检查，批量接口一次完成锁内读改写；暂停/继续和路径迁移也在同一锁内检查并变更。
- 进程内互斥与跨进程文件锁：`queue.json.lock` 保护完整的读改写，避免多个 CLI 的进度、新建、暂停和删除覆盖彼此；旁路锁文件长期保留，文件句柄关闭时释放系统锁，不随队列原子替换而失效。系统锁通过阻塞线程池获取。
- CLI 可通过 `--store /path/to/queue.json` 覆盖默认路径。

### 队列运行器

当前性能模块位于 `store/batch.rs`、`runner/progress.rs`、`queue_delta.rs`：删除批量幂等确认，进度按同进程同队列共享250ms窗口写入；异步worker关闭通道后自行收尾，不能abort已启动的阻塞落盘。FFI增量携带 changed/removed/order 和游标，Flutter只解码变化任务；过期游标reset。仍使用JSON整体原子持久化，尚未改为数据库或跨进程日志。

`bandwidth.rs`实现同进程队列共享字节预算，HTTP/HLS/FTP/SFTP/SMB/Torrent执行路径注入同一对象；任务独立上限同时约束。短时间片只消耗已有额度，动态调整不积累已取消预约。`vendor/librqbit`仅扩展预算hook；Flutter旧libtorrent回退采用保守session预算划分，详情见实施报告。

`crates/fluxdown-core/src/runner.rs` 提供：

- `run_task(id)`：执行单个任务。
- `run_queued(concurrency)`：按有界并发执行 `queued` 任务；本句柄有活动传输时每 250ms 扫描新任务，及时填补空槽。没有本地传输且槽位全被其他句柄占用时返回，由调用方后续调度。
- 调度扫描只投影 ID/状态，`runner/observer.rs` 让同进程同队列的所有活动任务共用一次 200 ms 状态读取，避免逐任务读取整库。有空槽时才读取完整的排队任务；扫描后已暂停/删除的任务跳过，领取锁继续核对并发和最新状态。
- `include_task_reports` 默认开启，保持 CLI/旧 FFI 的完整报告；桌面与 Flutter 队列关闭它，只保留统计，详情从持久化队列读取，避免持续执行时再积累一份全部完成任务。单任务报告不受此选项影响。
- 执行互斥：每个任务在队列目录旁持有独立系统文件锁，贯穿下载、暂停收尾和自动重试。领取任务时在队列写锁内核对状态、时间戳和并发容量，防止多调度器重复下载；暂停后立即继续需等旧执行释放锁。
- 终态回写：只更新仍在运行的记录；用户已暂停、重新排队或删除时保留最新操作。暂时无并发槽位不会消耗自动重试预算。
- 进度持久化节流：约 250ms 写一次队列。
- 进度输入使用只保留最新值的通道，避免慢盘造成无界积压；失败终态保留最后持久化字节，重试转换在锁内检查 Failed 状态。
- 暂停检测：通过队列状态变化触发 `CancelToken`，下载器返回 `Paused` 后保留部分文件。
- 跨进程删除：发现任务不再存在时取消下载，收尾不恢复任务，也不把已删除任务计作完成。
- 读写错误也触发传输取消，运行退出时回收观察者；终态提交短暂重试但不覆盖损坏 JSON。持续失败的本进程任务在存储恢复后立即检查执行锁并恢复暂停，不再等五分钟。续传的首次进度只作为速度基线。

### 下载引擎

`crates/fluxdown-core/src/downloader.rs` 是桌面下载执行层。核心职责：

- 根据 `DownloadRequest.protocol()` 分发到对应下载方法。
- 为支持的协议写入输出目录和文件。
- 报告 `DownloadProgress` 和 `DownloadSummary`。
- 处理取消、部分文件和断点续传。
- 桌面/core HLS 支持 master variant 选择、分片缓存恢复和可选 TS 直出；移动端在 native 库可用时通过 Rust 队列执行相同的 variant/TS 选项，库不可用时回退 Dart 下载器。
- HLS 缓存绑定播放列表和分片来源，复用前验证长度与 SHA-256；缓存索引按秒批量原子落盘，收尾再保存一次。突然中断时未登记的少量分片需重新下载。最终产物使用 64 KiB 缓冲顺序合并，不把全视频分片常驻内存；转封装暂停会终止 FFmpeg，产物就绪前保留缓存。
- HLS 恢复先检查密钥身份、远端强 ETag 和最终地址，再做本地长度/摘要验证；HEAD 不可用、实体变更或旧缓存无身份时重新 GET。加密缓存只有密钥身份也一致才能复用。同源播放列表/分片/密钥保留认证，跨 origin 不转发。
- HTTP 续传：旁挂检查点绑定原始来源、最终响应地址、强 ETag、已登记长度及本地前缀 SHA-256；只有身份与范围一致才追加。416 还必须确认同一实体及完整长度，不能仅凭大小宣称成功。检查点按秒保存，异常退出后的未登记尾部会截去；旧 Last-Modified 检查点、弱 ETag 或无可信检查点均完整重下，并行 Range 缺少强 ETag 时使用单连接。
- 输出保护：输出目录内的 `.fluxdown-owner` 旁挂文件同时承担系统锁与任务所有者记录，不同任务不能并发或串行覆盖同一已有产物；冲突时要求修改文件名/目录。Torrent 在临时目录获取 metadata，按引擎实际多文件根目录保护产物后再启动下载。HTTP 连接超时 15 秒、无数据等待 30 秒，请求头与响应体等待均可暂停。
- HLS 的相对 URI 以每级重定向后的响应 URL 解析，输出文件名仍取用户输入/原始链接。多次切换初始化段的播放列表明确拒绝，尚不支持该类容器拼接，不再静默忽略后续 MAP。
- AES-128 MAP 取声明时生效的密钥，要求显式 IV，解密后再合并。关联外置音轨由 `downloader/hls_audio.rs` 选择 AUDIO 分组与语言，分别下载并合并；桌面/CLI 使用 FFmpeg，Android 通过 `.hlsbundle` 进入平台收尾。iOS 尚不支持此合并，明确报错并保留媒体。HLS 206 核对范围起止和正文长度；200 忽略 Range 时流式丢弃前缀，只缓冲目标区间。
- HLS 单分片上限 32 MiB，Rust 多任务共用 128 MiB 分片载荷预算（保守预留每片两倍容量，覆盖缓冲增长和 I/O）；明文复用下载缓冲，AES-128 就地解密，分批写入缓存后释放整片载荷。播放列表/远程种子正文上限 8 MiB，AES 密钥固定 16 字节。这是载荷预算，不是进程总内存上限。
- 无归属同名文件、目标符号链接、硬链接和未归属 HLS 缓存受到保护，重新下载也不能接管无归属文件。安全打开逻辑拆入 `safe_output.rs`，MAP 密钥时序拆入 `hls_integrity.rs`。
- Torrent 实际落盘目录在领取输出时逐级核验，拒绝已存在的子目录链接/重解析点，不能把新文件及归属标记写到用户保存根目录外。HLS 清晰度预览同样限制正文 8 MiB，并有 15 秒连接、30 秒请求期限。
- 隐式 FTPS 登录后显式协商 `PBSZ 0` / `PROT P`，数据通道继续使用 TLS；只有 TLS 类型错误提示会话复用兼容性。
- FTP/FTPS/SFTP 续传保存来源摘要、修改时间、总量及本地可信前缀 SHA-256；校验不符完整重下。FTP 网络阶段可取消且有 30 秒等待上限；SFTP DNS/连接可取消，阻塞 SSH 由关闭真实 socket 唤醒。最终哈希也响应取消，串行 HTTP 复用传输摘要。
- Torrent/Magnet：选中文件进度依据引擎 metadata 计算，初始化校验量不作为已下载量或无 Peer 超时；远程种子读取与加入 session 共用 90 秒 metadata 期限，取消时停止 session。Tracker 成功后的刷新间隔为 30 秒，失败退避由 librqbit 管理。
- Torrent 引擎保留活动会话，供详情接口读取分文件字节数、tracker、peer 和会话速率；静态 metadata 只有文件清单与大小，不代表已下载进度。
- `metadata_cache.rs` 对同源静态解析串行化并限制 4 个并行解析；仅缓存内容寻址的磁力原始种子数据，最多 16 份/32 MiB/5 分钟，下载确认后可复用。HTTP/本地种子没有被当作不可变资源缓存。预览取消会释放等待及会话，不能影响正式任务。

主要依赖：

- `reqwest`：HTTP/HTTPS/WebDAV 网关。
- `suppaftp`：FTP/FTPS。
- `ssh2`：SFTP。
- `smb2`：SMB2/3。
- `librqbit`：BitTorrent 和 Magnet。
- `m3u8-rs`、`aes`、`cbc`：HLS 解析和 AES-128 分片解密。
- `open` 和 `tokio::process::Command`：ed2k 外部移交。

## CLI

`crates/fluxdown-cli/src/main.rs` 是薄封装层：

- 参数解析使用 `clap`。
- 命令输出使用 JSON 或简单协议名。
- 下载和队列逻辑全部委托给 `fluxdown-core`。
- `start/run` 保留 stdout 的 JSON 报告，任务失败或队列含失败任务时返回退出码 1；暂停和外部移交仍按各自语义返回。

CLI 是验证核心能力的主入口，也是发布二进制产物中最容易自动化测试的部分。

CLI `paths.rs` 在新建时固定本地路径，`bind-paths` 在版本与执行锁保护下绑定旧记录的原工作目录；共享 runner 也拒绝未绑定路径，桌面不再猜测旧 CLI 的目录。`watch.rs` 使用核心 delta 输出脱敏 NDJSON snapshot/delta，不启动或改变任务。

## 桌面 GUI

桌面端分两层：

- React 前端：负责表单、任务列表、按钮状态和进度展示。
- Tauri Rust 后端：在 `apps/desktop/src-tauri/src/main.rs` 暴露 commands。

Tauri commands 包括：

- `detect`
- `support`
- `doctor`
- `plan_download`
- `enqueue_download`
- `list_downloads`
- `pause_download`
- `resume_download`
- `remove_download`
- `start_download`
- `run_queue`
- `torrent_task_details`、`list_hls_variants`
- `metadata_preview`、`cancel_metadata_preview`

这些 commands 直接调用 Rust core，因此桌面 GUI 和 CLI 的协议能力基本一致。

前端从队列获取活动任务状态，在运行或排队中轮询 Torrent 会话详情；详情也走可取消预览通路，运行中先读引擎会话。关闭或切换任务时取消后台请求并丢弃迟到响应；静态详情的未知进度显示为未知，不从总任务状态推断每个文件已完成。兼容旧 command 仍保留，当前新建与详情 UI 使用新取消入口。

列表查询保持一个在途请求，操作代次阻止旧结果回滚；普通定时轮询复用该请求，不无限续订慢查询。空闲和隐藏窗口时每五秒刷新，重新显示/聚焦立即刷新，从而感知 CLI 的增删改。

`list_downloads_delta` 恢复中断状态并保留旧相对路径，从实际存储读取快照后，以完整任务内容指纹生成 changed/removed/order 和游标。后端缓存最新指纹与顺序，过期或缺失游标返回全量。前端 `queueSnapshot.ts` 独立维护已确认快照，变化项替换、未变项保留对象身份，无变化不替换数组；乐观操作使游标失效，避免把临时 UI 状态当成后端事实。旧后端/浏览器夹具仍可回退 `list_downloads`。存储内容未变时已复用解析结果，但磁盘字节读取、列表复制和桌面完整任务指纹仍是 O(N)，不能把热读取基准当成整个界面刷新延迟。

完整内容指纹通过流式 JSON 序列化进入 SHA-256，不额外分配完整 JSON 字节副本；同 revision 的内容变化仍能被识别。

`VirtualTaskList.tsx` 使用固定版本 TanStack Virtual 动态测量行高，只挂载可见区、overscan 和菜单/焦点锚点。名称继续完整换行，容器宽度变化后重测；筛选/搜索切换重置滚动位置。保留方向键、Home/End、Tab 跨行导航，卸载时取消长按计时器。统计/搜索仍基于完整队列，不受已挂载行数影响。验证见 [大队列优化报告](desktop-queue-optimization-20261129.md)。

更新下载支持取消和超时，重新从固定 GitHub 仓库获取资产元数据，核对 URL、名称、大小和 SHA-256 后才交给安装器；失败或取消释放独立临时目录。

取消与安装交接以原子代次/阶段仲裁：工作线程开始交接前取消可以阻止安装，交接开始后界面不能声称已取消。桌面设置写入失败显示错误并允许重试；SFTP 跳板地址未输完或不合法时不落盘，有效地址去掉密码。

桌面壳还承担托盘、关窗驻留、单实例、系统通知、剪贴板监听和窗口尺寸持久化；更新检查/安装包下载经 Tauri 后端执行。这些是桌面平台能力，不是 Flutter 已同步的功能。

## 移动端

Flutter 当前部分复用 Rust core：协议识别和 Torrent/Magnet metadata 预览走 `protocol.dart`/`mobile_torrent.dart` → `FluxDownCoreBridge` → `FluxDownCoreFfi`；协议识别异常可回退 Dart，metadata 异常直接阻止新建 Torrent/Magnet 任务。native 库可用时，移动正式入口优先让 HTTP/HTTPS/WebDAV(S)/HLS 和已完成 metadata 选择的 Torrent/Magnet 走 Rust 队列，私钥 SFTP、ed2k 外部移交和旧任务执行回退路径保留 Dart/移动原生适配器：

- `protocol.dart`：协议识别和移动端支持说明。
- `core_bridge.dart` / `ffi/fluxdown_ffi.dart`：加载 ABI 1、UTF-8 JSON 信封解码与结果释放。Android 打包 `.so`；iOS Runner 构建时静态链接，使用 `DynamicLibrary.process()`。
- `download_task.dart`：任务模型、文件名推断、格式化。
- `task_store.dart`：App documents 目录下的 `fluxdown/queue.json`，native 可用时保存移动例外任务及 tombstone；Rust canonical `rust-queue.json` 通过 `deleted_task_ids` 保存删除 tombstone。两侧原子写入都使用长期保留的旁路锁，旧双队列迁移在同级 `.queue-migration/` 写入可恢复快照和事务 marker。
- `download_controller.dart`：添加、删除、暂停、启动和有界并发队列运行。
- `native_queue_worker.dart` / `native_maintenance.dart`：活动轮询复用后台 isolate 执行同步 FFI 与解码，维护操作独立异步执行；读代次避免旧快照覆盖新任务。UI 包装/部分排序仍在主线程，不等同于已经完成 Profile 优化。
- `mobile_preferences.dart`：通用设置串行写入一个版本化快照，持久化成功后才应用；失败重载插件缓存并呈现错误，恢复设置不在中途调度任务。
- `queue_ui.dart`：队列标题、搜索、协议/状态组合筛选及多选入口，与下载执行模块分离。
- `mobile_downloader.dart`：移动端协议分发。
- `safe_download_output.dart`：Dart HTTP/FTP/SFTP/HLS 输出归属与独立暂存；`connection_guard.dart` 关闭真实连接并处理迟到连接；`download_run_tracker.dart` 统一手动/队列下载的前台服务生命周期。
- `mobile_ftp.dart`、`mobile_sftp.dart`、`mobile_smb.dart`、`mobile_torrent.dart`、`mobile_ed2k.dart`：协议适配。

移动端与桌面端的主要差异：

- 移动端专属投影 JSON 是 `{ "schemaVersion": 1, "tasks": [...], "deletedTaskIds": {} }`，兼容读取旧版数组；Rust canonical 队列 JSON 是
  `{ "schema_version": 2, "tasks": [...], "deleted_task_ids": {} }`，兼容 Rust v1。读取到未来版本会保留原文件并明确报错，未知任务状态不会降级成 queued。
- 移动端保存位置由设置提供默认值，新建任务可覆盖；Android 系统目录选择/导出受目录权限约束，不能等同于桌面任意路径写入。
- 保存目录必须通过写入探针才保存。Android 必要时由用户在系统页授权共享存储，iOS 使用原生目录选择器及 security-scoped bookmark 恢复；拒绝授权时保留原设置。
- 移动端 ed2k 只能移交给已安装兼容 App；移交成功后任务状态为 `handedOff`。
- 移动端 torrent 依赖 `libtorrent_flutter` 原生组件。
- 移动端已接入新建弹框扫码/剪切板与可选 SHA-256 文件校验；这些 UI 能力不依赖 Rust 下载控制器。

FFI 保留同步 `queueRun` 兼容旧测试，同时提供非阻塞单任务/队列运行、状态轮询、暂停、继续、重置、删除、句柄回收、Torrent/Magnet metadata 异步读取和队列设置透传接口；实时指标与时间戳通过 `queueList` 读取 canonical 快照。迁移提交后仅在 Flutter 保留移动例外任务；初始化/入队失败时旧任务仍可回退 Dart，新建 Torrent/Magnet metadata 失败则直接报错。SFTP known_hosts 正文在每个句柄启动前物化为独立 OpenSSH 文件，单任务和队列都传路径，句柄终态后释放。Torrent/Magnet 下载执行回退、ed2k 移交和 SFTP 私钥仍是明确的适配边界；构建见 [移动端 Rust FFI](build-release.md#移动端-rust-ffi)。

FFI `preview.rs` 为 Torrent/HLS 解析提供有界的可取消句柄，`fluxdown_preview_cancel` 只影响预览，终态仍通过 status/forget 回收。新建弹框关闭、换链接及提交时取消旧解析，旧响应不能覆盖新草稿。iOS 强制链接及 Android 成品符号检查共同维护当前 28 个导出。

Android 分享导入的种子通过引用关系回收私有缓存：任务、草稿、原生未消费消息和已交付租约共同保留文件，只有明确释放且无引用的普通种子文件可删除。通知动作使用独立有界收件箱，不因草稿列表满而丢掉暂停操作。

桌面 `incoming.rs` 使用 `incoming-downloads.json` 和跨进程旁路锁持久合并，Android `IncomingDownloads` 使用私有持久记录与稳定 ID；Flutter/React 收到草稿后不立即确认消费。关闭草稿保留到稍后处理入口，创建成功或明确舍弃才移除；最多 200 项，种子仍受 8 MiB/64 MiB 缓存限制。读取失败不覆盖损坏文件，错误通知的“确定”只清除通知，不代表资源下载成功。

混合备份由 `store/restore.rs` 统一在 native/mobile 锁内提交，未提交恢复记录先于下次写入回滚；Flutter 普通保存使用相同 flock/OFD。设置恢复仍独立于队列事务。移动预约使用 `scheduled_wakeup.dart` 最近截止定时器，满并发或无预约时等待队列变化，不做无效秒级扫描。

备份导入/导出统一 10,000 项和 32 MiB，移动混合队列合计受限；通用设置使用字节/秒 schema，端侧单位显式换算。队列恢复与设置不是跨文件事务，部分失败明确显示已完成部分。Torrent 详情可多选已完成文件分享，校验实际大小及输出目录包含关系，iPad 使用按钮位置作为分享面板锚点。

Flutter 的 native 写回去重缓存只保存完整 payload 的 SHA-256 摘要，删除成功或重新读取队列后清除已不存在的 ID，不长期保存第二份完整 JSON。Dart Torrent 回退每任务只保留一个执行中和一个待处理状态，普通进度覆盖旧 pending，完成/错误优先保留，关闭时丢弃 pending；原生完成但文件尚未就绪时继续轮询。Dart HLS 明文直接复用下载字节，缓存存在时读取长度而非加载整片。测量与边界见 [内存优化报告](memory-optimization-20261129.md)。

移动 HLS 使用 `hlsNativeFinalize` 执行选项：Rust 保存 TS/fMP4 后写入 `hls_pending_finalize`，暂不标完成和校验中间文件。Flutter 的 `MobileHlsFinalizer` 使用独立临时产物完成封装和最终 SHA-256，成功后写 canonical 的文件名、大小与完成时间，再清理 TS。Android 使用 MediaExtractor/MediaMuxer 并可按 operationId 取消，iOS 保留现有 Dart 本地封装路径；不向原 playlist 再发一次下载。收尾 Future 不阻塞其他任务进度轮询，暂停/删除/重置丢弃迟到结果，重启保留待收尾或失败状态。

Dart HTTP 回退使用来源/最终地址摘要、If-Range、严格 206 与前缀摘要；416 总是重新取完整响应。检查点不保存明文凭据。FTP/SFTP 回退尚无可信断点记录，因此从零写入临时文件，完成后发布；Rust 路径继续支持验证过的续传。Dart HLS 回退对加密 MAP、多 MAP、外置音轨明确报错。队列加载失败显示保留原数据的错误页和重试入口，不持续转圈。

Dart HTTP 与 Rust 一样只信任强 ETag。Dart TS 转封装只支持一条 H.264 和一条 AAC，遇到同类多轨、传输错误标记、尾包不完整或声明长度不足的 PES 明确失败；这些完整性拒绝不进入原生兜底，其他编码支持缺口保留平台尝试。Dart HLS 下载的封装失败保留原始 TS 和待收尾标记，不能随临时目录一起删除。详见 [后续可靠性修复](reliability-hardening-1.0.30-20261129.md)。

Unix 上 Dart/Rust 共用 flock 输出锁；Android 公共 FUSE 存储明确返回 ENOSYS/EOPNOTSUPP 时，两端统一转为 OFD 句柄锁，仍保持同进程、跨进程互斥，不使用按进程合并的普通 fcntl 锁。归属使用凭据注入前的来源，HLS 平台收尾和 Dart SMB 也必须持锁发布。Dart TS 转封装运行于独立 isolate，48 KiB 分块读取，载荷写入磁盘，2048 条样本索引分批排序并两路归并，64 KiB 拷贝写出 MP4；不再限制整片输入为 64 MiB。PES 累计缓冲上限 8 MiB、媒体 PID 最多 8 个，并限制 NAL 数量及 SPS/PPS 大小，异常时不发布 MP4。取消通过 isolate 消息传播，解析/归并/输出定期让出事件循环；关闭句柄并退出后父线程清理独立临时目录。此路径仍只支持既有 H.264/AAC 语义，未新增多音轨、时间戳回绕或 discontinuity 修正。临时磁盘需要容纳样本载荷与成品，降低内存会增加磁盘 I/O。Android 正式收尾仍优先原生 MediaMuxer；iOS/主机 Dart 路径和 Android Dart 回退受益。实现及验证见 [队列与媒体优化](queue-media-optimization-20261129.md)。

## 数据流

### 桌面队列任务

```mermaid
sequenceDiagram
    participant UI as CLI/GUI
    participant Store as TaskStore
    participant Runner as QueueRunner
    participant Engine as DownloadEngine
    participant FS as File System

    UI->>Store: enqueue(source, output_dir, file_name)
    Store-->>UI: DownloadTask(queued)
    UI->>Runner: run_task(id) or run_queued(concurrency)
    Runner->>Store: state = running
    Runner->>Engine: download_with_control(request)
    Engine->>FS: write partial/final file
    Engine-->>Runner: progress callbacks
    Runner->>Store: persist progress
    Engine-->>Runner: summary or error
    Runner->>Store: finished / paused / failed
    Runner-->>UI: TaskRunReport / QueueRunReport
```

### 移动队列任务

```mermaid
sequenceDiagram
    participant App as Flutter UI
    participant Controller as DownloadController
    participant Store as TaskStore
    participant Runner as MobileDownloadRunner
    participant FS as App Documents / Downloads

    App->>Controller: add/start/pause/runQueued
    Controller->>Store: save queue
    Controller->>Runner: download(task)
    Runner->>FS: write file
    Runner-->>Controller: progress task snapshots
    Controller->>Store: save progress
    Runner-->>Controller: finished or error
    Controller->>Store: save final state
```

## 错误处理

- Rust core 使用 `thiserror` 定义结构化错误。
- `DownloadError::is_retryable()` 区分网络瞬态错误与认证、路径、权限、磁盘、协议和校验错误；队列运行器只对前者消耗自动重试次数。
- `DownloadError::user_message()` 和移动端 `describeDownloadFailure()` 将 401/403、断网、磁盘满、目录不可写、无 Peer、HLS/TLS 等错误转换为可操作提示，原始错误只用于诊断且展示前脱敏。
- CLI 将成功结果序列化为 JSON；直连下载失败时输出可操作错误，队列任务将同样的提示写入 `error` 字段并标记 `failed`。
- 移动端捕获异常后先分类再写入任务 `error` 字段；失败卡片直接展示提示，属性页可继续查看脱敏详情。
- 暂停被视为受控状态，不写入错误。
- 已知远端总大小的 HTTP/FTP/FTPS/SFTP/SMB/Torrent 传输在收尾前核对实际字节数，截断流进入 `failed` 而不是 `finished`；未知总大小保持未知，不用已收字节伪造 100%。
- 桌面进程启动和移动队列加载会把上次进程留下的 `running` 任务恢复为 `paused`，保留已下载进度并提示“任务中断，已暂停，可继续下载”。

## 设计取舍

- 桌面/CLI 共用 Rust core，Flutter 已接入混合 Rust 队列与 metadata，仍保留 Dart/原生适配路径。Kotlin 重写版已独立为 KDown；通用修复按功能筛选回迁，不合并其 JNI、UI、包名和发布配置。
- 队列采用本地 JSON，便于调试和迁移，但不适合多进程高并发写入。
- ed2k 采用外部移交，缩小实现面，但进度和完成状态不可由 FluxDown 完整掌控。
- HLS 当前聚焦 VOD 下载；桌面、CLI 和移动新建任务支持显式 variant 选择，但不承诺直播录制、DRM 或自适应码率切换。
