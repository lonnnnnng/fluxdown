# 1.0.29 后续审查与修复

日期：2026-11-29。基线：`main@25cbc34`。本轮先审查，再按用户授权实施；保持版本号不变，没有推送、触发流水线或发布新版本，也没有修改手机已安装应用及用户下载队列。

## 修复清单

| 问题 | 处理 | 验证口径 |
| --- | --- | --- |
| SMB 尾部斜线使保护路径与实际文件不一致 | 输出锁使用 SMB 解析后的真实文件名 | 修复前哨兵保护用例失败，修复后通过；没有把这个路径测试称为真实 SMB 服务验收 |
| SMB 握手与 READ 停滞不能暂停 | 各网络阶段复用取消及 30 秒空闲超时 | 本地 TCP 接受后不回应 SMB 握手，取消在 2 秒期限内返回；旧代码超时 |
| Dart SMB 直接截断最终文件 | 先取得统一输出锁，下载到独立暂存，完整性通过后原子发布；连接/流读取接入取消 | 同名哨兵在联网前被拒绝，旧内容保持不变 |
| Torrent 恢复未检查硬链接 | 引擎写入前检查目标句柄，并拒绝硬链接/非普通文件 | 先建立同任务归属再替换为硬链接，重新领取失败且另一端内容不变 |
| Rust/Dart 凭据注入导致归属不同 | Dart 运行期携带原始来源，归属不使用临时密码；远程 Torrent 同样使用注入前来源 | 同任务两次更换临时密码仍可使用自己的文件，字段不写 JSON |
| Rust/Dart 输出锁不互通 | Unix 都使用非阻塞 flock；身份检查/更新放在锁内 | 跨 isolate 竞争被拒绝，真实 Rust FFI 在 Dart 持锁时失败且哨兵保持不变；本轮未在 Windows 运行 Flutter |
| HLS 平台收尾释放了 MP4 保护 | 转封装、SHA 校验、最终发布全程持有统一 MP4 归属锁 | 阻塞转封装时另一任务不能领取同名 MP4；无归属旧文件不被覆盖 |
| Android 目录选择仅保存路径 | 保存前验证可写；必要时请求用户在系统页授权共享存储，再次验证，失败保留旧设置 | 目录探针测试、Android 构建通过；本轮没有进行新权限弹框真机操作 |
| iOS 外部目录无沙盒授权恢复 | 原生目录选择器保留 security scope/bookmark，启动恢复授权，作用域释放成对处理 | 真实 iOS SDK Swift 类型检查通过；iCloud/provider 真机与完整 app 构建尚未通过本轮验收 |
| 同源认证 HLS 子资源丢失 Basic Auth | 最终播放列表地址及同源子资源恢复 userinfo，跨 origin 不传播 | 旧代码分片 401，新代码下载成功；跨域/HTTPS→HTTP 不传播认证 |
| HLS 旧缓存缺少远端身份 | 缓存保存强 ETag/最终地址摘要；恢复 HEAD 核验；不可信或加密片重新 GET | 改变实体后得到新正文；HEAD 断连退回 GET；可信 ETag 可以复用本地正文 |
| 失败终态覆盖已保存进度 | 失败提交合并锁内最新字节和总量 | 旧实现 `64/128` 回到 `0/未知`，修复后保持 `64/128` |
| 失败重试的检查写入竞态 | Failed→Queued 改用锁内条件 transition | 使用现有原子转换路径，保留其他执行器已经产生的状态 |
| 空字节队列被当作新库 | 已有空文件按损坏报错，读/新增不覆盖它 | 原实现 list/enqueue 成功；现实现均报错且文件原样保留 |
| FFI 错误文件编号变成全选 | 拒绝负数、字符串、小数和非数组；保留历史 null/空数组兼容语义 | Rust FFI 参数测试及真实 Flutter FFI 回归通过 |
| 桌面 HLS 打开同名旧 MP4 | 全协议优先使用 `completed_output_path`，旧 TS 任务尊重保留 TS 设置 | TS/MP4 同时存在时定位正确文件，越界路径退回保存目录 |
| 桌面首次读库错误显示空列表且不恢复 | 保留可信列表、显示错误、空队列也重试，成功后清除错误 | 隔离浏览器第一次失败/第二次成功通过 |
| 迟到暂停响应覆盖较新的开始 | 每任务操作代次淘汰旧响应 | 暂扣暂停响应、读取 paused、重新开始后释放旧响应，保持 running |
| 安装器启动失败仍退出桌面应用 | 在阻塞工作线程确认系统打开结果后才安排退出，错误保留应用 | Rust 编译/测试通过；未启动真实安装器或执行应用升级 |

## 优化与边界

