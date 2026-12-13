#!/usr/bin/env bash
# 精简预编译 libtorrent（Android arm64-v8a 静态库）供 sb_torrent 桥链接。
# 产物：$SB_LIBTORRENT_PREFIX/{include,lib}（含 Boost 头文件）。
set -euo pipefail
set -x

LIBTORRENT_VERSION="${LIBTORRENT_VERSION:-2.0.11}"
BOOST_VERSION="${BOOST_VERSION:-1.86.0}"
BOOST_VERSION_U="${BOOST_VERSION//./_}"
PREFIX="${SB_LIBTORRENT_PREFIX:?SB_LIBTORRENT_PREFIX required}"
WORK="${SB_LIBTORRENT_WORK:-${RUNNER_TEMP:-/tmp}/sb-libtorrent}"
mkdir -p "$WORK" "$PREFIX/include" "$PREFIX/lib"
cmake --version; ninja --version || true; uname -a

SB_NDK_VERSION="${SB_NDK_VERSION:-28.2.13676358}"
BUILD_STAMP="ndk=$SB_NDK_VERSION stl=c++_static api=24 libtorrent=$LIBTORRENT_VERSION boost=$BOOST_VERSION"
if [ -f "$PREFIX/lib/libtorrent-rasterbar.a" ] \
   && [ -f "$PREFIX/include/libtorrent/torrent.hpp" ] \
   && [ -f "$PREFIX/include/boost/version.hpp" ] \
   && [ "$(cat "$PREFIX/.sb-build-info" 2>/dev/null)" = "$BUILD_STAMP" ]; then
  echo "libtorrent cache hit: $PREFIX ($BUILD_STAMP)"; ls -la "$PREFIX/lib"; exit 0
fi
echo "expected build stamp: $BUILD_STAMP"
echo "existing build stamp: $(cat "$PREFIX/.sb-build-info" 2>/dev/null || echo none)"
echo "libtorrent prefix incomplete or absent, (re)building: $PREFIX"
ls -laR "$PREFIX" > /tmp/prefix-before.txt 2>/dev/null || true
head -40 /tmp/prefix-before.txt || true

# 必须与 gradle ndkVersion 同一 NDK（libc++ 符号面随 NDK 变，混链
# undefined symbol 如 std::__ndk1::__hash_memory）。不用 runner 的
# ANDROID_NDK_LATEST_HOME（版本随镜像漂移）。
NDK=""
if [ -n "${ANDROID_HOME:-}" ] && [ -d "$ANDROID_HOME/ndk/$SB_NDK_VERSION" ]; then
  NDK="$ANDROID_HOME/ndk/$SB_NDK_VERSION"
fi
if [ -z "$NDK" ]; then
  SDKMANAGER="$(command -v sdkmanager || true)"
  [ -z "$SDKMANAGER" ] && [ -n "${ANDROID_HOME:-}" ] && \
    SDKMANAGER="$(ls "$ANDROID_HOME"/cmdline-tools/*/bin/sdkmanager 2>/dev/null | head -1 || true)"
  echo "NDK $SB_NDK_VERSION not installed; sdkmanager=$SDKMANAGER"
  test -n "$SDKMANAGER" && test -n "${ANDROID_HOME:-}"
  yes | "$SDKMANAGER" --install "ndk;$SB_NDK_VERSION" || true
  NDK="$ANDROID_HOME/ndk/$SB_NDK_VERSION"
fi
echo "NDK=$NDK ANDROID_HOME=${ANDROID_HOME:-}"
test -d "$NDK"
grep -m1 Pkg.Revision "$NDK/source.properties"
grep -q "Pkg.Revision = $SB_NDK_VERSION" "$NDK/source.properties"

fetch() { # url out
  for attempt in 1 2 3; do
    if curl -fSL --retry 3 --retry-delay 3 -o "$2" "$1"; then ls -la "$2"; return 0; fi
    echo "download failed attempt $attempt: $1"; sleep 5
  done
  return 1
}

