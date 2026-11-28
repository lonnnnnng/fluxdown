# 桌面大队列优化与验证

日期：2026-11-29。实现基于可靠性修复提交 `e0d87f3`。本轮只修改桌面队列读取与渲染；不改变下载引擎、协议行为、应用版本或手机数据，不推送和发布。

## 实现

1. 新增 `list_downloads_delta(cursor)`，按完整任务内容指纹返回变化任务、删除 ID 和必要的顺序信息。服务端只保存最新一份指纹缓存；重启、丢失或过期游标自动返回全量。磁盘快照仍经过原有中断恢复/路径迁移，手动恢复旧备份、同 revision 内容变化也能识别。
2. 前端将已确认快照与乐观 UI 分离。新增、暂停、删除等操作使旧游标失效；操作前发出的旧查询结果不能覆盖新状态。无变化时保留数组与任务对象，变化时仅替换对应任务对象。
3. 同一时刻只有一个列表请求。定时轮询加入在途请求，不持续延长刷新循环；只有操作代次变化才补查。查询耗时超过刷新间隔时，手动队列操作仍能完成。
4. `VirtualTaskList.tsx` 使用 `@tanstack/react-virtual@3.14.28`，动态测量完整文件名造成的行高。保留可见区、六行 overscan 和菜单/焦点锚点，窗口变宽/变窄重新登记尺寸，行间无空隙或重叠。
5. 保留右键、长按、三点菜单、完整名称、状态指标；支持 Tab/方向键/Home/End 跨虚拟窗口导航。菜单关闭恢复原焦点，卸载取消长按计时器。筛选、搜索和统计基于全部任务。

后端缓存位于 `src-tauri/src/queue_snapshot.rs`，前端合并规则位于 `src/queueSnapshot.ts`。旧 `list_downloads` 保留供兼容调用，浏览器无差量 mock 时可回退旧接口。

## 已验证

| 验证 | 结果 |
| --- | --- |
| Rust 桌面测试 | 44 通过、8 外部环境用例跳过；包含快照变更/删除/重排、同版本内容恢复、失效游标、真实存储的中断恢复及旧路径迁移 |
| TypeScript 合并测试 | 2 组通过：无变化保留引用、单项更新、删除/新增/顺序，以及过期/缺失/重复顺序拒绝 |
| 1,000 项浏览器夹具 | 首屏挂载 12 行；全队列计数仍为 1,000；18 项操作与布局检查通过 |
| 窗口宽度 | 1280、980、640 px：完整长名称、相邻行贴合、无横向溢出；菜单打开时改变宽度和滚动后仍恢复焦点 |
| 异步顺序 | 700 ms 查询、300 ms 轮询仍只存在一个在途请求且更新进度；暂停前的慢响应不能撤销暂停；删除后总量同步 |
| Torrent 界面兼容 | 18 项回归通过：菜单进入详情、逐文件进度、旧响应丢弃、暂停停轮询、选中文件打开、二次确认和空选择阻止入队。旧脚本的行内选择/未选文件按钮断言已按现有界面更新 |
| 工程检查 | TypeScript/Vite 构建、ESLint、Rust 格式、diff 空白检查通过 |

本机 Rust 单元夹具中，1,000 项完整任务 JSON 为 506,671 字节，单项进度变化的差量响应为 719 字节，无变化响应小于 300 字节。这里测量序列化后的响应体积，不代表网络带宽或手机实测帧率。新增虚拟库后桌面 JS gzip 约 94.79 KB，原可靠性版本约 83 KB，属于为大列表运行效率增加的依赖成本。

浏览器测试仅在独立会话中注入 `example.invalid` 的界面夹具，不连接 Tauri，不向真实任务队列写入记录，也不将这些 UI 数据当作真实下载证据。原始结果位于本地 `output/verification/desktop-queue-20261129/`；截图位于 `output/playwright/large-queue-*.png`。

## 复跑

```sh
cargo test -p fluxdown-desktop
npm --workspace apps/desktop run test:queue
npm --workspace apps/desktop run lint
npm --workspace apps/desktop run build
```

启动本地桌面 Web 预览，在独立 Playwright CLI 会话打开该地址后执行：

```sh
playwright-cli -s=fluxdown-queue-performance run-code --filename scripts/verify-desktop-large-queue.js
```

虚拟列表接口依据 [TanStack Virtual 官方 API](https://tanstack.com/virtual/latest/docs/api/virtualizer) 及安装版本源码核对；本轮没有改动应用视觉主题。

## 边界

- 后端仍读取和解析完整 JSON，并计算任务内容指纹，属于 O(N)；本轮优化 IPC 传输、前端替换与 DOM 数量，未宣称磁盘读取已变成差量。
- 搜索、状态计数仍扫描完整内存队列；移动端不复用 React 列表，本轮没有修改 Flutter UI。
- 本轮使用本机 Rust 测试和 Chromium 隔离会话，未进行 macOS 原生 WebView、Windows/Linux、Android/iOS 的 GUI 验收，也未运行真实公网下载。
- 后续仍需按职责拆分大入口，并单独推进 HLS 外置音轨合并和存储层读取优化。
