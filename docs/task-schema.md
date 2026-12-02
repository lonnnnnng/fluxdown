# FluxDown 任务模型与 FFI（v2）

本文记录当前 Rust serde 任务格式、FFI 接口以及 Flutter 模型的对应关系，依据
`crates/fluxdown-core/src/task.rs`、`crates/fluxdown-ffi/src/lib.rs` 和移动端源码。
Rust core、CLI、桌面 GUI 共用同一模型；移动端 native 可用时以 Rust `rust-queue.json` 作为活动任务的
canonical 文件，Flutter `queue.json` 保留 `handedOff` 以及 Rust 暂不执行的旧任务例外投影（例如无 metadata 的 Torrent/Magnet）。旧版双队列会在首次启动时
按任务时间戳合并，迁移事务失败会恢复原始快照；普通 HTTP、HLS 和已经完成 metadata 选择的 Torrent/Magnet 会进入 Rust 下载引擎，Torrent/Magnet metadata 预览统一走 Rust FFI，metadata 失败直接阻止新建任务，ed2k 外部移交仍保留在移动端适配层。

## 队列文件版本

Rust canonical 队列使用版本 `2`，Flutter 专属投影仍使用版本 `1`：

- Rust/CLI/桌面：`{"schema_version":2,"tasks":[...],"deleted_task_ids":{}}`；v1 缺失 tombstone 字段时兼容读取。
- Flutter：`{"schemaVersion":1,"tasks":[...],"deletedTaskIds":{}}`；native 可用时任务数组只包含移动端专属投影，旧版 JSON 数组仍兼容读取。
- 读取到高于当前版本的文件会明确失败并保留原文件，未知任务状态会跳过而不是降级成 `queued`。

## 任务对象（DownloadTask）

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `id` | string | Rust 任务 ID，格式 `task-<uuid>` |
| `queue_priority` / `queue_order` | integer | 优先级 -1/0/1；排序默认创建毫秒，旧任务0按创建时间处理；运行中任务不抢占 |
| `hls_audio_language` | string/null | 外置音轨的语言或名称；空值选默认音轨；Flutter/FFI对应 hlsAudioLanguage |
| `source` | string | 原始下载源可能含凭据；CLI/桌面展示边界负责脱敏，存储并非脱敏副本 |
| `protocol` | string | `http`/`https`/`webdav`/`webdavs`/`ftp`/`ftps`/`m3u8`/`sftp`/`smb`/`torrent`/`magnet`/`ed2k`/`unknown` |
| `support` | object | `SupportStatus`：`protocol`/`backend`/`executable`；不含运行态的 `configured`/`missing_command`/`note` |
| `state` | string | Rust：`queued`/`running`/`finished`/`failed`/`paused`/`handed-off`；Flutter 使用 `handedOff`。移交态只表示外部客户端已接收链接，不能映射成内建下载完成 |
| `output_dir` | string | 保存目录 |
| `file_name` | string \| null | 另存文件名（规范化为单文件名） |
| `scheduled_at_ms` | integer \| null | 一次性预约开始 UTC epoch 毫秒；仅 queued 任务到时调度，手动暂停优先 |
| `output_owner` | string \| null | 更换链接后保留的输出归属摘要；不额外保存原链接或凭据 |
| `completed_output_path` | string \| null | 核心确认的实际产物相对路径；桌面打开/分享校验目录包含关系后使用，不递归搜索同名文件。FFI 导入兼容 `completedOutputPath`，拒绝越界路径；空字符串/`.` 表示保存根目录，旧队列缺省为 null |
| `revision` | number | 单调任务版本，旧队列缺省为 0；状态、进度和终态提交都递增，避免同毫秒快照覆盖新状态 |
| `credential_ref` | string \| null | 系统凭据库引用名；只保存引用，不保存用户名、密码或私钥。桌面端/CLI 使用系统凭据库，移动端从 Keystore/Keychain 读取密码或 SFTP 私钥 |
| `expected_sha256` | string \| null | 64 位小写十六进制；下载完成后按此校验产物 |
| `torrent_file_indices` | number[] | 多文件种子的选择下标（排序去重）；空数组=全部 |
| `torrent_name` | string \| null | metadata 中的资源目录名；旧任务缺失时为空 |
| `torrent_files` | object[] | 用户确认时保存的完整文件元数据；字段为 `index`/`path`/`name`/`size`/`is_streamable`，旧任务缺失时为空数组 |
| `speed_limit_mbps` | number \| null | 每任务限速，界面单位为 MB/s（字节）；缺省/null=跟随全局；有限正数才生效。字段名中的 `mbps` 是历史兼容命名，当前按值 × 1024² 字节/秒执行，不是兆比特/秒 |
| `hls_variant_index` | number \| null | HLS master 的清晰度下标；null=第一个 variant |
| `hls_keep_transport_stream` | bool | true=保留 TS 原始流，跳过转封装 |
| `hls_pending_finalize` | bool | 默认 false；移动 HLS 传输已结束、平台封装或最终哈希待完成。任务保持 paused/running/failed，不提前 finished；显式重下清除标记 |
| `total_bytes` | number \| null | 已知总字节数 |
| `downloaded_bytes` | number | 已完成字节数 |
| `current_speed_bytes_per_second` | number | 实时速率采样（B/s） |
| `error` | string \| null | 最近一次失败原因；展示时脱敏，不保证原始存储已脱敏 |
| `created_at_ms` / `updated_at_ms` | number | Unix 毫秒时间戳 |
| `queued_at_ms` | number \| null | 本轮进入排队的时间；新任务、继续/重试入队和显式重下更新。仅 queued 任务计算优先级老化，暂停时间不计入；旧记录缺省回退 updated_at_ms |
| `started_at_ms` / `finished_at_ms` | number \| null | 未开始/未结束时为 null |
| `handoff_backend` | string \| null | `amule` 或 `system-handoff` 等外部后端；仅在 `handed-off` 时保存 |
| `handed_off_at_ms` | number \| null | 外部客户端接收链接的 Unix 毫秒时间戳；不等同于文件完成时间 |

