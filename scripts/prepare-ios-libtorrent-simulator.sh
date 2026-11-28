#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$ROOT_DIR/vendor/libtorrent_flutter"
XCFRAMEWORK_DIR="$PLUGIN_DIR/ios/libtorrent_flutter.xcframework"

# 作者: long。插件已完整入库；CI 在 pod install 前验证两个切片，不依赖 Pub 缓存或失效上游。
for slice in ios-arm64 ios-arm64_x86_64-simulator; do
  library="$XCFRAMEWORK_DIR/$slice/liblibtorrent_flutter.a"
  if [[ ! -s "$library" ]] || ! lipo -info "$library" >/dev/null 2>&1; then
    echo "Missing or invalid vendored iOS slice: $library" >&2
    exit 1
  fi
done
echo "Vendored libtorrent_flutter iOS device and simulator slices verified."
