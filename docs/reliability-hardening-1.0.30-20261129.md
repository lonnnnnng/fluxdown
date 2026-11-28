# 1.0.30 后续可靠性修复

日期：2026-11-29。审查基线：`main@3f64d7b`。本文描述本地修复与本轮验证，不表示已提交、推送或发布新版本；正式版仍为 1.0.30。

后续交付：修复已提交为 `0c03602`，纳入 1.0.31 发行范围。新增安卓真机与 Mac Release GUI 验收见 [运行报告](runtime-release-1.0.31.md)，下文保留初次主机验证边界。

## 修复清单

| 问题 | 当前处理 | 本轮证据 |
| --- | --- | --- |
| Torrent 子目录链接可将新文件写出保存目录 | 创建每级子目录前核对其父级，拒绝符号链接/Windows 重解析目录；用户选择的根目录仍允许系统别名 | 隔离目录内链接指向外部目录，领取路径失败，外部目录没有新增文件或归属标记；普通嵌套目录仍成功 |
| HTTP 弱身份续传可能拼接旧内容 | Rust/Dart 仅以强 ETag 开启续传和并行 Range；旧 Last-Modified 检查点完整重下 | 相同日期/长度的资源替换后得到完整 `NEW!`，不发送续传范围、不保留旧前缀 |
| 队列文件别名原子写入后分叉 | 读、写、执行锁及原子持久化拒绝最终符号链接；保留原链接及目标文件 | 同一队列的链接别名不能读取、重下或领取执行锁，原任务版本不变 |
| 读库失败后执行残留、观察者未回收 | 错误时取消并等待任务收尾；Drop 守卫同时取消实际传输和独立观察者；短暂错误重试终态提交，持续错误不覆盖损坏 JSON | 慢 HTTP 传输中损坏队列，分别 0.6 秒/2.8 秒后恢复；文件停止增长，执行锁释放，恢复为暂停 |
| 存储恢复后仍需等五分钟 | 本进程未能完成终态提交的任务记为中断；恢复读取后仍核对执行锁，但不等待过期阈值 | 上述 2.8 秒场景超过终态重试窗口，恢复后普通 stale recovery 立即收敛任务 |
| FFI 导入丢失实际产物路径 | 保留 `completedOutputPath`/`completed_output_path`；拒绝越界路径，兼容空相对路径/`.` 表示保存根目录 | 两种命名、嵌套产物路径、根目录、父目录/绝对/Windows 路径校验通过 |
| 续传首个速度样本虚高 | 首次回调仅建立字节基线，后续按新增字节计算速度 | 已有 64 KiB 前缀，服务器不发送后续正文，持久化速度为 0 |
| HLS 清晰度预览无限等待/缓冲 | 连接 15 秒、请求总期限 30 秒，正文限制 8 MiB | 超大声明正文被拒绝；正式下载既有范围/媒体回归通过。前端切换输入尚未增加后端即时取消接口 |
| 隐式 FTPS 缺数据保护协商 | 登录后发送 `PBSZ 0`、`PROT P`；非 TLS 错误不再统一解释为 TLS 会话复用问题 | 本地控制通道核对两条命令顺序和响应；未做本轮隐式 FTPS 真机/真实 TLS 数据传输验收 |
| 桌面设置持久化及密码边界 | 未完成/非法跳板地址不落盘，有效地址去密码；存储失败明确提示并可再次保存 | 残缺 userinfo、IPv6、端口、错误协议不会保存密码；模拟配额失败后重试成功；前端构建和 ESLint 通过 |
| 更新取消与安装器交接竞态 | 代次与交接阶段用原子状态仲裁；进入工作线程后再次领取交接；交接开始后取消返回失败，界面保持安装状态；启动失败释放阶段 | 取消先发生时无法交接，交接先发生时不能声称已取消；未启动真实安装器 |
| Dart TS 多轨混写与损坏输入 | 拒绝同类多 PID 音视频轨、TEI、尾包不完整和有声明长度的截断 PES；明确完整性错误不再被原生回退吞掉，其他编码支持缺口仍保留平台兜底；封装失败保留 TS/失败状态 | 真实双 AAC、多种损坏媒体拒绝发布，已有 MP4 保持不变；下载入口确认 TS 保留；正常 H.264/AAC/B 帧及大媒体内容比对通过 |

主要代码：[安全输出](../crates/fluxdown-core/src/safe_output.rs)、[下载器](../crates/fluxdown-core/src/downloader.rs)、[队列运行器](../crates/fluxdown-core/src/runner.rs)、[存储](../crates/fluxdown-core/src/store.rs)、[FFI](../crates/fluxdown-ffi/src/lib.rs)、[桌面设置持久化](../apps/desktop/src/settingsStorage.ts)、[更新仲裁](../apps/desktop/src-tauri/src/update_control.rs)、[Dart TS 封装](../apps/mobile/lib/src/hls_ts_remuxer.dart)。

