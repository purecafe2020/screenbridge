# sb_torrent 桥构建：链 CI 预编译的 libtorrent 静态库（精简配置，
# 见 scripts/build-libtorrent-*.{sh,ps1}）。本地无预编译库时不构建
# 本目标，App 运行时如实提示引擎未内置（Dart 侧降级）。
cmake_minimum_required(VERSION 3.18)
project(sb_torrent CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# SB_LIBTORRENT_PREFIX: libtorrent install 前缀（含 include/ 与 lib/），
# 由 CI 脚本产出并经环境/缓存变量传入；Boost 头文件同目录下 boost/。
if(NOT SB_LIBTORRENT_PREFIX AND DEFINED ENV{SB_LIBTORRENT_PREFIX})
  set(SB_LIBTORRENT_PREFIX "$ENV{SB_LIBTORRENT_PREFIX}")
endif()
if(NOT SB_LIBTORRENT_PREFIX)
  message(FATAL_ERROR
    "SB_LIBTORRENT_PREFIX unset: run scripts/build-libtorrent-* first")
endif()

add_library(sb_torrent SHARED sb_torrent.cpp)
target_include_directories(sb_torrent PRIVATE
  "${SB_LIBTORRENT_PREFIX}/include")
# 必须与 libtorrent 精简配置的 PUBLIC 定义一致（桥直链 .a/.lib，
# 拿不到 target 的 INTERFACE 定义），否则 settings 枚举/ABI 对不上。
target_compile_definitions(sb_torrent PRIVATE
  TORRENT_ABI_VERSION=3
  TORRENT_NO_DEPRECATE
  TORRENT_DISABLE_ENCRYPTION
  TORRENT_USE_I2P=0
  TORRENT_DISABLE_LOGGING
  TORRENT_DISABLE_MUTABLE_TORRENTS
  BOOST_ALL_NO_LIB
  $<$<PLATFORM_ID:Windows>:_WIN32_WINNT=0x0A00>
  $<$<PLATFORM_ID:Windows>:WIN32_LEAN_AND_MEAN>)

# 精简：-Os + 关异常表膨胀（libtorrent 本体同配置编译）。
if(MSVC)
  target_compile_options(sb_torrent PRIVATE /O1 /Gy /Gw)
  target_link_options(sb_torrent PRIVATE /OPT:REF /OPT:ICF)
else()
  target_compile_options(sb_torrent PRIVATE
    -Os -fvisibility=hidden -ffunction-sections -fdata-sections)
  target_link_options(sb_torrent PRIVATE
    -Wl,--gc-sections -Wl,--exclude-libs,ALL -s)
endif()

find_library(SB_LIBTORRENT_LIB
  NAMES torrent-rasterbar libtorrent-rasterbar
  PATHS "${SB_LIBTORRENT_PREFIX}/lib" NO_DEFAULT_PATH REQUIRED)
target_link_libraries(sb_torrent PRIVATE "${SB_LIBTORRENT_LIB}")

if(ANDROID)
  target_link_libraries(sb_torrent PRIVATE log)
elseif(WIN32)
  target_link_libraries(sb_torrent PRIVATE ws2_32 iphlpapi advapi32 shell32 winmm bcrypt crypt32 user32)
endif()
