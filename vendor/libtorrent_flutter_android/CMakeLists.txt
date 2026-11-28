cmake_minimum_required(VERSION 3.22)
project(fluxdown_libtorrent_android LANGUAGES C CXX)

# 作者: long
# 直接链接同版本 libtorrent 的 CMake target，继承其 ABI 宏和 OpenSSL 定义，
# 防止桥接头文件与静态库使用不同编译配置。
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(static_runtime ON CACHE BOOL "" FORCE)
set(deprecated-functions OFF CACHE BOOL "" FORCE)
set(build_tests OFF CACHE BOOL "" FORCE)
set(build_examples OFF CACHE BOOL "" FORCE)
set(encryption ON CACHE BOOL "" FORCE)
add_subdirectory("${LIBTORRENT_SOURCE_DIR}" libtorrent)
add_library(libtorrent_flutter SHARED src/torrent_bridge.cpp)
target_compile_features(libtorrent_flutter PRIVATE cxx_std_17)
target_compile_definitions(libtorrent_flutter PRIVATE TORRENT_BRIDGE_EXPORTS TORRENT_NO_DEPRECATE BOOST_NO_IOSTREAM)
target_link_libraries(libtorrent_flutter PRIVATE torrent-rasterbar log)
target_link_options(libtorrent_flutter PRIVATE "-Wl,-z,max-page-size=16384" "-Wl,-z,common-page-size=16384" "-Wl,--no-undefined")
