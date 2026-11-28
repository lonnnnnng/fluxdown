# FluxDown FlClash 风格 UI/UX

日期：2026-11-28。范围：原 FluxDown Flutter Android/iOS 共享界面与 React/Tauri 桌面界面。基线 `587df95`，本轮改动纳入主线源码，尚未发布，不修改独立 KDown。

## 设计约定

参考 `app-style-design` 的 FlClash 原版 Flutter / Prism 风格包（FlClash `be847366`、Prism `63450c0`）。采用其实色层级、胶囊导航和分组布局；蓝色为操作色，非原版截图像素还原。保留 FluxDown 品牌及下载业务，使用系统字体、常规字重、零额外字距，玻璃关闭。

| 角色 | 浅色 | 深色 |
| --- | --- | --- |
| 页面 | `#F2F3F7` | `#111214` |
| 内容表面 | `#FCFCFE` | `#1D1E22` |
| 内部区块/输入 | `#E9EBF1`，桌面 `#ECEEF3` | `#292A30` |
| 主文字 | `#1C1D22` | `#F4F4F6` |
| 主操作 | `#0066CC` | `#9BC2FF` |
| 选中背景 | `#E3EDFF` | `#263C5B` |

页面标题 24、任务名/表单正文 14、辅助内容 11–13；分组圆角 24、面板 28、输入 14–16、导航胶囊。Flutter 使用普通圆角近似，并未实现 Prism 的精确连续超椭圆或液滴形变。动效主要为 200–300ms 的选中移动、淡入与小幅位移；尊重减少动画设置，没有声明帧率性能结果。

## 已落地

- 移动端：系统浅深色主题；悬浮双入口 Dock；安全区内居中图文与连续选中块；固定顶部状态筛选；完整任务名称、真实整行进度与状态指标；设置分为存储、下载、安全与应用；菜单、资源选择、详情、更新等共享主题。
- 新建面板：五行链接输入，标题栏剪贴板/扫码/关闭，自动文件名，存储容量，HLS 条件选项；凭据与 SHA-256 收入“更多选项”；正文滚动、提交固定在底部，取消/失败保留正确层级。
- 移动 Torrent/Magnet 准备期间可关闭面板，迟到结果不会创建任务；开始实际入队后暂时锁定关闭。退出准备不等于中止底层 metadata 网络调用，现有有界请求仍会自行收尾。
- 桌面端：主导航保留任务和设置，任务状态筛选移至列表上方；统计简化为三项；设置六个分类保留业务能力；字段和菜单统一深浅色；完整文件名可换行，已完成显示完成时间而非速度，进度百分比不再重复。
- 桌面交互：新建错误在原面板显示，异步提交锁定字段并防止重复入队；二层文件选择关闭恢复父面板焦点；新建/文件选择/任务菜单支持 Escape 与 Tab 焦点约束；任务菜单靠近来源，窗口缩放时重新约束位置。

## 验证

| 项目 | 本轮结果 |
| --- | --- |
| Flutter UI 测试 | 24 项通过：导航、参数、扫码/剪贴板回填、文件选择、取消不入队、任务状态、长名称/长移交信息、浅深色、360dp 与 1.3/1.4 倍字体、键盘避让 |
| Flutter 全套 | 104 项通过、19 项按原有条件跳过；跳过项未算通过 |
| Flutter analyze | UI 文件无错误；原 `download_controller.dart` 有 1 处既存花括号风格提示 |
| Android Release | arm64 split APK 构建并覆盖安装到红米 Note 8 Pro `wsvwypiz7xwslvl7`，实际 versionCode 2029；包内 10 个原生库 16 KB 检查通过 |
| 红米真运行 | 浅深色任务/设置/新建面板截图；通过实际界面 HTTP 下载仓库 `128x128.png`，1731 B，自动命名与已完成大小一致；升级后记录保留。此项未独立读取手机文件做 SHA-256 |
| 桌面构建 | TypeScript/Vite、ESLint、macOS 原生二进制构建通过 |
| 桌面浏览器 | 1280/980 宽、浅深色，共四组布局/表单/六分类验证通过；空链接原位错误、自动命名、手改名保留、Tab 与 Escape 通过；不创建预览任务 |
| macOS 真运行 | 独立 XDG 队列经界面创建并完成 HTTP 下载，31 B、SHA-256 一致；原生任务/设置/新建/菜单截图，菜单缩至 980×680 后仍在窗口内 |

macOS GUI 脚本已改为按可访问名称定位，不再依赖旧固定分组索引，并支持展开“更多选项”后填写 SHA-256。前两次测试失败于旧 AX 定位，第三次真实下载通过，未把定位失败写成业务通过。

本轮未重跑全协议发行验收、未做 iOS/Windows/Linux 真运行，也未测 GPU 或长期后台性能。没有向用户队列注入模拟任务；截图中的 Android 文件及 macOS 测试任务来自真实 HTTP 传输。手机系统明暗设置恢复为本轮开始时的深色。

## 截图

| Android 浅色 | Android 深色 |
| --- | --- |
| ![任务](artifacts/flclash-ui-20261128/android-queue-light.png) | ![任务](artifacts/flclash-ui-20261128/android-queue-dark.png) |
| ![设置](artifacts/flclash-ui-20261128/android-settings-light.png) | ![设置](artifacts/flclash-ui-20261128/android-settings-dark.png) |

[Android 新建](artifacts/flclash-ui-20261128/android-new-light.png) · [macOS 任务](artifacts/flclash-ui-20261128/macos-native-queue.png) · [macOS 设置](artifacts/flclash-ui-20261128/macos-native-settings.png) · [macOS 新建](artifacts/flclash-ui-20261128/macos-native-new.png) · [macOS 窄窗菜单](artifacts/flclash-ui-20261128/macos-native-menu-narrow.png) · [桌面浏览器深色新建](artifacts/flclash-ui-20261128/new-dark-1280.png)。

真实桌面下载结果见 [JSON](artifacts/flclash-ui-20261128/macos-http-result.json)。本地详细日志位于 `artifacts/flclash-ui-20261128/`；浏览器布局截图位于 `output/playwright/`，浏览器预览不具备真实下载后端。
