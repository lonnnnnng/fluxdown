# Android libtorrent 16 KB 构建

原 Flutter 插件 `libtorrent_flutter 2.0.1` 的 arm64 预编译库使用 4 KB ELF 加载段，导致 Android 启动兼容性警告。本目录以相同桥接代码和 libtorrent 版本重新链接，保持 Dart C ABI 不变，仅替换 Android arm64 输入，不修改全局 Pub 缓存或 iOS 库。

## 来源

| 组件 | 固定来源 |
| --- | --- |
| 桥接 `src/torrent_bridge.cpp` / `.h` | `https://github.com/ayman708-UX/libtorrent_flutter`，锁定提交 `9a666923fcac04583e9a0abdacaeef9dc6ab6423`，从本机已缓存的 checkout 原样保留；2026-11-28 上游仓库访问返回 404 |
| libtorrent | v2.0.11，`9d7443f467147d1784fb7516d2a882db1abb5a8b` |
| OpenSSL | 3.2.1，`a7e992847de83aa36be0c399c89db3fb827b0be2` |
| Boost | 1.84.0，官方归档 SHA-256 `a5800f405508f5df8114558ca9855d2640a2de8f0445f051fa1c7c3383045724` |
| 构建工具 | NDK 28.2.13676358、CMake 3.22.1、Android API 24、`c++_static` |

桥接源文件 SHA-256：

- `.cpp`：`0116c5683e7c919790fe77d9572bb7a67b5bcd5092a0877095095e6428b80ec6`
- `.h`：`c6df2f4f282343986d06dfb74771bdbe3b7342d26d28f5e200061bd5f43d9467`

原库 SHA-256：`31bb470a3a7de165295ee55213626eba1a79f7be0c77392ec724e7c4f512ec20`。
本次重建库 SHA-256：`d5e6cd8bdfd14c9d74586d0857dbeab768de1a519b99b8a6cb8ddc711272afc0`。

## 重建与使用

仓库根目录执行 `bash scripts/build-android-libtorrent.sh`。脚本下载固定源码、构建静态依赖、链接并 strip 共享库，校验 ELF 后写入 `arm64-v8a/liblibtorrent_flutter.so`。默认中间目录为 `target/android-libtorrent-16kb`。可用 `ANDROID_NDK_HOME`、`CMAKE_BIN`、`NINJA_BIN`、`FLUXDOWN_NATIVE_BUILD_DIR`、`FLUXDOWN_BUILD_JOBS` 指定本机构建环境。

普通 Flutter 构建无需重新下载 C++ 依赖，`apps/mobile/android/libtorrent-16kb.gradle` 将插件 JNI 输入切换至此目录，预构建检查不对齐时直接失败。最终 APK/AAB 仍须运行 `scripts/verify-android-16kb.py`：AAB 只验证 ELF，APK 额外验证未压缩 `.so` 的 ZIP 数据偏移。

没有修改 ELF 头部伪造对齐，也没有用 `pageSizeCompat` 或系统设置隐藏警告。

## 许可证

桥接保留上游 GPLv3 [LICENSE](LICENSE)。本次静态链接依赖的原始许可证保存在 [licenses](licenses/)：libtorrent、OpenSSL、Boost、try_signal。它们的许可证不被项目根目录 MIT 许可证替代。Android NDK 的 libc++/libc++abi 通告同时保留。完整 Flutter 依赖的许可义务仍见 [第三方清单](../../docs/third-party-licenses.md)。
