# 2026-12-02 可靠性、恢复性能与导入收件箱

基线：`d95f549`。以下改动属于主线开发版，不包含在 1.0.32 正式版中。

## 已实现

| 项目 | 实现与边界 |
| --- | --- |
| CLI 路径固定 | `add/download` 将本地输出与本地种子路径绑定当前工作目录。目录尚未创建也可入队。旧相对路径不猜创建目录，核心所有运行入口拒绝执行，使用 `bind-paths <id> --base-dir <原工作目录>` 显式绑定，保持原进度与归属。桌面读取不再静默重映射旧记录。 |
| 旧任务编辑 | 只改预约时保留原相对目录，不再误判为输出迁移；绑定目录与编辑均检查任务版本与执行锁。未绑定旧队列导出明确报错，不能生成位置错误的备份。 |
| 混合备份事务 | Rust `importMixed` 在两侧旁路锁内合并 canonical 队列与 Flutter 例外投影。先写 `.restore-pending.json`，两侧持久化成功后才提交；写入失败回滚。所有后续 native 写入先处理未提交记录，避免旧快照覆盖后来的任务。只允许同一应用数据目录的移动投影路径。 |
| 混合恢复接入 | 移动端等待已有保存、阻止恢复期间的新启动和任务修改，恢复模型构造/校验移到 isolate，native 列表异步刷新。持久化成功但列表刷新失败会明确显示“队列已恢复”。设置恢复仍独立，不属于队列双文件事务。 |
| 跨引擎存储锁 | Flutter 队列保存复用 `OutputFileLock`，Unix 使用与 Rust 相同的 flock，Android FUSE 的 OFD 回退保持一致；等待锁不阻塞 UI 线程。 |
| HLS 换链接 | 外置音视频轨道在已验证的父任务目录内沿用旧版子归属，换源不再冲突。未知标记仍拒绝；playlist、密钥、远端实体与本地摘要继续校验。 |
| 桌面原子导出 | 同目录临时文件写完并同步后 `persist_noclobber` 发布。写入失败不留同名半成品，也不覆盖已有备份。 |
| HLS 恢复效率 | 整轨检查点按 URL、ETag、最终地址去重实体检查，最多 4 个并行 HEAD；缺少可信身份仍重新 GET。3 个相同对象 BYTERANGE 恢复仅发 1 次 HEAD，媒体摘要不省略。 |
| 预约唤醒 | 移动端按最近预约设置一次性 Timer；没有预约或并发已满时不周期扫描。手动暂停优先；应用被停止后的系统唤醒仍未实现。 |
| 持久导入收件箱 | 桌面落盘 JSON 并跨进程锁合并；Android 私有持久记录含稳定 ID。取消新建只延后处理，重启保留，创建成功或明确舍弃才确认。两端新增待处理入口，Android 缓存引用继续保留未确认种子。移动消费者按 ID 排除活动、等待、延后及待确认项，满载时保留草稿，确认失败只重试确认。 |
| CLI 事件流 | `watch` 持续输出 NDJSON snapshot/delta、删除及顺序变化；字段脱敏，支持 `--interval-ms` 与有限 `--count`。只观察，不启动任务；终端 Ctrl-C 停止观察。 |
| 小高度 UI | POCO 横屏加键盘仅剩约 124dp 时，队列标题区可在有限高度内滚动，列表仍有空间，避免 RenderFlex 溢出。普通高度保持标题/筛选固定。 |

新增模块：`store/restore.rs`、CLI `paths.rs` / `watch.rs`、Flutter `scheduled_wakeup.dart`、桌面 `IncomingDialog.tsx`。

## 验证

- Rust Core/CLI/FFI/Desktop 联合测试：313 通过、9 忽略。覆盖跨 cwd 下载、旧路径绑定、旧相对任务共享运行保护、导出写失败、恢复第二文件失败/中断后新写入、两侧 tombstone、HLS 旧子标记换源、BYTERANGE 身份去重、NDJSON 子进程输出与凭据脱敏。
- Flutter 全套：203 通过、2 跳过；跳过项需要额外 SFTP/HLS fixture。最后新增 3 项收件边界测试，与相邻产品测试合计复跑 13 项通过；Flutter analyze 通过。
- 桌面 ESLint、TypeScript/Vite 构建、8 项 Node 队列/设置测试通过。Playwright 夹具验证未确认不 ack、稍后处理、重新打开、Torrent 文件确认后创建。夹具不连接用户队列，不代表真实 Torrent 下载。
- POCO F2 Pro `31936bb6`，仅 `dev.fluxdown.mobile.validation`：UI/主题/搜索/设置/新建 1 项，原生分享交付/重新领取/确认 1 项，混合恢复/缓存保护/HTTP 限速清理/HLS 外置音轨 4 项，共 6 项通过。
- POCO HTTP 两任务共 131,072 字节逐字节校验，128 KiB/s 总预算测试约 1.61 秒；这是本地回归，不是公网速度基准。
- POCO 普通验证应用另外执行系统分享、强制停止、重新启动，磁力草稿仍回填；关闭后从收件箱打开并明确舍弃，私有持久记录为空。未创建测试下载记录，正式包前后均未安装。
- 真机验证后补充的移动收件 ID 去重/满载边界，已完成主机自动化回归，未重新安装到 POCO；不将此前设备结果记作这些最终改动的真机验收。
- 实际 HLS 媒体由本地 FFmpeg 生成，经 HTTP 传输。macOS CLI 输出 173,929 字节、2.027 秒；POCO 输出 173,111 字节、2.048 秒。两者均经 ffprobe 确认 H.264 + AAC，并完整解码无错误。
- Android arm64 Rust 库已重新构建并随验证 APK 使用，命令含 `fluxdown-core/vendored-openssl`。本轮没有发布 Release，也没有重新运行全部公网协议。

主要入口：

```sh
cargo test --locked -p fluxdown-core -p fluxdown-cli -p fluxdown-ffi -p fluxdown-desktop
node scripts/verify-android-integration.mjs 31936bb6 integration_test/ui_smoke_test.dart
node scripts/verify-android-inbox.mjs 31936bb6
node scripts/verify-android-integration.mjs 31936bb6 integration_test/product_features_test.dart --dart-define=FLUXDOWN_PRODUCT_MEDIA=http://127.0.0.1:4321
```

本轮本地证据：`output/playwright/desktop-inbox-20261202.png`、`poco-inbox-restart-20261202.png`、`poco-inbox-list-20261202.png`；媒体在 `output/verification/followup-20261202/evidence/`。这些输出目录不是发行资源。

## 后续顺序

1. 队列静态 metadata 与动态进度分离、变化日志/事务存储、任务级刷新、移动 Profile；当前 JSON 整库读写成本仍存在，未宣称全面解决。
2. 每日时间窗口、跨午夜与暂停来源、Android Wi-Fi/充电条件、系统唤醒，分别建立策略和验收。
3. 已有产物的可恢复重命名/目录迁移，覆盖同盘、跨盘、断点 sidecar 和失败回滚。
4. 更新安装暂存目录的保护期回收、历史删除记录和锁文件的安全压缩。
5. Torrent 上传限速与做种停止策略；HLS 字幕和直播录制独立阶段实施。

Windows/Linux/iOS 运行验证和长期后台/真实断电仍未补齐；不能将主机故障注入等同磁盘断电测试。
