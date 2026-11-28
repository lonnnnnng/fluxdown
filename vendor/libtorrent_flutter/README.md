# 移动 libtorrent 插件

来源：原 `libtorrent_flutter` 2.0.1，锁定提交 `9a666923fcac04583e9a0abdacaeef9dc6ab6423`。
上游 Git 地址已不可访问，本副本保存原 Dart API、FFI 桥接源码、GPL-3.0 许可证和 iOS 原生切片。
仅声明 Android/iOS；桌面应用使用 Rust，并不使用此 Flutter 插件。

本地修改：Android 直接引用相邻 `libtorrent_flutter_android` 内已重建并验证的 arm64 16 KB 库；
iOS 直接使用此目录的 XCFramework，平台脚本不再从失效地址下载，也不修改全局 Pub 缓存。
Android 库重建方式见相邻目录 README 与 `scripts/build-android-libtorrent.sh`。

iOS 切片来自上述锁定提交，保留原始字节：

- device arm64 SHA-256：`437e95b743a5a9a83131e67ddaf1f377bc467b09fe644b9ac50a71e961212ea2`
- simulator arm64/x86_64 SHA-256：`2c8ca6a06f5ca9eec433fe7dd7bcd1e650ddfe343b6bf616f2237f875bbde735`

此依赖继续使用原 GPL-3.0 许可证，主仓库许可证不会覆盖它。发行依赖边界见 `docs/third-party-licenses.md`。
