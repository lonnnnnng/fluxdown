# 代码审查修复与验证

日期：2026-11-28。基线：`main@ac18a1f`，版本保持 `1.0.28-alpha.1`。本轮只修复和验证，未提交、推送、发布或安装到手机。

后续状态：修复已提交 `7179bcc`；随后完成红米真机与 macOS 定向运行验收，见 [两端验收报告](android-macos-runtime-review-20261128.md)。下文保留修复阶段的原始验证范围，不把后续结果混入先前记录。

## 修复清单

| 审查项 | 本次实现 | 回归证据 |
| --- | --- | --- |
| R01 HTTP 错误续传 | 检查点绑定来源及最终响应地址摘要、ETag/Last-Modified、长度与本地内容 SHA-256；If-Range、206 范围及 416 实体验证；缺少可信标识时完整下载 | OLD!/NEW!、跨实体、错误范围、同 ETag 不同重定向终点、本地篡改、416 同长度、进程中断尾部 |
| R02 输出文件覆盖 | 按真实输出路径持有系统锁并记录任务所有者；另一任务不能覆盖已有产物。BT 在临时目录准备 metadata，再锁引擎计算的实际文件路径 | 不同 ID 并发/串行同名冲突，单文件/多文件 Torrent 对已有 HTTP 文件的保护；真实 P2P 哈希回归 |
| R03 停滞不能暂停 | HTTP/并行 Range 的请求头和 body 等待均响应取消；连接 15 秒、无数据 30 秒超时 | 4 种停滞组合取消后 1 秒内退出；原有队列暂停/恢复测试 |
| R04 Git 插件不可达 | `vendor/libtorrent_flutter` 保存锁定提交的移动插件、GPL 许可证和 iOS 库；Android 复用已重建 16 KB 库；CI 固定 Flutter 3.41.9 | 全新 PUB_CACHE 的 `pub get --enforce-lockfile` 成功，Android 构建、本地 iOS 切片检查 |
| R05 新建弹框锁死/半任务 | catch/finally 恢复可操作状态，弹框内安全错误；持久化成功后发布任务，失败删除可能已导入的 native 记录 | 弹框错误后再次提交/关闭；保存失败不进入内存及后续保存 |
| R06 私钥 SFTP 错派 | Flutter 按本轮凭据构造 taskIds 允许集合；Rust 只领取集合内任务，后加入任务另轮处理 | 真实 HTTP 走 Rust，私钥 SFTP 由可控 Dart 替身接收；不是实网私钥握手验收 |
| R07 重下绕过并发 | 所有单任务入口传并发设置；核心锁内领取；重下先保存 restart_pending，取得槽位并清理后才开始 | 容量 1 时重下等待、旧内容保留、释放槽位后完整重下；原有重试等待容量 |
| R08 HLS 重定向 | 每级 playlist 使用最终响应地址解析分片/KEY/MAP，输出命名继续取原始链接/显式名称 | master 和 media 两级重定向及真实 fMP4 落盘 |
| R09 多 MAP 忽略 | 当前只支持单初始化段；参数切换明确失败，不发布错误视频 | 两个不同 MAP 的播放列表拒绝且没有最终 MP4；未实现多 MAP 转封装 |
| R10 迟到 SHA 覆盖状态 | 控制器执行代次贯穿进度、凭据、校验和结果写回；校验可取消 | SHA 期间暂停/重置/删除，迟到凭据失败仍保持暂停 |
| R11 canonical 导入重复 | 同时识别 id/taskId/task_id；冲突别名拒绝 | canonical id 两次 upsert 仍只有一个任务 |
| R12 旧 HLS 清晰度 | 改链接时清掉旧 variant 编号 | TypeScript 编译、前端构建；未做本轮 GUI 点击验收 |
| R13 分享/属性入口丢失 | 恢复真实长按菜单项及回调 | Widget 从当前卡片入口点击并核对回调 |
| R14 版本写死 | Android PackageInfo、iOS Bundle 读取安装版本，设置和更新检查共享；读取失败显示未知并阻止错误比较 | MethodChannel 版本注入、更新比较；未声称本轮 iPhone 运行通过 |

附带收口：重下标记可持久化，清理不再由 UI 在排队后异步执行；Dart 重下会清理对应 HLS 分片缓存，清理失败显示任务错误。移动 HLS 收尾遇已有同名 MP4 时拒绝覆盖并保留原始文件。

## 验证结果

- Rust 工作区：229 通过，8 项依赖外部服务的桌面测试跳过（core 136、CLI 41、desktop 38、FFI 14）。
- Flutter 加载本轮 host Rust FFI：135 通过，2 项依赖 `FLUXDOWN_FIXTURE_BASE` 的 SFTP/HLS 平台集成测试跳过。实际覆盖 HTTP 下载、暂停、重建控制器、Range 恢复及字节一致性。
- Flutter analyze 无问题；桌面 TypeScript/Vite 构建和 ESLint 通过；Rust 格式检查、diff 检查通过。
- 全新空 Pub 缓存解析已通过；本地 iOS device/simulator 库检查和许可证清单检查通过。
- 最终 Android arm64 Debug APK 构建通过，10 个原生库的 ELF 与 ZIP 16 KB 对齐全部通过；没有安装手机。APK SHA-256：`a3f63942aaa49e02f44f77c45a9eda7f1d07ec187bbb50413a198f7174bf942d`。同步重编的 Rust Android `.so` SHA-256：`ef935c927fc2dcd467485e5653fae03a31e4db6219fe6875f1fa09b76308a7f5`。
- iOS `pod install --no-repo-update` 通过并更新插件锁文件。首次因独立 Flutter SDK 缺少 iOS engine 缓存失败，`flutter precache --ios` 后通过。这里只验证依赖集成，未执行完整 iOS App 构建或运行。
- 本地真实 P2P：Torrent、Magnet 单文件及多文件选择，分别经 direct download 和 queue 执行，共六条路径完成；未选文件没有有效内容，最终 SHA-256 与做种源一致。

P2P 文件摘要：单文件 `a40673900248536479693b16710628925f18643bf01b20208da668b9ad101b24`；选中文件 `4b640d85ab3ba30fd02c9fc9db4a8928f416322ad27022ea58a65aaee68a4df2`。
本轮 fixture 在独立临时目录，验证后停止 Tracker/Transmission，保留原始 JSON/日志。没有使用手机或用户的真实队列。

## 行为边界与后续

- HTTP 无 ETag/Last-Modified 的来源仍可下载，但不能仅靠长度安全续传或并发拼接；会使用完整单连接下载。断点会按秒登记，恢复先校验已登记前缀再丢弃未登记尾部。首次升级遇旧版无检查点文件会重新下载。
- 输出所有者记录属于下载状态，勿在任务运行中手动清理。不同任务保存同名文件会失败并提示修改名称/目录；同一个任务暂停、继续和重下仍可使用原路径。Torrent 会保护引擎可能创建的所有文件，包括未选项的空占位路径。
- 多 MAP 仍属于显式不支持，不把“能识别并拒绝错误产物”写成已实现多 MAP 合并。
- 本轮没有重做真机全协议、GUI 全流程、Windows/Linux/iPhone、16 KB 内核运行或 Release 分发验收。原有列表响应乱序和时间戳仲裁属于审查报告另列的后续风险，未在本轮扩成全局 revision 重构。
