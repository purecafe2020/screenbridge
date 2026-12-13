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

# 不要用 find_library 找预编译库：Android 工具链设
# CMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY，PATHS 里的绝对路径会被
# 重根到 NDK sysroot 下（<sysroot>/home/runner/...），文件明明存在
# 也找不到，configure 直接失败（Windows 原生构建无此问题）。
# 手工按候选路径定位，失败时把搜过的地方全列出来。
file(TO_CMAKE_PATH "${SB_LIBTORRENT_PREFIX}" SB_LIBTORRENT_PREFIX)
set(_sb_lib_candidates
  "${SB_LIBTORRENT_PREFIX}/lib/libtorrent-rasterbar.a"
  "${SB_LIBTORRENT_PREFIX}/lib64/libtorrent-rasterbar.a"
  "${SB_LIBTORRENT_PREFIX}/lib/torrent-rasterbar.lib"
  "${SB_LIBTORRENT_PREFIX}/lib64/torrent-rasterbar.lib"
  "${SB_LIBTORRENT_PREFIX}/lib/libtorrent-rasterbar.lib")
set(SB_LIBTORRENT_LIB "")
foreach(_cand IN LISTS _sb_lib_candidates)
  if(EXISTS "${_cand}")
    set(SB_LIBTORRENT_LIB "${_cand}")
    break()
  endif()
endforeach()
if(NOT SB_LIBTORRENT_LIB)
  file(GLOB _sb_prefix_ls "${SB_LIBTORRENT_PREFIX}/*"
       "${SB_LIBTORRENT_PREFIX}/lib/*" "${SB_LIBTORRENT_PREFIX}/lib64/*")
  string(REPLACE ";" "\n  " _sb_candidates_str "${_sb_lib_candidates}")
  string(REPLACE ";" "\n  " _sb_ls_str "${_sb_prefix_ls}")
  message(FATAL_ERROR
    "libtorrent static library not found under SB_LIBTORRENT_PREFIX="
    "${SB_LIBTORRENT_PREFIX}\nSearched:\n  ${_sb_candidates_str}\n"
    "Prefix contents:\n  ${_sb_ls_str}\n"
    "Re-run scripts/build-libtorrent-android.sh / "
    "build-libtorrent-windows.ps1 to (re)build the prefix.")
endif()
foreach(_hdr "include/libtorrent/torrent.hpp" "include/boost/version.hpp")
  if(NOT EXISTS "${SB_LIBTORRENT_PREFIX}/${_hdr}")
    message(FATAL_ERROR
      "Missing header ${SB_LIBTORRENT_PREFIX}/${_hdr} — prefix is "
      "incomplete (stale/partial CI cache?); rebuild libtorrent prefix.")
  endif()
endforeach()
message(STATUS "sb_torrent: libtorrent prefix=${SB_LIBTORRENT_PREFIX}")
message(STATUS "sb_torrent: libtorrent lib=${SB_LIBTORRENT_LIB}")
target_link_libraries(sb_torrent PRIVATE "${SB_LIBTORRENT_LIB}")

if(ANDROID)
  target_link_libraries(sb_torrent PRIVATE log)
elseif(WIN32)
  target_link_libraries(sb_torrent PRIVATE ws2_32 iphlpapi advapi32 shell32 winmm bcrypt crypt32 user32)
endif()