## 验证结果

- Rust 工作区：270 项通过，8 项既有外部服务用例未运行（CLI 4、CLI 集成 37、core 165、desktop 47、FFI 17）。补改的队列持续损坏场景及 FFI 路径兼容已单独复跑通过。
- Flutter 完整测试：169 项通过、2 项因外部服务缺失跳过。随后启动隔离 SFTP/HLS 服务，原生队列专项 8/8 通过，其中 6 项重叠、2 项补齐原跳过项，合计覆盖 171 个不同用例。
- 最后细分 TS 完整性错误与普通编码支持缺口后，媒体/输出保护/下载入口专项 83/83 通过，并重新执行 analyze、APK 构建与对齐检查；该组与前述用例重叠，不累加数量。
- 主机真实 FFI 验证包含 HTTP 暂停/恢复、旧队列迁移、混合私钥队列、SFTP 正确/错误/清空指纹及 Rust HLS → Dart MP4 收尾/最终 hash 失败。输出 MP4 经 ffprobe 确认 H.264 + AAC。
- 媒体测试实际生成双音轨、B 帧/AAC、64 MiB 以上 TS；正常产物以 FFmpeg 解码和逐帧摘要比对。4 个旧 HLS 测试已替换掉任意字节加模拟复制的“成功封装”，使用仓库内 [合法 TS 夹具](../apps/mobile/test/fixtures/README.md)。
- 桌面 TypeScript/Vite 构建、ESLint、4 项 Node 队列/设置存储测试通过；Flutter analyze 无问题。
- `cargo clippy --workspace --all-targets` 成功，仍有 10 处既有风格告警，主要为参数数量、复杂类型、嵌套条件及索引循环；严格 `-D warnings` 尚不通过，不标成零告警。
- Android arm64-v8a Rust Release 库已同步到仓库，Debug APK 集成构建通过；原生库与最终 APK 的全部 10 个 ARM64 库 ELF/ZIP 16 KB 对齐检查通过。
- 本轮没有操作手机、运行桌面 GUI、启动安装器或执行发布流水线。构建与主机回归不替代真机、Windows/Linux/iPhone、16 KB 内核或公开 P2P 资源验收。临时 HTTP/SFTP 服务已停止。

### 本地产物与日志

- APK：`apps/mobile/build/app/outputs/flutter-apk/app-debug.apk`，SHA-256 `0033d4009d733a37ea9d13140a3a16ebe73af5fdd0cb25407ab4e7830cc0a3a5`。
- ARM64 FFI：`apps/mobile/android/app/src/main/jniLibs/arm64-v8a/libfluxdown_ffi.so`，SHA-256 `9b4a3223f2b7a49b09eef404c27890135b1cc5eae4eccd2da42c19ca740796a9`。
- Flutter：`/tmp/fluxdown-reliability-flutter-20261129-final.log`。
- 媒体最终补验：`/tmp/fluxdown-reliability-media-final-20261129.log`。
- 本地协议服务专项：`/tmp/fluxdown-reliability-native-fixture-20261129.log`。
- 构建/检查：`/tmp/fluxdown-reliability-android-core-20261129.log`、`/tmp/fluxdown-reliability-apk-20261129.log`、`/tmp/fluxdown-reliability-clippy-20261129.log`。
- HLS 真实产物：`/tmp/fluxdown-reliability-fixture-20261129/evidence/remux-macos.mp4`。以上 `/tmp` 文件仅是本机临时证据。

## 后续优化

1. 合并活动任务的 JSON 进度回写、复用写后快照，继续降低变更队列全量序列化/fsync 和桌面指纹计算成本；本轮没有引入数据库或改持久化格式。
2. HLS 密钥缓存需要按 KEY 声明/轮换代次划分，不能仅按 URI 复用；Dart 回退分片缓存尚需设计可验证的跨尝试复用。
3. 外置音轨与 TS 多轨选择尚未实现；当前是明确拒绝而非混入单轨。继续补 TS 连续计数、CRC、更多编码与分片边界矩阵。
4. 清晰度预览增加请求级取消；已交接更新包增加后续安全清理；桌面多个同时操作改为按任务记录忙碌状态。
5. Torrent 大种子只选少量文件时的全文件句柄/归属开销，以及巨型模块拆分和既有 Clippy 告警，继续作为独立优化处理。

目录检查防止已有目录链接导致误写，不构成对恶意本机进程持续替换目录的沙箱。损坏队列保持原文件；本进程中断提示用于读取恢复，应用重启仍依赖既有启动恢复机制。
