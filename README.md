# ScreenBridge

> 用手机截取电视 / 投影屏幕。**电视端零安装**，只需打开系统自带的无线调试。

**Status: 已真机验证可用** —— 发现、配对、连接、截图、自动水印、录屏已跑通；仍在迭代连接速度与录制能力。

English summary: ScreenBridge captures screenshots from an Android TV or smart projector using a
phone, over the ADB wireless-debugging protocol. Nothing needs to be installed on the TV.
Currently at N1/N2: discovery, pairing, connect and screenshot are implemented; real-device
verification is still pending.

---

## 它怎么工作

手机 App 直接实现 ADB 客户端协议（基于 [Kadb](https://github.com/flyfishxu/Kadb)），
对电视系统自带的 `adbd` 下发 `screencap`，把画面拉回手机。

因此：

- 电视端**不需要安装任何 APK**
- 电视上**不会常驻任何服务**、不占用屏幕、不弹通知
- 截的是**系统合成的真实画面**，包括正在播放的视频（DRM 内容除外）

## 能做 / 不能做

### ✅ 能做

| 场景 | 前提 |
|---|---|
| Android TV / 谷歌 TV / 安卓盒子 | 能打开「开发者选项 → 无线调试」 |
| 智能投影（跑 Android 的） | 同上 |
| 手机对手机 / 平板 | 同上 |

### ❌ 不能做

| 场景 | 原因 |
|---|---|
| **Netflix / 爱奇艺 / 迪士尼+ 等受保护内容** | HDCP/DRM。系统合成层直接给出黑帧，**软件无法绕过** |
| **Apple TV / iOS 设备** | 无公开 ADB 能力 |
| **三星 Tizen / LG webOS / 华为鸿蒙电视** | 私有系统，没有 adbd |
| **非智能投影**（只有 HDMI 口） | 它只是显示器，需要 HDMI 采集卡 |
| **厂商阉割了无线调试的电视** | 部分机型移除了该功能，无法连接 |
| 跨公网 / 异地 | 只服务同一局域网 |

> ⚠️ **前置条件**：电视必须能开启「无线调试」。这是本项目唯一的硬性门槛，也是它相比
> 「电视端装 App」方案唯一的代价。

---

## 架构

```
┌────────────────────────────────────┐
│  手机 App（Flutter UI）               │
│  发现 / 配对 / 连接 / 截图 / 存相册    │
│        │ Platform Channel           │
│  Kotlin：AdbBridge + NsdDiscovery   │
│        │ Kadb（纯 Kotlin ADB 客户端） │
└────────┼───────────────────────────┘
         │ ADB over TCP（局域网）
┌────────┴───────────────────────────┐
│  电视（零安装）                        │
│  系统 adbd，仅需开启无线调试            │
└────────────────────────────────────┘
```

## 仓库结构

```
ScreenBridge/
├─ apps/mobile/              Flutter 手机端（主程序）
│  └─ android/.../adb/       Kotlin ADB 桥接层
├─ hosts/legacy-android-tv/  【已弃用】v1 的 MediaProjection Host，仅作无 ADB 时的备选
├─ packages/protocol/        【已弃用】v1 的自研 HTTP 协议
├─ tools/mock-host/          v1 遗留的假 Host，保留用于网络层调试
└─ docs/
   ├─ plan-v2-adb.md         当前方案说明（为什么改用 ADB）
   ├─ m0-validation.md       v1 阶段的实测记录
   ├─ threat-model.md
   └─ faq.md
```

> v1 曾采用「电视装 Host APK + MediaProjection」方案。因无法满足「截取播放中的画面」
> 且必须常驻前台服务，已改用 ADB 路线，详见 `docs/plan-v2-adb.md`。

---

## 快速开始

首页顶部有两条清晰路径：

- **截图 / 录屏**：连接电视后抓当前画面（电视端零安装，需开无线调试）
- **源流录制**：粘贴自己的 M3U 地址，直接录 HLS 原画（绕开屏幕 DRM，适合自有版权内容）

### 电视侧（一次性设置）

1. 设置 → 关于 → 连点「版本号」7 次，开启开发者选项
2. 开发者选项 → 打开「USB 调试」和「无线调试」
3. 进入「无线调试」，记下屏幕上的 **IP 地址和端口**

### 手机侧

1. 安装 APK，确保手机与电视在同一个 Wi-Fi
2. 点「开始搜索」，或点「手动连接」输入电视的 `IP:端口`
3. 首次连接：在电视上点「使用配对码配对设备」，把 6 位配对码输入手机
4. 配对成功后选择可连接端点，进入设备页
5. 点「截图」

> 注意：ADB 的**配对端口**和**连接端口不是同一个**。配对完需要重新选一次可连接端点。

---

## 实现细节：为什么不直接读 shell 输出

`adb shell screencap -p` 看起来最直接，但 ADB 的 `shell:` 通道会分配 PTY，
二进制里的 `0x0A` 会被改写成 `0x0D 0x0A` —— **PNG 会损坏，表现为截图花屏或无法解码**。

正确做法：

```
screencap -p /data/local/tmp/x.png   →   pull  →   rm
```

走文件传输（`sync`）通道，二进制安全。代价是两次往返，1080p 约 1–2 秒。

---

## 已知限制

| 限制 | 说明 |
|---|---|
| 录屏未实现 | `screenrecord` 单次上限 180 秒，需要分段 + 拼接，排在 N3 |
| 4K 设备较慢 | 截图耗时随分辨率上升，未做压缩选项 |
| APK 只支持 arm64 | 覆盖绝大多数电视/盒子/手机（约 99%），x86 设备需自行用 `--target-platform android-x64` 构建；arm64 包约 19MB |
| 电视重启需重连 | 多数电视重启后无线调试会关闭 |
| mDNS 可能被屏蔽 | 部分路由器不转发 mDNS，需手动输入 IP |
| iOS 未支持 | Kadb 为 Kotlin/JVM 实现，iOS 需另写 ADB 协议实现 |

---

## 依赖与致谢

本项目依赖 [Kadb](https://github.com/flyfishxu/Kadb)（Apache-2.0，Flyfish Studio），
它又是 [Dadb](https://github.com/mobile-dev-inc/dadb)（Apache-2.0，Mobile Dev Inc）的二次开发。
配对流程还依赖 [spake2-java](https://github.com/Flyfish233/spake2-java)。

完整声明见 [NOTICE](NOTICE)。

> 版本说明：锁定 `kadb:2.1.1`。2.1.2 及以后要求 `compileSdk >= 37`，
> 当前工程受 AGP 9.1.0 限制只能到 36。

---

## 路线图

| 阶段 | 内容 | 状态 |
|---|---|---|
| N1 | Kadb 集成、发现、配对、连接 | ✅ 完成 |
| N2 | 截图（二进制安全、存相册） | ✅ 完成 |
| N2.1 | 设备自动保存、启动即发现、快速重连、连接超时与自动重试 | ✅ 完成 |
| N2.2 | ~~手动加水印页面~~ → 默认浅水印 + 全屏查看 + 系统分享 | ✅ 已替换 |
| N2.3 | DRM 黑屏检测与提示 | ✅ 完成 |
| N3 | 录屏（单段最长 180 秒，可随时停止） | ✅ 完成 |
| N4 | GitHub Releases 自动更新 | ✅ 完成（需在 GitHub 发布 Release 才会触发） |
| N5 | 源流截图 + 录屏：粘贴自己的 M3U 地址直接取画面（绕开屏幕 DRM） | ✅ 完成（TS 分段；fMP4/AES 不支持） |
| N6 | Windows 桌面端（Java 桥复用 Kadb JVM） | ✅ exe 已构建，配对/连接/截图/录屏可用 |
| N7 | 首次免责声明、分设备 ADB 引导、UI 重做、修复 Android 误报桌面更新 | ✅ 完成 |
| — | iOS 支持 | 待评估 |

> 发版流程见 [`docs/release.md`](docs/release.md)：自动更新读取最新 Release 的 `.apk` 附件，
> 没有 Release 或未附 APK 时 App 不会提示。

---

## 安全提示

开启「无线调试」后，同网段的设备在配对码有效期内可以申请连接，而 ADB 的权限相当高
（可执行 shell、安装应用）。**用完请关闭电视的无线调试。**

本项目不做云中转、不上报遥测、不落盘任何画面数据（截图仅存于相册）。

---

## 相关文档

- [`docs/push-guide.md`](docs/push-guide.md) — 以后如何自己把改动推上 GitHub（含一键脚本 `push.ps1`）
- [`docs/drm-own-content.md`](docs/drm-own-content.md) — 自有版权内容为何仍截不到，以及唯一可行的「从源头取画面」路线
- [`docs/stream-guide.md`](docs/stream-guide.md) — 怎么拿到你自己的 M3U 地址，以及源流录制怎么用
- [`docs/multi-platform-assessment.md`](docs/multi-platform-assessment.md) — Windows / macOS / Android / 鸿蒙 多端可行性与推荐顺序
- [`docs/windows-desktop.md`](docs/windows-desktop.md) — Windows 端架构、环境要求与当前边界
- [`docs/code-signing.md`](docs/code-signing.md) — 处理 SmartScreen「不安全」提示与代码签名
- [`docs/promotion-plan.md`](docs/promotion-plan.md) — 推广准备：一条路线、按顺序做
- [`docs/release.md`](docs/release.md) — 发布新版本（自动更新依赖这一步）

---

## License

[Apache-2.0](LICENSE)
