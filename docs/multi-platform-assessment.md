# 多端可行性评估：Windows / macOS / Android / 鸿蒙

> 结论先行：**别四个一起做**。按一个顺序走：
> Android（已 done）→ 鸿蒙 3/4（发同一个 APK 即可）→ Windows（下一步）→ macOS（共用 Windows 成果）→ 鸿蒙 NEXT（另开项目，不在这一轮）。

## 一、四个端的真实状态

| 端 | 现状 | 主要障碍 | 估时 |
|---|---|---|---|
| Android 手机/平板 | ✅ 已完成 | — | 0 |
| 鸿蒙 3.x / 4.x | ⚠️ 大概率直接可用 | 带 AOSP 兼容层，能装 APK；需真机验证 mDNS/ADB 是否被改 | 0.5 天真机验证 |
| Windows | 🟡 可做，复用度高 | Kotlin 桥接层里全是 Android API，需抽成平台接口 | 5–8 天 |
| macOS | 🟡 跟 Windows 同一套 | JVM 层通用；签名/打包另做 | 2–3 天 |
| **鸿蒙 NEXT（纯血）** | 🔴 不是"多编译一个包" | ① Flutter 官方不支持，社区 Flutter-OH 稳定档只到 3.41.9（Dart 3.11.5），我们是 3.47 / Dart 3.13.7；② **没有 adb，只有 hdc**，整套协议层要重写；③ 原生插件要用 ArkTS 重写 | 以周计，建议单独立项 |

### 鸿蒙两代必须分开看

- **HarmonyOS 3.x / 4.x**：还有安卓兼容层，能装 APK。现有 APK 直接可用。
- **HarmonyOS NEXT（5.0+）**：已去掉 AOSP 兼容层，**不支持 APK**，且 ADB 失效，调试走 `hdc`。
  这不是"再打个包"，而是换 OS 换协议换工具链。

> 来源：华为开发者论坛明确"HarmonyOS NEXT(5.0+) 已经不支持运行 APK"；
> 华为文档与社区资料均说明 NEXT 上用 `hdc`（HarmonyOS Device Connector）而非 `adb`。

## 二、为什么推荐先做 Windows

1. **Kadb 本身就是 Kotlin Multiplatform**，README 明确支持 Android 和 JVM 两个 target。
   ADB 协议层（连接、配对、shell、文件传输）可以直接复用。
2. **场景成立**：电脑上管理电视截图/录屏，比举着手机更顺手；也方便大屏投屏到电脑后抓取。
3. **Mac 随之而来**：同一套 JVM 代码，剩下只是打包与签名。
4. **鸿蒙 NEXT 成本低不下来**，现在投入会拖住推广节奏。

## 三、Windows 端具体要改什么

### 3.1 把平台相关的部分抽成接口

`AdbBridge` 现在直接用了这些 Android 专属 API：

| 能力 | Android 现状 | JVM/桌面替代 |
|---|---|---|
| 网络发现 | `NsdManager` | `KadbMdnsJvm()`（Kadb 自带） |
| 配置保存 | `SharedPreferences` | Java properties / 配置文件 |
| 截图存相册 | `Gal`（相册） | 写文件到用户目录，UI 显示路径 |
| 流截图解码 | `MediaMetadataRetriever` | 桌面端没有等价轻量 API，**首版可先不支持源流截图** |
| 安装更新 | `FileProvider` + 系统安装器 | 桌面端走独立 exe/msi 更新，**首版不做** |

抽一层 `PlatformBridge` 接口，Dart 侧完全不用改；AndroidImpl 与 DesktopImpl 各自实现。

### 3.2 JVM 配对要额外依赖

Kadb 文档明确：**JVM 上的配对需要 Conscrypt**（`org.conscrypt:conscrypt-openjdk-uber`），
否则 `Kadb.pair()` 会直接报运行时错误。Android 9+ 用平台 TLS 提供方即可，桌面端必须带上。

### 3.3 首版桌面端功能边界

建议明确砍掉这几项，避免做不完：

- ❌ 源流截图（需要桌面视频解码器）
- ❌ 自动更新安装（桌面端安装机制完全不同）
- ✅ 发现 / 配对 / 连接 / 截图保存 / 录屏 / 水印

## 四、鸿蒙 NEXT 如果以后真要做

按调研结论，至少要过这几关（都不轻）：

1. 换 Flutter-OH SDK，且**必须把项目 Dart SDK 下限从 3.13.7 降到 3.11.5 或更低**（对应稳定档 3.41.9-ohos-1.0.2）
2. 用 `hdc` 重写设备发现、shell、文件传输——和 ADB 不是换个命令名那么简单
3. `gal`、`path_provider` 等插件要有 ohos 实现，缺失的要用 ArkTS 补
4. 真机必须 arm64，模拟器不可用
5. 上架华为应用市场还要额外的签名与审核

**我的建议：这一轮不做。** 先把 Windows 做出来、把推广跑通，确认有人用，再决定要不要为鸿蒙 NEXT 单独立项。

## 五、待拍板

只有一个问题：**下一步就按 Windows → macOS 做，鸿蒙 NEXT 暂缓**，可以吗？