## 任务请求对象（DownloadRequest）

Rust 请求包含 `source`、`output_dir`、可选 `file_name`、`credential_ref`、`expected_sha256`、
`torrent_file_indices`、`torrent_name`、`torrent_files`、`speed_limit_mbps`、
`hls_variant_index`、`hls_keep_transport_stream`、`scheduled_at_ms`。
`task_id` 用于运行器关联活动会话，不是新建任务必填项。请求中的
`hls_keep_transport_stream` 为可选布尔值，落入任务时缺省为 false。

### FFI 入队请求

`fluxdown_queue_add(store_path, request_json)` 并非直接反序列化 Rust `DownloadRequest`。
当前只读取以下字段，字段名必须准确匹配，不能把 snake_case 当成兼容别名：

| FFI 字段 | 必填 | 行为 |
| --- | --- | --- |
| `source` | 是 | 下载源字符串 |
| `outputDir` | 否 | 缺省使用核心默认队列目录；产品接入时应显式传入可写下载目录 |
| `fileName` | 否 | 未指定时按链接推断文件名 |
| `credentialRef` | 否 | 系统凭据库引用名；只保存引用，不接受密码、私钥或口令内容 |
| `expectedSha256` | 否 | 校验格式后保存期望 hash |
| `torrentFileIndices` | 否 | 无符号文件编号列表，核心排序去重；空列表代表全部 |
| `torrentName` | 否 | metadata 资源目录名；为空时不覆盖链接推断名称 |
| `torrentFiles` | 否 | 完整文件元数据数组，核心按索引排序去重；每项包含 `index`、`path`、`name`、`size`、`is_streamable` |
| `speedLimitMbps` | 否 | 对应 `speed_limit_mbps`，输入单位为 MB/s（字节）；同样按值 × 1024² 换算为字节/秒 |
| `hlsVariantIndex` | 否 | HLS master playlist 的 zero-based variant 编号；缺省使用第一个 |
| `hlsKeepTransportStream` | 否 | 为 true 时保留 HLS TS 原始流，不尝试转封装为 MP4 |
| `scheduledAtMs` | 否 | 一次性预约 UTC epoch 毫秒；普通新建必须晚于当前时刻，恢复记录可以是过去时刻 |

