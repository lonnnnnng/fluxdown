# HLS、队列与导入回归（2026-12-03）

基线为主线 `39e6dcc`。以下为开发版行为，不属于 1.0.32 正式版。

| 项目 | 行为与边界 |
| --- | --- |
| HLS 轨道 | Rust 预览、自动选择、按原始索引选择共用可下载轨道；Flutter 回退保留原始下标，不把 I-frame 预览轨下载为正片。 |
| HLS 完整性 | 普通下载遇到没有 ENDLIST 的媒体清单会报错，不拉取该清单的分片。CLI 单次 `download --hls-current-window` 可明确保存当下窗口，JSON 标注 `scope: current-window`；不刷新清单，不是持续录制，不假定独立音视频直播窗口同步。 |
| 预约与旧路径 | CLI 与共享调度只对本轮可运行的任务预检路径；到期执行前仍验证绑定，未来预约的未绑定旧任务不阻塞其他下载。 |
| 桌面导入 | 将 A 改为 B 并创建后，A 留在收件箱；舍弃或创建单条任务不清空拒收提示，可独立确认已看到的拒收累计序号。 |
| 队列观察 | 空闲观察仍检查真实字节。超过 16 MiB 时先比较已验证的 SHA-256，内容与游标均匹配便跳过 JSON 解码，不提高缓存上限。变更队列仍有整库读写成本；静态元数据尚未迁移至独立存储。 |
| 移动进度 | 运行任务进度通过行通知更新；状态、排序、搜索键等变化仍正常刷新。纯进度不触发预约扫描/收件箱清理，后台通知按秒合并。 |
| Android 收件箱 | 原生领取/确认在后台通道执行，文本与种子导入异步串行；Flutter 启动主动领取，后续优先依靠变更通知，保留低频兜底与错误重试。 |
| 磁盘空间 | Rust 对已知大小的 HTTP(S)、WebDAV(S)、FTP(S)、SFTP、SMB 及 HLS 合并提供目标卷预检，可信断点只计剩余量。HLS 预估合并及转封装临时空间。无法读取容量或总量未知时依赖实际写入错误；不是并发容量预留，不代表已覆盖 Torrent 或 Dart 回退。 |

## 已验证

- macOS 主机 Rust 全工作区、带 host FFI 的 Flutter 测试、Flutter analyze、桌面构建与队列/设置测试。浏览器隔离 IPC 回归覆盖导入草稿改源及拒收提示新旧确认，不冒充原生系统分享。
- CLI 本地 HTTP 回归 `node scripts/verify-hls-window.mjs`：普通模式未请求分片；显式快照取 1 片，输出 10,904 字节与媒体夹具相同；模拟超大响应在落盘前拒绝，不需要填满测试磁盘。
- 本机 Debug，CLI `watch --interval-ms 100 --count 4`、同批合成 Torrent 队列、每个任务 160 个文件。计时排除首次快照，包含其后 3 次轮询的固定等待约 300 ms。三次运行的中位数：

| 静止队列 | 基线 | 改后 |
| --- | ---: | ---: |
| 1.47 MiB | 319 ms | 318 ms |
| 15.48 MiB | 388 ms | 395 ms |
| 19.16 MiB | 3,746 ms | 440 ms |

小队列未见明确改善。以上不代表活动队列、正式包或手机帧率。

## Redmi Note 8 Pro 真机验收

2026-12-03，Redmi Note 8 Pro（begonia，Android 16），ADB 序列号 `wsvwypiz7xwslvl7`。仅安装并操作 `dev.fluxdown.mobile.validation`，正式包在验证前后均未安装；未使用 POCO。

| 实际运行项目 | 红米结果 |
| --- | --- |
| 正片选择与直播边界 | Rust 队列经手机回环 HTTP 请求正片并落盘；没有请求关键帧播放列表。没有 ENDLIST 的清单返回失败，且没有请求直播分片。此用例校验路由和字节，不作为媒体解码证据。 |
| 多轨 HLS 媒体 | 通过测试专用 ADB reverse 下载真实音视频分片，选择法语音轨并在红米合并。取回 MP4 为 173,116 字节、2.048 秒，ffprobe 检出 H.264 + AAC，ffmpeg 完整解码无报错。 |
| 分享与队列 | 真实 Android ACTION_SEND，可重新领取同一导入 ID，确认后不再交付；另经分享 URL 自动回填真实新建弹框、确认创建任务，未向正式队列写入数据。 |
| HTTP 与存储 | 两个小文件共 131,072 字节逐字节一致；128 KiB/s 总预算下该用例耗时 2.333 秒。混合备份恢复、种子缓存引用和清理断言通过。 |
| 任务行 Profile | 1 MiB 真实 HTTP 分批传输，卡片显示 3% 到 98% 的多个中间百分比和正速度；完成时间非空、记录路径与表单默认路径一致、落盘字节与源一致。预授权隔离包通知，通过生命周期断言确认整个采样段位于前台；记录 77 个 Flutter 帧，totalSpan P95 为 33.644 ms。单任务、无历史大队列、无优化前同机基线，不据此推算 FPS 或宣称消除卡顿。 |
| 通知和超时 | 修复进度更新反复申请通知权限：首次未授权的对照运行有 12 条重复请求告警，修复后的未预授权同场景运行未再出现。独立 Debug 用例触发系统服务的超时回调，真实传输停止、队列持久化为暂停，未确认超时前不能重启；未等待系统自然耗尽时间额度。 |

首次 Profile 脚本把测试键盘输入的路径当成了落盘路径，未计为通过；最终脚本读取实际表单及完成记录并校验落盘。另一次中途离开前台的样本未用于性能数据。本地日志与手机回传媒体保存在 `output/verification/redmi-20261203/`，前台样本见 `queue-profile-confirmed.log`。

复跑（先确认设备在线；多轨媒体的测试服务见[上轮报告](improvements-20261202.md)）：

```sh
node scripts/verify-android-integration.mjs wsvwypiz7xwslvl7 integration_test/hls_completion_test.dart
node scripts/verify-android-inbox.mjs wsvwypiz7xwslvl7
FLUXDOWN_PROFILE_ALLOW_NOTIFICATIONS=1 node scripts/verify-android-inbox.mjs wsvwypiz7xwslvl7 --queue-profile
node scripts/verify-android-integration.mjs wsvwypiz7xwslvl7 integration_test/background_expiration_test.dart
```

已完成文件重新校验、Android 系统预约与条件执行、Torrent 做种策略、HLS 持续录制仍是独立后续项，本轮未交付。
