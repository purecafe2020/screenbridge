#!/usr/bin/env bash
# 精简预编译 libtorrent（Android arm64-v8a 静态库）供 sb_torrent 桥链接。
# 精简项：MinSizeRel(-Os)、关 OpenSSL/WebTorrent/i2p/logging/mutable-torrents/
# deprecated-functions/协议加密；只留 DHT/PEX/LSD/upnp + streaming(piece deadline)。
# 产物：$SB_LIBTORRENT_PREFIX/{include,lib}（含 Boost 头文件）。
set -euo pipefail

LIBTORRENT_VERSION="${LIBTORRENT_VERSION:-2.0.11}"
BOOST_VERSION="${BOOST_VERSION:-1.86.0}"
BOOST_VERSION_U="${BOOST_VERSION//./_}"
PREFIX="${SB_LIBTORRENT_PREFIX:?SB_LIBTORRENT_PREFIX required}"
WORK="${SB_LIBTORRENT_WORK:-$RUNNER_TEMP/sb-libtorrent}"
mkdir -p "$WORK" "$PREFIX/include" "$PREFIX/lib"

if [ -f "$PREFIX/lib/libtorrent-rasterbar.a" ]; then
  echo "libtorrent cache hit: $PREFIX"
  ls -la "$PREFIX/lib"
  exit 0
fi

NDK="${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_ROOT:-${ANDROID_NDK_HOME:-}}}"
if [ -z "$NDK" ]; then
  NDK="$(ls -d "$ANDROID_HOME"/ndk/* 2>/dev/null | sort -V | tail -1)"
fi
echo "NDK: $NDK"
test -n "$NDK" && test -d "$NDK"

cd "$WORK"
# Boost 只取头文件（libtorrent 头文件依赖；不链 Boost 库）
if [ ! -d "$PREFIX/include/boost" ]; then
  curl -sS -L --retry 3 -o boost.tar.gz \
    "https://archives.boost.io/release/${BOOST_VERSION}/source/boost_${BOOST_VERSION_U}.tar.gz"
  tar xzf boost.tar.gz "boost_${BOOST_VERSION_U}/boost"
  cp -r "boost_${BOOST_VERSION_U}/boost" "$PREFIX/include/"
fi

if [ ! -d "libtorrent-${LIBTORRENT_VERSION}" ]; then
  curl -sS -L --retry 3 -o libtorrent.tar.gz \
    "https://github.com/arvidn/libtorrent/releases/download/v${LIBTORRENT_VERSION}/libtorrent-rasterbar-${LIBTORRENT_VERSION}.tar.gz"
  tar xzf libtorrent.tar.gz
fi

cmake -S "libtorrent-${LIBTORRENT_VERSION}" -B build-android -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-24 \
  -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DBOOST_ROOT="$PREFIX" \
  -DBoost_INCLUDE_DIR="$PREFIX/include" \
  -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON \
  -Dbuild_shared_libs=OFF \
  -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF \
  -Ddeprecated-functions=OFF \
  -Dencryption=OFF \
  -Di2p=OFF \
  -Dlogging=OFF \
  -Dmutable-torrents=OFF \
  -Dstreaming=ON \
  -Ddht=ON
cmake --build build-android -j"$(nproc)"
cmake --install build-android
# 静态库瘦身：去掉符号表（桥链接时 --gc-sections 再裁）
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" \
  --strip-unneeded "$PREFIX/lib/libtorrent-rasterbar.a" || true
ls -la "$PREFIX/lib"