当前 FFI 队列接口会读取并映射 Torrent metadata、`hlsVariantIndex` 与 `hlsKeepTransportStream`；另有 `fluxdown_torrent_details_async` 提供 metadata 预览。移动端下载器同时通过自己的 camelCase 队列字段执行这些选项。移动正式入口在 native 库可用时优先将 HTTP/HTTPS/WebDAV(S)/HLS，以及已经完成 metadata 选择的 Torrent/Magnet 交给 Rust 队列；metadata 调用失败时新建 Torrent/Magnet 任务直接报错，ed2k 外部移交仍由 Dart/原生适配器执行。库缺失、私钥凭据或初始化失败时普通下载自动回退 Dart，metadata 不回退。

`torrentFileIndices` 的 `null` 保留历史“未指定”语义；非数组、负数、字符串和小数编号明确拒绝，不能过滤成空数组后意外下载全部文件。Dart 运行时的 `outputIdentitySource` 仅用于注入凭据前后的文件归属一致性，不序列化到队列或 FFI JSON。

`outputOwner` 是持久化的输出归属摘要，和临时 `outputIdentitySource` 不同；Flutter/FFI 导入须透传，普通入队不能指定。`fluxdown_queue_maintenance` 的 `editTask` 操作接受 `edit: {id, revision, source, fileName, outputDir, scheduledAtMs}`。核心同时持执行锁和存储锁，拒绝旧 revision、执行中的任务、跨协议或未经重新确认的 Torrent/Magnet 链接更换；已开始下载的任务不迁移产物路径。链接改变后保持原归属，原 checkpoint 的链接身份不符时完整重新获取，不拼接旧片段。

预约保持 `queued`，两端显示“预约中”。核心扫描和原子领取都核对时间；显式手动开始/继续会解除预约，自动调度不会恢复手动暂停。移动宿主定时使用单任务 `respectSchedule: true`，可与正在运行的批次共享全局并发槽位。时刻以 UTC 固定瞬时保存；应用关闭或被系统停止时不承诺唤醒，重新打开会扫描到期任务。每日时间窗口和系统级定时唤醒尚未实现。

`fluxdown_queue_upsert(store_path, task_json)` 用于移动端迁移已有任务。已有 ID 只有在传入 `revision` 与当前记录相同、更新时间严格更新时才能提交，成功返回递增后的版本；冲突返回完整当前记录，调用方必须接受其状态和进度，不能只复制版本号重试旧数据。新建重复 ID 明确报错，已有队列中检测到重复 ID 也保留原文件并报错。

`fluxdown_queue_upsert_many(store_path, tasks_json)` 接受相同字段的数组，一次锁定、解析和原子写入队列；返回与输入顺序对应的保存结果。批量中重复 ID 整批拒绝。Flutter 只传变化项，Rust 自己已保存的进度不再逐项写回。新增符号为 ABI 1 的兼容扩展，旧库没有该符号时使用逐项兼容路径。`handedOff` 仍属于端侧例外投影。

### 返回值与执行边界

