#!/usr/bin/env bash
set -euo pipefail

# 作者: long
# 上游 2.0.1 随附的 arm64 ELF 仍按 4 KiB 链接；固定原桥接源码和依赖重建，
# 输出保存在项目内，既不修改 Pub 缓存，也不在 APK 打包后篡改 ELF 头部。
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_ROOT="${FLUXDOWN_NATIVE_BUILD_DIR:-$ROOT_DIR/target/android-libtorrent-16kb}"
SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
NDK_ROOT="${ANDROID_NDK_HOME:-$SDK_ROOT/ndk/28.2.13676358}"
CMAKE_BIN="${CMAKE_BIN:-$SDK_ROOT/cmake/3.22.1/bin/cmake}"
NINJA_BIN="${NINJA_BIN:-$SDK_ROOT/cmake/3.22.1/bin/ninja}"
BUILD_JOBS="${FLUXDOWN_BUILD_JOBS:-8}"
case "$(uname -s)" in
  Darwin) HOST_TAG=darwin-x86_64 ;;
  Linux) HOST_TAG=linux-x86_64 ;;
  *) echo 'Build on macOS or Linux with Android NDK.' >&2; exit 1 ;;
esac
TOOLCHAIN_BIN="$NDK_ROOT/toolchains/llvm/prebuilt/$HOST_TAG/bin"
test -x "$TOOLCHAIN_BIN/clang++"
test -x "$CMAKE_BIN"
test -x "$NINJA_BIN"
mkdir -p "$BUILD_ROOT"

checkout_source() {
  local name="$1" url="$2" tag="$3" commit="$4"
  if [[ ! -d "$BUILD_ROOT/$name/.git" ]]; then
    git clone --depth 1 --branch "$tag" "$url" "$BUILD_ROOT/$name"
  fi
  [[ "$(git -C "$BUILD_ROOT/$name" rev-parse HEAD)" == "$commit" ]]
}
checkout_source openssl https://github.com/openssl/openssl.git openssl-3.2.1 a7e992847de83aa36be0c399c89db3fb827b0be2
checkout_source libtorrent https://github.com/arvidn/libtorrent.git v2.0.11 9d7443f467147d1784fb7516d2a882db1abb5a8b
git -C "$BUILD_ROOT/libtorrent" submodule update --init --recursive --depth 1

BOOST_ARCHIVE="$BUILD_ROOT/boost_1_84_0.tar.gz"
if [[ ! -f "$BOOST_ARCHIVE" ]]; then
  curl --fail --location --retry 3 https://archives.boost.io/release/1.84.0/source/boost_1_84_0.tar.gz -o "$BOOST_ARCHIVE"
fi
[[ "$(shasum -a 256 "$BOOST_ARCHIVE" | awk '{print $1}')" == a5800f405508f5df8114558ca9855d2640a2de8f0445f051fa1c7c3383045724 ]]
if [[ ! -d "$BUILD_ROOT/boost_1_84_0/boost" ]]; then
  tar -xzf "$BOOST_ARCHIVE" -C "$BUILD_ROOT"
fi

OPENSSL_INSTALL="$BUILD_ROOT/openssl-install"
if [[ ! -f "$OPENSSL_INSTALL/lib/libssl.a" ]]; then
  (
    cd "$BUILD_ROOT/openssl"
    export ANDROID_NDK_ROOT="$NDK_ROOT"
    export PATH="$TOOLCHAIN_BIN:$PATH"
    ./Configure android-arm64 -D__ANDROID_API__=24 --prefix="$OPENSSL_INSTALL" --libdir=lib \
      -fPIC no-shared no-tests no-ui-console no-docs
    make -j"$BUILD_JOBS"
    make install_sw
  )
fi

"$CMAKE_BIN" -S "$ROOT_DIR/vendor/libtorrent_flutter_android" -B "$BUILD_ROOT/bridge" -G Ninja \
  -DCMAKE_MAKE_PROGRAM="$NINJA_BIN" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK_ROOT/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-24 -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DLIBTORRENT_SOURCE_DIR="$BUILD_ROOT/libtorrent" \
  -DBOOST_ROOT="$BUILD_ROOT/boost_1_84_0" -DBoost_INCLUDE_DIR="$BUILD_ROOT/boost_1_84_0" \
  -DOPENSSL_ROOT_DIR="$OPENSSL_INSTALL" -DOPENSSL_INCLUDE_DIR="$OPENSSL_INSTALL/include" \
  -DOPENSSL_SSL_LIBRARY="$OPENSSL_INSTALL/lib/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$OPENSSL_INSTALL/lib/libcrypto.a"
"$CMAKE_BIN" --build "$BUILD_ROOT/bridge" --target libtorrent_flutter --parallel "$BUILD_JOBS"
"$TOOLCHAIN_BIN/llvm-strip" --strip-unneeded "$BUILD_ROOT/bridge/liblibtorrent_flutter.so"
python3 "$ROOT_DIR/scripts/verify-android-16kb.py" "$BUILD_ROOT/bridge/liblibtorrent_flutter.so"
mkdir -p "$ROOT_DIR/vendor/libtorrent_flutter_android/arm64-v8a"
cp "$BUILD_ROOT/bridge/liblibtorrent_flutter.so" "$ROOT_DIR/vendor/libtorrent_flutter_android/arm64-v8a/liblibtorrent_flutter.so"
shasum -a 256 "$ROOT_DIR/vendor/libtorrent_flutter_android/arm64-v8a/liblibtorrent_flutter.so"
