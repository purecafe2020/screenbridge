# ScreenBridge

> 在同一局域网内，用手机截取电视 / 投影 / 电脑屏幕的工具。零云、无账号、不上传。

**Status: M0 (protocol validation) — 可编译、协议已端到端验证，尚未在真实电视设备上运行验证。**

English summary: ScreenBridge lets a phone capture screenshots from a big screen
(Android TV / smart projector) over your local network. No cloud, no account.
Currently at M0: protocol implemented and validated end-to-end against a mock host;
real-device verification is still pending.

---

## 先说清楚：它能做什么，不能做什么

这一节比后面的技术细节重要。不看清楚会产生大量误解。

### ✅ 能做

| 场景 | 说明 |
|---|---|
| Android TV / 谷歌 TV / 安卓盒子 | 安装 Host APK，手机在同一 Wi-Fi 下截图 |
| 智能投影（跑 Android 的） | 同上 |
| 手机 ↔ 平板互抓 | 同上（任何 Android 设备都能当 Host） |

### ❌ 不能做

| 场景 | 原因 |
|---|---|
| **Netflix / 爱奇艺 / 迪士尼+ 等受保护内容** | HDCP/DRM 保护。系统抓屏直接返回黑帧，这是操作系统行为，**无法用软件绕过** |
| **Apple TV / iOS 设备** | 无公开屏幕捕获 API |
| **三星 Tizen / LG webOS / 华为鸿蒙电视** | 私有系统，不提供屏幕捕获能力 |
| **非智能投影**（只有 HDMI 口的） | 它只是显示器，没有可读的帧缓冲；需要 HDMI 采集卡 |
| 跨公网 / 异地 | 本项目**只服务同一局域网**，不做端口穿透与云中转 |

> 如果你要抓的是「电脑接到投影上」的画面，正确做法是抓电脑 —— 后续会提供桌面 Host（M3）。

---

## 架构

```
┌──────────────────────────────────┐
│  移动端 App (Flutter, iOS+Android) │
│  发现 / 配对 / 预览 / 截图 / 存相册  │
└──────────────┬───────────────────┘
               │  Protocol v1  (UDP 发现 + HTTP/MJPEG, 局域网)
┌──────────────┴───────────────────┐
│  Host (Android TV / 智能投影)       │
│  MediaProjection → ImageReader    │
│  → PNG/JPEG → NanoHTTPD           │
└──────────────────────────────────┘
```

「取像素」被抽象成统一接口，未来可以接入更多后端（桌面端、采集卡节点）而不动客户端。

---

## 仓库结构

```
ScreenBridge/
├─ packages/protocol/      协议单一真源（protocol.json）+ Dart 模型
├─ apps/mobile/            Flutter 客户端（iOS + Android）
├─ hosts/android-tv/       Android TV Host（Kotlin）
├─ tools/mock-host/        假 Host：客户端开发与 CI 用
└─ docs/                   协议、威胁模型、FAQ、M0 验证记录
```

---

## 快速开始

### 1. 用 mock-host 跑通链路（不需要任何真机）

```bash
cd tools/mock-host
dart run bin/mock_host.dart --pin 123456
```

它会打印本机 IP 与 PIN，并在局域网广播自己。

Windows 下一键自测（14 项检查）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools/mock-host/selftest.ps1
```

### 2. 跑移动端

```bash
cd apps/mobile
flutter pub get
flutter run
```

- 点「开始扫描」发现设备，或「手动连接」直接填 Host 的 IP
- 输入 Host 屏幕上的 6 位 PIN 完成配对
- 「截图保存」写入相册，「实时预览」拉 MJPEG 流并显示延迟/码率

### 3. 跑 Android TV Host

```bash
cd hosts/android-tv
# 首次需要 local.properties 指定 sdk.dir
./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

装到电视/盒子上打开，点「开启服务」，系统会弹录屏授权，允许后屏幕上会显示 PIN。

---

## 协议

见 [`docs/protocol.md`](docs/protocol.md)，机器可读真源是
[`packages/protocol/protocol.json`](packages/protocol/protocol.json)。

核心端点：

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/v1/info` | 设备元信息与显示器列表 |
| POST | `/v1/pair` | PIN 换 token |
| GET | `/v1/frame` | 单帧 PNG/JPEG |
| GET | `/v1/stream.mjpg` | MJPEG 实时流 |
| POST | `/v1/record/start` | 无损录制（M2 预留，当前返回 501） |

---

## M0 验证结果

见 [`docs/m0-validation.md`](docs/m0-validation.md)。摘要：

- 协议自测 **14/14 通过**（发现、鉴权、配对、截图、流、错误码）
- 单帧 1280×720 PNG ≈ **153 KB**，本机端到端 **45–54 ms**
- MJPEG 1280×720@30fps ≈ **25.4 Mbps** ← 这个数字决定了 M1 必须上 WebRTC
- Android Host APK **829 KB**

---

## 路线图

| 阶段 | 内容 | 状态 |
|---|---|---|
| M0 | 协议 + 三端骨架 + mock-host 自测 | ✅ 完成（待真机验证） |
| M1 | TLS + 指纹固定、真机联调、配对管理、WebRTC | 待开始 |
| M2 | 无损录制（Host 端编码后下载）、预览优化 | 待开始 |
| M3 | 桌面 Host（Win/mac/Linux）、ADB 旁路 | 待开始 |
| M4 | HDMI 采集卡节点、OCR 文字提取 | 待开始 |

---

## 安全

本项目会在局域网内开一个能取屏幕内容的服务。**请务必先读
[`docs/threat-model.md`](docs/threat-model.md)**。

- 服务默认关闭，必须在大屏上主动开启
- 首次连接需 PIN，连续错 5 次锁 5 分钟
- 不做云中转、不上报遥测、不落盘任何画面
- ⚠️ M0 阶段传输是明文 HTTP，仅用于自测；**M1 补 TLS 之前不要对外发布**

---

## 贡献

欢迎 issue 与 PR。开发环境要求：

- Flutter 3.x（Dart 3.x）
- JDK 17 + Android SDK 34
- 不需要真机也能开发客户端：用 `tools/mock-host`

改协议时请同步修改 `protocol.json`、`docs/protocol.md`、Dart 模型与 Kotlin 常量，
并跑一遍 `selftest.ps1` 与 `flutter test`。

---

## License

[Apache-2.0](LICENSE)