cd "$WORK"
if [ ! -d "$PREFIX/include/boost" ]; then
  fetch "https://archives.boost.io/release/${BOOST_VERSION}/source/boost_${BOOST_VERSION_U}.tar.gz" boost.tar.gz
  tar xzf boost.tar.gz "boost_${BOOST_VERSION_U}/boost"
  cp -r "boost_${BOOST_VERSION_U}/boost" "$PREFIX/include/"
fi
# Boost 头文件版没有 BoostConfig.cmake；CMake 4 已移除 FindBoost，
# 自备最小 config 让 find_package(Boost) 找到 Boost::headers。
BOOST_CMAKE_DIR="$PREFIX/lib/cmake/Boost-${BOOST_VERSION}"
mkdir -p "$BOOST_CMAKE_DIR"
cat > "$BOOST_CMAKE_DIR/BoostConfig.cmake" <<EOF
set(Boost_FOUND TRUE)
set(Boost_VERSION "${BOOST_VERSION}")
set(Boost_INCLUDE_DIRS "$PREFIX/include")
if(NOT TARGET Boost::headers)
  add_library(Boost::headers INTERFACE IMPORTED)
  set_target_properties(Boost::headers PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES "$PREFIX/include")
endif()
if(NOT TARGET Boost::boost)
  add_library(Boost::boost INTERFACE IMPORTED)
  set_target_properties(Boost::boost PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES "$PREFIX/include")
endif()
EOF
cat > "$BOOST_CMAKE_DIR/BoostConfigVersion.cmake" <<EOF
set(PACKAGE_VERSION "${BOOST_VERSION}")
if(PACKAGE_VERSION VERSION_LESS PACKAGE_FIND_VERSION)
  set(PACKAGE_VERSION_COMPATIBLE FALSE)
else()
  set(PACKAGE_VERSION_COMPATIBLE TRUE)
endif()
EOF

# 发布包解压目录名是 libtorrent-rasterbar-<ver>（不是 libtorrent-<ver>）
SRC=""
for d in "libtorrent-rasterbar-${LIBTORRENT_VERSION}" "libtorrent-${LIBTORRENT_VERSION}"; do
  [ -d "$d" ] && SRC="$d" && break
done
if [ -z "$SRC" ]; then
  fetch "https://github.com/arvidn/libtorrent/releases/download/v${LIBTORRENT_VERSION}/libtorrent-rasterbar-${LIBTORRENT_VERSION}.tar.gz" libtorrent.tar.gz
  tar tzf libtorrent.tar.gz > /tmp/tar-list.txt; head -5 /tmp/tar-list.txt
  tar xzf libtorrent.tar.gz
  for d in "libtorrent-rasterbar-${LIBTORRENT_VERSION}" "libtorrent-${LIBTORRENT_VERSION}"; do
    [ -d "$d" ] && SRC="$d" && break
  done
fi
echo "libtorrent source dir: $SRC"; test -n "$SRC" && test -f "$SRC/CMakeLists.txt"
ls "$SRC/deps" || true

rm -rf build-android
cmake -S "$SRC" -B build-android -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-24 \
  -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DBoost_DIR="$BOOST_CMAKE_DIR" \
  -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON \
  -DBUILD_SHARED_LIBS=OFF \
  -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF \
  -Ddeprecated-functions=OFF \
  -Dencryption=OFF \
  -Di2p=OFF \
  -Dlogging=OFF \
  -Dmutable-torrents=OFF \
  -Dstreaming=ON \
  -Ddht=ON
cmake --build build-android -j"$(nproc)" --verbose
cmake --install build-android
ls -laR "$PREFIX/lib" > /tmp/lib-list.txt; head -40 /tmp/lib-list.txt
test -f "$PREFIX/lib/libtorrent-rasterbar.a"
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" \
  --strip-unneeded "$PREFIX/lib/libtorrent-rasterbar.a" || true
ls -la "$PREFIX/lib"
printf %s "$BUILD_STAMP" > "$PREFIX/.sb-build-info"
echo "build stamp: $BUILD_STAMP"