- `fluxdown_ffi_abi()` 返回整数 `1`，`fluxdown_version()` 返回版本字符串。
- 协议与队列接口返回 UTF-8 JSON 信封：成功为 `{"ok":true,"data":...}`，失败包含 `ok:false` 与 `error`。Dart 先 JSON 解码、再解包一次，不重复读取 `data`。
- `detect` 的 `data` 包含 `protocol` 与运行态 `support`；`support` 返回运行态支持对象；`queue_list` 的 `data` 是 Rust 任务数组，`queue_add` 是单个任务。
- Rust 返回的字符串用 `fluxdown_string_free` 释放；Dart 分配的入参由 Dart 释放，避免高频识别/轮询泄漏。
- `fluxdown_queue_run(store_path, task_id)` 保留为同步兼容接口；`fluxdown_queue_run_async` 使用默认设置返回单任务运行句柄，`fluxdown_queue_run_with_options_async(store_path, task_id, options_json)` 按移动端设置启动单任务，`fluxdown_queue_run_queued_async(store_path, options_json)` 按队列设置异步调度全部 queued 任务。`fluxdown_queue_run_status` 查询完成/失败结果，任务实时进度继续从 `fluxdown_queue_list` 读取。
- `fluxdown_queue_upsert(store_path, task_json)` 按任务 ID 幂等导入移动端任务；只用于迁移，不改变普通 `queue_add` 的新建语义。
- `options_json` 支持 `concurrency`（1-30）、`threadCount`（1-32）、`retryAttempts`（0-10）和 `speedLimitKbps`（KiB/s 字节限速，0/缺省不限速），边界由 Rust 核心统一收敛。
- `taskIds` 为本次队列允许执行的任务 ID 数组；省略时扫描全部 queued，空数组表示不领取任务。Flutter 每轮只传已解析凭据的允许集合，私钥 SFTP 和后来加入的任务留给端侧/下一轮处理；单任务入口也传当前并发设置。
- 可选ABI1增量入口：`fluxdown_queue_delta(path,cursor)`返回`base_cursor/cursor/reset/changed/removed/order`；游标落后返回reset。`fluxdown_queue_remove_many`返回已确认ID；`fluxdown_queue_operate_many`在锁内批量仲裁暂停/继续/重试/排序。旧库缺符号不影响加载。
- `fluxdown_torrent_runtime_details(id)`只返回运行句柄详情，缺失返回null；不会因详情页轮询而重新联网获取metadata。`fluxdown_hls_variants_async`复用run status/forget读取清晰度和音轨。
- `fluxdown_preview_cancel(run_id)` 只取消 metadata/HLS 预览，不取消下载任务；终态仍由 status/forget 回收。旧库缺失此可选符号时不影响 ABI 1 加载，但不能保证主动停止旧预览。当前导出清单为 28 个，iOS 保留符号与产物校验同步。
- `fluxdown_bandwidth_reserve`的JSON参数`bytes/limit`：bytes=0配置总预算；非零只消耗已产生配额，返回`grantedBytes`，调用方短间隔重试剩余字节。未预约未来配额，取消不会留下等待债务。
- `fluxdown_queue_maintenance`提供export/preview/import/importMobile/diagnostics/storage/deleteFiles；清理必须回传previewToken。备份版本1独立于队列schema2；导入保留删除记录，新增任务暂停，重定位清空旧进度/产物/收尾状态。Flutter透传`completedOutputPath`，平台完成HLS后更新为MP4。
- `restart_pending` / Flutter `restartPending` 默认为 false；重下先持久化该标记，取得输出锁并完成清理后才由执行进度清除。容量不足、清理失败或启动前中断不会丢失重下意图。旧 schema 缺失按 false，C ABI 仍为 1。
- `queue_upsert` 同时接受 `taskId`、`task_id`、`id`；多个别名必须一致且非空，不再为 canonical `id` 生成新任务。
- `sftpKnownHosts` 是 OpenSSH 文件路径，不是正文。Flutter 导入的正文在每次运行前写入独立策略快照，单任务/队列入口都透传，清空配置后不再传旧路径；任务 JSON 不保存策略路径或正文。
- `hlsNativeFinalize` 是本次执行选项，默认 false。Flutter 设置 true 时，未选保留 TS 的 HLS 先由 Rust 落盘 TS/fMP4，并跳过中间产物哈希；runner 保存 `hls_pending_finalize=true` 和 paused。Flutter 独立执行平台封装/最终哈希，再 upsert 正确文件名、大小、完成时间并清除标记。`hlsPendingFinalize`/`hls_pending_finalize` 都可由 upsert 导入；C ABI 仍为 1，schema 仍为 2，旧数据缺字段按 false。
- `fluxdown_queue_pause` / `fluxdown_queue_resume` 通过任务状态控制运行器，`fluxdown_queue_reset` 保存待清理意图并重新进入 `queued`，真正执行前再清理旧断点；`fluxdown_queue_remove` 删除 native 任务，`fluxdown_queue_run_forget` 回收完成句柄。异步运行不持有 FFI 全局锁，暂停请求可以在下载期间落盘。
- 同一个 Rust 队列文件同时只允许一个 `fluxdown_queue_run_queued_async` 调度句柄，避免两个调用方重复启动同一批 queued 任务；单任务句柄仍由核心状态机防止 running 任务重复执行。
- `RustQueueBackend` 已接入移动正式入口的 HTTP/HTTPS/WebDAV(S)/HLS，以及已完成 metadata 选择的 Torrent/Magnet，按任务 ID、完整任务字段、进度、速度、错误和 Rust 毫秒时间戳回写 Flutter；已覆盖幂等 upsert、单任务 start/pause/resume/reset/remove、队列运行和初始化/入队失败回退 Dart。Torrent/Magnet 的 metadata 预览已由 Rust FFI 统一提供，失败时新建任务直接报错；ed2k 的 `handedOff` 由移动原生适配器维护。

