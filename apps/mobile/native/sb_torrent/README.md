# sb_torrent — 内置磁力引擎桥

自有薄 C ABI 桥（`sb_torrent.h/.cpp`）+ Dart FFI
（`lib/core/torrent_engine.dart`），引擎为 BSD 许可的 libtorrent。
**不使用 GPL 的 libtorrent_flutter 插件代码。**

## 精简策略（包体优先）

- Android 只打 arm64-v8a，Windows 只打 x64；各一份原生库。
- libtorrent 以 MinSizeRel（-Os）静态编译，关 OpenSSL / WebTorrent /
  i2p / logging / mutable-torrents / deprecated-functions / 协议加密；
  保留 DHT/PEX/LSD/UPnP + streaming（piece deadline）。
  代价：https tracker / web-seed 不支持（DHT 找 peer 不受影响）。
- 桥库 -Os、hidden visibility、--gc-sections、strip；
  HTTP 边下边播服务器在 Dart 侧，不进原生库。

## 构建

CI 预编译（带缓存）：`scripts/build-libtorrent-android.sh` /
`scripts/build-libtorrent-windows.ps1`，产物前缀经
`SB_LIBTORRENT_PREFIX` 传给 gradle externalNativeBuild /
windows CMake。本地无预编译库时原生库不构建，App 运行时如实
提示「此安装包未内置磁力引擎」，其余功能不受影响。