- 进度通道改成只保留最新值的 `watch`，移除写入前重复整库读取，慢盘不再积累无界网络块进度。持久化节流仍保留最后一份进度。磁盘 JSON 读取本身仍为 O(N)，没有改成数据库。
- HLS 分片 metadata 改为索引定位，首个分片错误及时结束其余工作；保留已确认缓存。没有共享不同密钥声明的内容缓存，避免同 URI 密钥轮换被误复用。
- 更新弹框增加 modal 语义、初始焦点、Tab 圈定和 Escape 关闭；所有关闭入口都允许取消。
- 内部发行清单记录源码 SHA、workflow run/attempt，并作为 Actions Artifact 保留。公开附件清单与无文件校验表格策略不变；本轮未触发 CI。
- `d723961` 的 Dart TS 封装先使用可取消 isolate 和 **64 MiB** 整片限制，超限保留 TS 与待收尾状态；当时 66 MiB 本地传输测试确认文件保留。后续工作树已用磁盘样本暂存、索引外排与逐片写出解除整片大小限制，改为限制异常 PES/轨道内存；最新实现与边界见 [队列与媒体优化](queue-media-optimization-20261129.md)。Android 正式收尾仍优先原生流式封装。
- iOS 后台到期通知 Flutter 停止调度并持久化暂停；系统直接杀进程时仍依赖启动恢复，不能承诺后台永久存活。本轮测试覆盖通道回调，不代表后台存活真机验收。
- Android 共享目录采用用户授权的 all-files access，以适配直接路径写入的 Rust 引擎；不自动授权，也不绕过 `Android/data` 等系统限制。默认私有目录不需要该权限。当前 GitHub APK 分发可使用这条流程，未来应用商店分发需要单独评估权限政策或改造 SAF 输出适配器。

## 复跑与证据

最终结果：

- Rust workspace **257 通过，8 项既有外部环境测试跳过**（CLI 4 + 集成 37 + core 155 + desktop 45 + FFI 16）。
- Flutter 完整回归 **157 通过，无环境跳过**；最后新增的真实跨引擎锁验证所在专项 **9/9 通过**，其中 8 项与前述全量重复，不能将两组数量直接相加。
- Flutter analyze、桌面 TypeScript/Vite/ESLint、2 项队列合并测试、25 项发布配置/附件策略测试通过。
- 隔离浏览器错误恢复 6 项、大队列 18 项通过。
- Android arm64 Rust Release 库与 Debug APK 构建通过，APK 原生库 ELF/ZIP 16 KB 对齐检查通过；本轮没有安装真机。
- iOS AppDelegate 真实 SDK 类型检查通过；完整 iOS app 构建被本机平台环境阻断，目录 provider/后台到期真运行待验证。

5 项基线回归先失败后修复：SMB 路径保护、SMB 停滞取消、认证 HLS、失败进度和空队列。日志为 `/tmp/fluxdown-review29-baseline2.log`。

```sh
cargo test -p fluxdown-core -p fluxdown-ffi --lib
cargo test -p fluxdown-desktop
npm --workspace apps/desktop run test:queue
npm --workspace apps/desktop run lint
npm --workspace apps/desktop run build
npm run verify:ci-config
```

Flutter 使用项目固定 3.41.9，先构建 host FFI，再在 `apps/mobile` 执行 analyze/test。完整回归显式传入 `FLUXDOWN_FFI_TEST_LIBRARY` 和 `scripts/mobile-mainline-fixture.py` 的 `FLUXDOWN_FIXTURE_BASE`，实际覆盖主机 HTTP/Range、SFTP 指纹、HLS 转封装及旧队列迁移；不把这些写成手机真机结果。

浏览器使用独立 Playwright 会话和 `example.invalid` IPC 夹具，`scripts/verify-desktop-recovery.js` 验证 6 项错误恢复/操作顺序/更新弹框行为；`scripts/verify-desktop-large-queue.js` 验证 18 项大列表行为。夹具不连接 Tauri、不写真实任务队列。

本地构建包括 Android arm64 Rust 库、Debug APK；Swift 使用 Xcode 的 iOS 18.2 SDK 和实际 Flutter framework 完成 typecheck。`flutter build ios --simulator --no-codesign` 因 Xcode 报 `iOS 18.2 is not installed` / 无可用目标失败，SDK 头文件可用不等于模拟器平台就绪；未下载新平台或修改全局 Xcode 设置。

原始日志：`/tmp/fluxdown-review29-*.log`；独立服务及测试数据：`artifacts/review-1.0.29/`；浏览器截图沿用 `output/playwright/`。

平台接口依据本机 SDK 与官方正文核对：[Android all-files access](https://developer.android.com/training/data-storage/manage-all-files)、[Apple security-scoped access](https://developer.apple.com/documentation/foundation/url/startaccessingsecurityscopedresource())。临时服务和独立浏览器会话在验证后停止。