## 移动端（Flutter）映射

| Rust 字段 | 移动端 `DownloadTask` | 当前关系，不代表自动转换 |
| --- | --- | --- |
| `id` | `id` | 一致 |
| `revision` | `revision` | CAS 版本完整透传，默认 0 |
| `source` | `source` | 一致 |
| `protocol` | `protocol`（string） | 移动端直接存字符串 |
| `state` | `state.name` | Rust `handed-off` 映射为 Flutter `handedOff`；仅表示外部 App 已接受移交，不是 `finished` |
| `output_dir` | `outputFolder` | 命名差异，映射时转换 |
| `file_name` | `fileName` | 命名差异 |
| `credential_ref` | `credentialRef` | 桌面/CLI 运行时从系统凭据库解析；移动端从 Keystore/Keychain 读取。密码凭据通过本次 Rust FFI 运行参数临时注入，私钥凭据仍在 Dart SFTP 握手期间使用，任务 JSON 只保存引用 |
| `expected_sha256` | `expectedSha256` | 命名差异 |
| `total_bytes` / `downloaded_bytes` | `totalBytes` / `downloadedBytes` | 命名差异 |
| `current_speed_bytes_per_second` | `currentSpeedBytesPerSecond` | 命名差异 |
| `hls_variant_index` | `hlsVariantIndex` | 移动端新建任务可选，null 使用第一个 master variant |
| `hls_keep_transport_stream` | `hlsKeepTransportStream` | 移动端新建任务可选，默认 false；true 时保留 TS |
| `hls_pending_finalize` | `hlsPendingFinalize` | 完整读写保留待收尾阶段；暂停/失败重试只处理已有媒体，成功持久化 MP4 后清理 TS |
| `created_at_ms` 等 | `createdAt` 等 `DateTime` | Rust FFI 投影会将毫秒字段转为 UTC `DateTime`；移动端持久化仍使用 ISO-8601，迁移通过任务级 upsert 完成 |
| `queued_at_ms` | `queuedAt` | 本轮等待时间跨 Rust/Flutter 完整透传；旧客户端 upsert 缺省时保留已有值，重新入队时更新 |
| 无 | `pausedAt` | 移动端专属暂停时间 |
| `torrent_name` / `torrent_files` | `torrentName` / `torrentFiles` | 桌面与移动端均保存 metadata 目录名和完整文件描述；选择结果仍由 `torrent_file_indices` / `selectedTorrentFileIndexes` 保存 |
| `torrent_file_indices` | `selectedTorrentFileIndexes` | 命名差异，均为用户确认的文件索引；空值/空数组沿用“全部”兼容语义 |
| `handoff_backend` | `handoffBackend` | 命名差异；外部移交后端显示信息 |
| `handed_off_at_ms` | `handedOffAt` | Rust 毫秒时间戳转换为 UTC `DateTime`；不作为完成时间使用 |

`lib/src/ffi/fluxdown_ffi.dart` 的 `FluxDownCoreTask` 从 snake_case JSON 投影完整的
任务字段，包括 `support`、文件名/目录、SHA-256、Torrent metadata/选择下标、限速、HLS 选项、
进度、错误和 Rust 毫秒时间戳。它仍是 FFI 返回的只读投影，不是移动端 `DownloadTask` 的替代物。

