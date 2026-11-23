# M0 验证记录

> M0 的目的不是做出能用的产品，而是用最小代价回答三个「会不会白干」的问题。
> 本文记录实测数据与**未验证项**。后者同样重要 —— 不要把「编译通过」当成「能跑」。

## 结论

| # | 待验证问题 | 结论 | 依据 |
|---|---|---|---|
| 1 | 一套协议能否同时支撑「发现 + 配对 + 鉴权 + 单帧 + 流」 | ✅ 成立 | mock-host 自测 14/14 通过 |
| 2 | `FrameSource` 抽象能否让不同 Host 后端复用同一客户端 | ⏳ 部分验证 | 协议层已证；Android Host 已实现同协议但未真机联调 |
| 3 | MJPEG 能否撑住 1080p 实时预览 | ❌ 不能 | 720p30 实测 25.4 Mbps，见下 |

**结论：M0 达成，可以进入 M1，但 M1 必须包含 WebRTC。MJPEG 保留为降级通道。**

---

## 实测数据

环境：Windows 本机（loopback），Dart 3.13.7，mock-host 1280×720@30fps。

| 指标 | 数值 | 说明 |
|---|---|---|
| 单帧 PNG 体积 | 153 KB | 1280×720，压缩后 |
| 单帧端到端延迟 | 45–54 ms | 收到时刻 − `X-SB-Ts`；loopback，不含 Wi-Fi |
| MJPEG 码率 | **25.42 Mbps** | 1280×720@30，4 秒采样 |
| 4 秒数据量 | 13.2 MB | — |
| 加密开销 | 0 | M0 无 TLS |

### 这个码率意味着什么

- Wi-Fi 5 实际可用吞吐通常是协商速率的 30–60%，家用环境常在 150–300 Mbps 波动，
  但**单设备长时间稳定跑 25 Mbps 已经很勉强**，信道拥挤时必然掉帧。
- 升到 1080p30 后体积约为 2.25 倍 → **约 55–60 Mbps**，不可用。
- 因此：
  - MJPEG 定位为 **first-light / 降级通道**，默认 720p15 + quality 70
  - **M1 必须实现 WebRTC**（H.264 硬编硬解，1080p30 约 4–8 Mbps）

> 补充：mock-host 出的是 PNG 且未做帧间优化，真实 Host 出 JPEG 会略小，
> 但量级结论不变 —— JPEG 相比 H.264 仍有 3–5 倍差距。

---

## 自测覆盖清单

`tools/mock-host/selftest.ps1` 覆盖 14 项，全部通过：

| 项 | 校验 |
|---|---|
| info.protocol | 协议版本 = 1 |
| info.monitors | 至少返回 1 个显示器 |
| frame without token | 未认证取帧返回 401 |
| wrong PIN rejected | 错误 PIN 返回 `PIN_MISMATCH` |
| pair returns token | 返回 64 hex 字符令牌 |
| frame HTTP | 200 |
| frame size | < 3 MB |
| e2e latency | < 300 ms |
| PNG signature | `89 50 4E 47 0D 0A 1A 0A` |
| PNG decodable | 可被系统解码器解析，尺寸正确 |
| MJPEG received bytes | > 100 KB |
| MJPEG bitrate baseline | 记录基线 |
| MJPEG boundary | 正确分隔符 |
| record/start not implemented | 返回 501 |

## 构建与静态检查

| 项 | 结果 |
|---|---|
| `dart analyze packages/protocol` | No issues |
| `dart analyze tools/mock-host` | No issues |
| `flutter analyze apps/mobile` | No issues |
| `flutter test apps/mobile` | 8/8 通过 |
| `gradlew assembleDebug hosts/android-tv` | BUILD SUCCESSFUL，APK 829 KB |

---

## 未验证项（重要）

必须如实记录，避免「以为做完了」。

| 项 | 状态 | 风险 |
|---|---|---|
| **Android TV 真机运行** | ❌ 未验证 | 无可用设备。`MediaProjection` 授权流程、`foregroundServiceType` 声明、Android 14 的 Callback 时序都只在编译层验证过 |
| **手机 ↔ 电视真实联调** | ❌ 未验证 | UDP 广播能否穿透目标路由器、Wi-Fi 下 MJPEG 实际体验均未知 |
| **iOS 端** | ❌ 未构建 | 无 macOS 环境。`gal` 与本地网络权限需真机验证 |
| **多显示器** | ⚠️ 仅逻辑 | Android 侧恒为单显示器，接口保留 |
| **TLS / 指纹固定** | ❌ 未实现 | M0 明文，见 threat-model |
| **长时间录屏内存** | ⚠️ 未压测 | 已按「单帧即回收」实现，但未跑过 10 分钟以上 |

---

## 下一步（M1 起点）

1. 在真实 Android TV / 盒子上跑通 Host，重点验证：
   - 授权弹窗与前台服务类型声明
   - 服务被杀后 token 与 PIN 的重建
   - `acquireLatestImage` 在低端盒子上的帧率
2. 引入 TLS + 自签证书 + 首次配对指纹固定（TOFU）
3. WebRTC（`webrtc-rs`/原生 + `flutter_webrtc`），MJPEG 保留降级
4. 客户端「已信任设备」列表与单独撤销
