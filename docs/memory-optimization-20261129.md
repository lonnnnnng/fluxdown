# 内存排查与优化

日期：2026-11-29。代码基线：`main` / `59c2562`（1.0.31）。本轮反馈暂未明确平台、任务规模及数值，因此按共享 Rust 引擎、Flutter、桌面队列分别检查，不能将源码热点直接认定为反馈现场的根因。

## 已完成的优化

| 范围 | 原问题 | 当前行为 |
| --- | --- | --- |
| Rust HLS | 明文复制下载缓冲，AES 同时保留密文和明文；异步 `fs::write` 再复制整片 | 明文转移所有权；AES 就地解密；使用有界文件写缓冲，写完后尽早释放载荷 |
| Rust 调度与暂停 | 每轮扫描复制所有任务及文件清单，取消观察者也复制完整任务 | 扫描只取 ID/状态；有空槽时仅取仍排队的完整任务；暂停观察只取状态 |
| 持续队列报告 | 下载过程中累积所有已结束任务及 metadata，GUI 又持有自己的任务列表 | GUI 只保留运行统计；任务详情仍在 store，CLI 与旧 FFI 缺省保留完整报告 |
| Flutter 写回缓存 | 每个任务长期驻留一份完整 JSON，删除后未清除 | 保留 64 字符 SHA-256；删除成功及完整读取后清扫失效 ID |
| Dart Torrent 回退 | 慢持久化时，每次回调追加 Future 并持有旧状态 | 最多一个执行中、一个待处理快照；普通进度合并，完成/错误优先，结束后丢弃待处理项 |
| Dart HLS 回退 | 明文重复构造 Uint8List，恢复时读取整片缓存 | 复用现有字节；非空缓存只读长度 |
| 桌面列表指纹 | 每任务生成一份完整 JSON Vec 后再 SHA-256 | JSON 流式写入摘要，仍比较完整内容 |

没有调整用户并发数、线程数、限速和下载内容，也没有缩减文件清单。HLS 既有 32 MiB 单片上限、128 MiB 全局载荷预算保持不变。

## 内存实测

环境：macOS Apple Silicon，Rust Release 独立进程，`/usr/bin/time -l` 的 maximum resident set size；单位统一为 MiB（1024² 字节）。每组测三次取中位数。基准使用独立本地资源及队列，不访问用户任务。

### HLS 传输

四个 24 MiB 明文分片，共 96 MiB；线程设置 16，保留 TS，不执行转封装。改前在修改前构建的 1.0.31 CLI 上采集，改后重新编译 CLI。合成字节用于测传输/缓存/合并内存，**不是可播放视频验收**。

| 指标 | 改前 | 改后 |
| --- | --- | --- |
| 三次峰值 RSS（字节） | 215760896 / 214614016 / 203341824 | 130400256 / 121503744 / 96763904 |
| 峰值 RSS 中位数 | 204.67 MiB | 115.88 MiB |
| 相对下降 | — | 43.4% |
| 产物大小 | 100663296 字节 | 100663296 字节 |

全部产物 SHA-256 均为 `5a310b10d915ba9166406006738169f7e56e1e6525cc8ee0a2e608f013c49d57`。耗时分别为 0.655/0.570/0.555 秒与 1.560/0.518/0.515 秒，存在调度/首次运行波动，本轮不据此声称吞吐提升。

重现：先在旧版记录结果，再构建新版记录到另一文件，避免覆盖改前证据。

```sh
cargo build --locked --release -p fluxdown-cli
python3 scripts/benchmark-download-memory.py \
  --binary target/release/fluxdown --report artifacts/memory/hls.json
```

### 大文件清单的调度扫描

100 个任务，每个 1000 个文件，总计 10 万条文件记录，队列 JSON 为 10723301 字节。夹具在独立准备进程创建，测量进程连续读取 30 次。使用同一 Release benchmark 二进制，分别走原完整 `list()` 与新的轻量 `scheduling_snapshot()`，不是完整 App 的版本对比。

| 指标 | 完整扫描 | 轻量扫描 |
| --- | --- | --- |
| 三次峰值 RSS（字节） | 97533952 / 115359744 / 104677376 | 38584320 / 38912000 / 38928384 |
| 峰值 RSS 中位数 | 99.83 MiB | 37.11 MiB |
| 相对下降 | — | 62.8% |

```sh
cargo build --locked --release -p fluxdown-core --example store_memory_benchmark
# 作者: long。prepare 要求目标不存在，避免误覆盖用户队列；该示例不发起网络下载。
target/release/examples/store_memory_benchmark prepare /tmp/fluxdown-memory-queue.json
/usr/bin/time -l target/release/examples/store_memory_benchmark full /tmp/fluxdown-memory-queue.json
/usr/bin/time -l target/release/examples/store_memory_benchmark light /tmp/fluxdown-memory-queue.json
```

原始本地证据：`artifacts/memory-20261129/hls-before.json`、`hls-after.json`、`store-full*.txt`、`store-light*.txt`。报告保留关键数值，原始运行目录不作为发布资产。

## 回归与验证范围

- Rust workspace：272 通过，8 个需要独立外部服务的测试未运行。覆盖 HLS AES/MAP/Range/重定向/缓存与暂停、HTTP/FTP/WebDAV、任务删除、并发、轻报告及 FFI。新增验证明文与 AES 复用同一缓冲、外部等长同 mtime 暂停后不再作为排队候选、删除/损坏不回退旧快照。
- Flutter 主机测试：172 通过，2 个需要 `FLUXDOWN_FIXTURE_BASE` 的服务夹具测试跳过；使用本次构建的 host FFI。覆盖大文件清单去重与删除清扫、同 revision 内容变更、一万次进度合并、错误后继续、terminal 优先及 close 丢弃 pending。
- 最终队列补跑曾误传不存在的 `test/download_controller_test.dart`，命令因文件不存在失败，实际 FFI 用例全部通过；已改为仅执行实际包含控制器用例的 `test/core_ffi_test.dart`，26 项通过。
- Flutter 静态检查、桌面 TypeScript/Vite 构建、ESLint 和队列测试通过。桌面错误/暂停/删除测试改为从 store 核验详情，同时确认轻报告统计不变。
- Android arm64 Rust 库重建并检查 16 KiB ELF 对齐。手机安装、真机整机内存与 Windows/Linux/iOS 内存对比不在本轮结果内。

## 剩余边界与后续重点

1. 上述 RSS 仅对应隔离场景，不代表 Flutter 引擎、WebView/GPU、系统文件缓存和所有协议的总占用。用户现场平台与资源仍待明确，不能宣称“所有内存问题已解决”。
2. 队列仍以 JSON 保存；读取仍核对完整原始字节，大于读取缓存预算时仍需重新解析。写入、GUI 全量列表及 FFI JSON 往返仍可能有较高瞬时分配；Flutter SHA 去重也仍有单次序列化临时内存。进一步优化需在保持跨进程一致性和旧任务兼容的前提下设计分页/增量接口。
3. Torrent 引擎的 Peer 历史、会话异常中止回收、本地种子读取边界仍是候选排查点。本轮没有完成长时间高 Peer 压力或强制中止复现，不将它们写作已确认泄漏。
4. Dart Torrent 回退已测试状态合并器；慢 metadata 选择、取消与原生文件 flush 的组合仍需真机专项验证。正常 Rust Torrent 路径不使用这个 Dart 合并器。

本轮优化及验证记录随代码提交；未发版，也未改变手机已安装应用或用户任务数据。