Rust canonical 队列文件为 `{"schema_version":2,"tasks":[...],"deleted_task_ids":{"task-id":<deletedAtMs>}}`，移动端专属投影文件为
`{"schemaVersion":1,"tasks":[...],"deletedTaskIds":{}}`；不要直接覆盖或互换文件。移动端仍兼容读取旧数组和 Rust v1。

旧版双队列首次收敛时，`TaskStore` 会在 Flutter 队列同级创建 `.queue-migration/`：

- `manifest.json` 的 `prepared` 表示快照已完整写入、迁移尚未提交；App 启动发现该状态会先恢复两份原文件。
- `committed` 表示本轮同步已完成；`recovered` 表示已回滚，不会再次覆盖后续新写入。
- 快照覆盖 Flutter `queue.json` 和 Rust `rust-queue.json` 的存在性与原始字节；迁移失败时会恢复缺失文件状态，避免新建的半套队列复活已删除任务。
- Flutter `queue.json` 的原子写入使用同级长期存在的 `queue.json.lock` 旁路锁；Rust 队列沿用 `rust-queue.json.lock`，两侧均在替换 JSON 前取得独占系统锁，避免跨进程写入产生半套或互相覆盖的快照。
- native 合并先比较 `revision`，同版本再比较 `updatedAt`；同时间保留更大已下载量或完成态。Dart 修改时间按毫秒严格递增，不能用微秒较新却序列化成同毫秒的值提交。`handedOff` 和 Rust 不支持执行的旧任务保留在 Flutter 投影，其他任务以 Rust canonical 为主。
- 异步句柄正常终态后主动 forget；观察者异常时延迟轮询释放，Rust 终态最长保留五分钟。TTL 只持弱引用，不延长已 forget 报告的内存生命周期。
- Flutter 删除任务同时在例外投影保存 tombstone，并调用 native remove；迟到的 native upsert 只有时间戳晚于 tombstone 才能复用 ID。合并必须在清空内存列表前完成，不能因级联 clear 丢弃例外任务。

## 备份与设置

队列备份 version 1 的导入和导出均限制为 10,000 项、32 MiB；移动混合任务计入同一预算，桌面/移动包装连同设置也不能超过该限制。设置使用独立 `fluxdown-settings` version 1，通用字段为 `concurrency`、`threads`、`retries` 和字节/秒 `speedLimitBytesPerSecond`；`desktop`/`mobile` 保存各端偏好，不能把其他平台目录直接当成本机已授权目录。

Flutter 的通用设置写到单个 `fluxdown.settingsSnapshot`，成功后才生效；队列与设置不是跨文件原子事务，部分失败需显示各自结果。native 维护调用及活动队列增量读取运行于后台 isolate，应用增量前通过读取代次拒绝旧结果。

混合队列备份使用现有 ABI 1 maintenance 的 `importMixed`，同时接收 Rust backup、可迁移 mobile payload 和已验证的移动例外投影。`store/restore.rs` 持 Rust 与 Flutter 旁路锁，先保存 `<native-queue>.restore-pending.json`，两侧成功后删除 marker 才提交；中断或写失败保留恢复能力。所有 native 写入在锁内先恢复未提交事务；带 pending marker 的读取明确拒绝。移动启动通过 `recoverRestore` 收尾后才读取队列，原生库不可用时不执行半套恢复。Flutter 队列写入使用与 Rust 一致的 flock/OFD，不能使用不互斥的 fcntl 锁。

CLI 新任务的输出及本地种子路径固定为绝对路径；旧相对记录可显式绑定原工作目录，不移动文件或重置进度。共享运行器拒绝未绑定路径。桌面列表不再把无法确认来源的旧目录映射到默认下载目录。

## 后续演进约束

1. 新增持久化字段应提供默认值，并用旧队列样例做向后兼容测试。当前 Torrent metadata 字段均为可选，旧队列读取后为空，不影响 HTTP 等普通任务。
2. 状态扩展要同时明确各端读取行为，尤其不能把外部移交等同下载完成；未知状态必须保留 canonical 文件并等待支持它的版本。
3. 当前已补任务级转换、设置透传、幂等 upsert、native 孤儿任务导入、canonical schema v2、未来版本保护、迁移备份/恢复、启动冲突合并和 Rust tombstone；后续只需为新增字段补兼容样例。
