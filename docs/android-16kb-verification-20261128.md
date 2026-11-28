# Android 16 KB 对齐修复与验证

日期：2026-11-28。范围：FluxDown `main` 的 Flutter Android，保留现有主线修复；不涉及独立 KDown。pubspec 版本仍为 `1.0.28-alpha.1+29`；arm64 split APK 实际 `versionCode=2029`，`versionName=1.0.28-alpha.1`。修复已纳入主线提交 `587df95`，尚未发布。

## 结论

Android 启动对齐警告已修复。原包内唯一不符合 16 KB ELF 对齐的是 `liblibtorrent_flutter.so`，不是 Flutter、Rust 或全部系统列出的库。用同版本 libtorrent 与桥接源码重新编译后，Debug/Release APK 的 ELF 和 ZIP 对齐、AAB 的 ELF 检查均通过。红米普通 Debug 与 Release 冷启动无警告，`pageSizeCompat` 从 `4` 变为 `0`。

设备：Redmi Note 8 Pro，`wsvwypiz7xwslvl7`，系统页大小 `4096`。**尚未验证 16 KB 内核设备**，不将静态对齐和 4 KB 真机通过宣称为全设备运行验收。

## 根因与修改

- 旧 `libtorrent_flutter 2.0.1` 缓存中的 arm64 `.so` 有四个 `PT_LOAD` 段，`p_align` 均为 `0x1000`，其中三段的文件偏移与虚拟地址也不满足 16 KB 同余。仅修改 ELF 头或重新 zipalign 不能修复。
- 旧 Debug APK 的其余九个原生库均符合 ELF 对齐，所有未压缩 `.so` 的 ZIP 数据偏移也通过 `zipalign -P 16`。系统提示中的“未知错误”不是逐库确诊。
- 将原桥接代码与许可证保存在 `vendor/libtorrent_flutter_android`，固定 libtorrent 2.0.11、Boost 1.84.0、OpenSSL 3.2.1，以 NDK 28.2.13676358 源码重链。显式设置最大/公共页大小为 16384，继承 libtorrent CMake target 的 ABI 配置。
- Gradle 仅替换 Android 插件的 JNI 输入目录，并在 `preBuild` 检查新库；不修改 Pub 全局缓存、Dart API、iOS 库或系统警告策略。新旧 29 个 `lt_` 导出接口完全一致。
- npm Android 构建入口与手动 CI 增加最终 APK/AAB 对齐检查。CI 仍只手动触发，未运行远端流水线。

完整源码、固定版本、许可证及重建方式见 [vendor 说明](../vendor/libtorrent_flutter_android/README.md)。Android 官方依据：[支持 16 KB 页面大小](https://developer.android.com/guide/practices/page-sizes)。

## 验证结果

| 验证项 | 结果 |
| --- | --- |
| 旧 Debug APK | 10 个库中仅 libtorrent ELF 失败；ZIP 对齐通过 |
| 新桥接库 | 三个 `PT_LOAD` 均为 `0x4000`，偏移/地址同余通过；无额外非系统动态库依赖 |
| 新 Debug APK | 10/10 库 ELF 及 ZIP 对齐通过，SDK zipalign 通过 |
| 新 Release arm64 APK | 10/10 库 ELF 及 ZIP 对齐通过，SDK zipalign 通过；红米覆盖安装、普通冷启动通过 |
| 新 Release AAB | 10/10 库 ELF 对齐通过；AAB 本身不是安装 ZIP，本轮未做 bundletool 派生 APK 运行 |
| 原生库真机集成 | 2/2：直接调用 libtorrent 的 Torrent 与 Magnet，不走默认 Rust 队列 |
| 静态检查 | 新 Dart 集成测试 analyze 通过；对齐检查器 6/6 测试；CI 配置/产物脚本 25/25 测试 |

原生库两项测试均通过 LAN Tracker 发现真实 Transmission 做种器：取得两文件 metadata，只选 `a-selected.bin`（2,097,152 B）；传输 32,768 B 后暂停，字节数稳定，继续后完成；`b-skipped.bin` 没有非零内容落盘。完成文件 SHA-256 均为 `91d3beb88a9b2f778a6c44a1c53b63d3c79931845a9aef84b3fb414610bd1938`。

这些下载测试使用 Debug 集成测试 APK，最终普通 Release APK 额外完成了安装和启动检查；不将其称为全协议 Release 验收。临时文件位于测试专用目录，未向用户任务列表注入样例任务。测试服务器已停止，手机已恢复普通 Release 应用。

## 复现

本机使用独立 Flutter 3.41.9 / Dart 3.11.5，与现有锁文件和 AGP 8.11.1 一致；全局 Flutter 3.50 与当前 AGP 的不兼容另见 [构建文档](build-release.md)。

```sh
bash scripts/build-android-libtorrent.sh
python3 scripts/test-android-16kb.py
# 在 apps/mobile 使用兼容 Flutter SDK 构建：
flutter build apk --debug --target-platform android-arm64
flutter build apk --release --split-per-abi --target-platform android-arm64 --split-debug-info=build/symbols/android
flutter build appbundle --release --split-debug-info=build/symbols/android
```

最终检查命令见 [构建文档](build-release.md#移动端-rust-ffi)。P2P 复现需要本机 `transmission-create`、`transmission-show`、`transmission-daemon`、`transmission-remote`，启动 `python3 scripts/mobile-libtorrent-fixture.py --host <手机可达的电脑LAN地址> --directory <本次测试目录>`；其输出为动态端口的 fixture URL。然后在 `apps/mobile` 执行：

```sh
flutter test integration_test/libtorrent_native_test.dart -d <目标serial> \
  --dart-define=FLUXDOWN_LIBTORRENT_FIXTURE=<fixture URL>
```

测试服务仅用于受控验收，不代表公网资源可用性；结束后停止本次 fixture，安装普通应用。

## 证据

- [修复前逐库检查](artifacts/android-16kb-20261128/before.json)
- [Debug 逐库检查](artifacts/android-16kb-20261128/debug.json)
- [Release APK 逐库检查](artifacts/android-16kb-20261128/release.json)
- [AAB 逐库检查](artifacts/android-16kb-20261128/bundle.json)
- [真实 Torrent/Magnet 集成日志](artifacts/android-16kb-20261128/native-integration.txt)
- [安装后系统包信息](artifacts/android-16kb-20261128/device-package.txt)
- [Release 普通启动截图](artifacts/android-16kb-20261128/release-home.png)

新 Release APK SHA-256：`8c1e29a45c8c0eca520627f16a642b442a5ff774c5c35a12f90a51162360467a`。

剩余边界：16 KB 内核实际运行、AAB 派生 APK、全协议 Release、长时间后台和 iOS/Windows/Linux 本轮未测试。
