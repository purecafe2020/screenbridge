# Windows 桌面端

> 状态：Dart 层已接入并通过 analyze/测试；**本机缺 Visual Studio 工具链，未能打出 exe**。
> 需要在装有 VS Build Tools 的机器上执行一次 `flutter build windows` 才能验证。

## 架构

不写 C++ 插件。Windows 版启动时拉起一个 Java 进程，复用 Kadb 的 JVM target 做 ADB 通信，
Dart 通过 localhost HTTP 调用它：

```
Flutter (Windows)
   └─ DesktopBridge  (dart:io Process + localhost HTTP)
        └─ Java SbBridge  (Kadb JVM)
             └─ ADB over TCP → 电视
```

好处：Android 端的原生代码一行不用改，ADB 协议层完全复用。

## 环境要求

| 依赖 | 说明 |
|---|---|
| JDK 21 | Kadb 的 JVM jar 是 Java 21 字节码（class 65），JDK 17 编译不了 |
| Visual Studio Build Tools | 含「使用 C++ 的桌面开发」，Flutter 打 Windows 包必需 |
| Flutter Windows 支持 | 已通过 `flutter create --platforms=windows .` 开启 |

本工作区已放了一份便携 JDK 21：`.jdk21\jdk-21.0.13.1+2`。
构建脚本会优先使用它，不会改你的系统 JAVA_HOME。

## 构建步骤

```powershell
# 1. 构建 Java 桥（下载依赖 + 编译）
powershell -NoProfile -ExecutionPolicy Bypass -File desktop/bridge/build-bridge.ps1

# 2. 开发运行
cd apps/mobile
flutter run -d windows

# 3. 打包（需要 VS 工具链）
flutter build windows
```

## 当前功能边界

| 功能 | 桌面版 |
|---|---|
| 手动输入 IP 连接 | ✅ |
| 截图保存 | ✅（存到临时目录并显示路径；手机端存相册） |
| shell 诊断命令 | ✅ |
| 自动发现（mDNS） | ❌ 桌面首版用手动 IP |
| 配对 | ❌ 请先在手机上配对 |
| 录屏 | ❌ 请用手机端 |
| 源流截图/录制 | ❌ 桌面端缺轻量视频解码器 |
| 自动更新安装 | ❌ 桌面端安装机制不同 |

## 依赖版本为什么这么锁

| 依赖 | 版本 | 原因 |
|---|---|---|
| kadb-jvm | 1.3.0 | 2.1.x 也是 Java 21 字节码但依赖链更麻烦；1.3.0 API 够用 |
| BouncyCastle | 1.68（jdk15on） | Kadb 引用的是旧包路径 `org/bouncycastle/asn1/...`，1.77+ 已挪到 `internal` |
| spake2-java | 1.0.5 | 配对才用，桌面首版不进运行目录 |

这些坑都写进了 `desktop/bridge/build-bridge.ps1` 的注释，改版本前先看一眼。

## 验证到哪一步

- ✅ Java 桥编译通过
- ✅ `/ping` 返回 `OK|pong`
- ✅ `/connect` 对不可达端口按预期超时报错（说明 Kadb 已能正常初始化）
- ✅ Dart analyze 无问题、单测 9/9 通过
- ❌ 未连真实电视测截图（无设备）
- ❌ 未打出 Windows exe（缺 VS 工具链）
