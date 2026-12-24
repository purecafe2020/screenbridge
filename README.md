# ScreenBridge

> 大屏零安装抓取 + 源流解析播放，一条线走完：**抓屏 → 解析 → 截图/录屏 → 下载/分享 → OBS/RTMP 推流**。

**当前版本：v0.32.2**（2026-12-22）。Android + Windows，中文/英文界面。

English summary: ScreenBridge captures an Android TV / projector screen with
**nothing installed on the TV** (ADB wireless debugging), parses source-stream
links you provide (M3U/HLS and public platform links) for playback, screenshot,
recording and download, and hands streams to OBS or your own RTMP endpoint.
Regional presets (HK/TW/JP/KR/SG/MY/TH) and sign-in with your own platform
accounts are built in. Source-visible, dual-track licensed — **not open source**
(see License).

---

## 下载（v0.32.2）

- Android APK / Windows zip / Windows 便携包：
  https://github.com/purecafe2020/screenbridge/releases/tag/v0.32.2
- 官网：https://lnjianlong.com

## 它能做什么

### 抓大屏（电视端零安装）

手机/电脑直接实现 ADB 客户端协议，对电视系统自带的 `adbd` 下发
`screencap`，把画面拉回来：

- 电视端**不装任何 APK**、不常驻服务、不弹通知，只需打开系统
  「开发者选项 → 无线调试」
- 截图、录屏（单段最长 180 秒，可随时停止）、水印、分享卡
- 电视画面推流到你自己的直播间（RTMP，免费；只有画面、无声音，
  推流码只保存在内存）
- 截的是系统合成的真实画面；**DRM/HDCP 受保护内容是黑帧，软件无法绕过**

### 源流解析与播放

粘贴**你自己的**链接，解析成可播放的源流：

- M3U/HLS 直链、IPTV 播单；YouTube / B站 / 抖音 / 快手等公开链接
- 直播与点播统一处理：断流重连续播、解析缓存、限速拉流防断流
- 截图、录屏/切片、下载（音画分离源可合流下载，注册版）
- 熄屏/后台播放（注册版）

### 地区预设与平台登录（v0.32）

- 港/台/日/韩/新/马/泰七地区预设面板：港台新闻直播群、公共台入口、
  TVer / ABEMA / ニコニコ / CHZZK / SOOP / meWATCH / Viu / iQIYI / WeTV /
  TrueID / LiTV 等入口与识别
- 11 个平台可用**自己的账号**在官方页登录（ABEMA/CHZZK/SOOP/meWATCH/
  Viu/iQIYI 国际版/WeTV/TrueID/LiTV/TVer/Niconico，均用平台自有
  邮箱/手机号/ID 账号；页面里的 Google 登录在 App 内会被 Google
  拦截，不要用）；登录态只留本机 WebView 会话，不读取、不导出 Cookie。
  YouTube 不提供 App 内登录（Google 拦截 WebView 登录），游客解析，
  被机器人检查拦下时换网络出口/稍后重试或用自建解析服务
- 需地区网络/账号的内容如实标注；**不提供地区、付费墙或 DRM 绕过**，
  未实测的平台不冒充可用

### 推流与分发

- OBS 一键固定地址交付 + ffmpeg 文件夹循环推流
- 解析直播转推、播单无人循环推流到你自己的 RTMP 地址（注册版，
  首次需合规确认，只推你有权分发的内容）
- 分享卡（带你自己的昵称/签名）、多平台分享渠道按界面语言排序

### 其他

- 磁力任务中心（注册版创建）：内置引擎零配置，贴自己的磁力链接
  边下边播；不提供搜索/索引/内置来源
- 自建解析服务（可选）：自己的服务器、自己的账号，Cookie 只留在
  自己的服务器；不配置也能用，游客解析优先
- Windows 便携模式：exe 同目录放 `portable.txt`，数据进 `portable-data/`

## 不能做

| 场景 | 原因 |
|---|---|
| Netflix / 爱奇艺 / 迪士尼+ 等受保护内容截图 | HDCP/DRM 黑帧，无法绕过 |
| Apple TV / iOS、三星 Tizen / LG webOS / 鸿蒙电视抓屏 | 无公开 ADB 能力 |
| 非智能投影（只有 HDMI 口） | 只是显示器，需要 HDMI 采集卡 |
| 厂商阉割了无线调试的电视 | 无法连接 |
| 付费/VIP/私密/年龄限制内容解析 | 不绕过付费墙与登录墙 |
| 内置侵权源、借用他人账号 | 不提供；只用你自己的链接、账号、文件与端点 |

> 抓屏的唯一硬门槛：电视能开启「无线调试」，且与手机/电脑同一局域网。

## 快速开始

### 电视侧（一次性）

1. 设置 → 关于 → 连点「版本号」7 次，开启开发者选项
2. 开发者选项 → 打开「USB 调试」和「无线调试」
3. 进入「无线调试」，记下 **IP 地址和端口**

### 手机/电脑侧

1. 安装 APK / 解压 Windows 包，与电视同一 Wi-Fi
2. 「开始搜索」或手动输入电视 `IP:端口`
3. 首次连接：在电视上选「使用配对码配对设备」，输入 6 位配对码
   （配对端口与连接端口不同，配对完重新选可连接端点）
4. 进入设备页点「截图」；或在源流页粘贴自己的链接解析播放

## 定价

一次性买断，无订阅：

- 海外：**$19.99**（Gumroad）
- 国内：**¥99.99**（小豆集市）
- 日/韩暂无本地定价，统一走 Gumroad 美元价

免费可用抓屏、截图/录屏、电视画面推流、基础解析播放等；
注册版解锁高级解析、去水印、定时录制、熄屏播放、解析转推、
磁力创建、合流下载等（以 App 内说明为准）。

## 安全提示

开启「无线调试」后，同网段设备在配对码有效期内可申请连接，而 ADB
权限相当高（可执行 shell、安装应用）。**用完请关闭电视的无线调试。**

本项目不做云中转、不上报遥测；登录态只留本机，推流码不落盘。

## 依赖与致谢

抓屏基于 [Kadb](https://github.com/flyfishxu/Kadb)（Apache-2.0），
其上游为 [Dadb](https://github.com/mobile-dev-inc/dadb)（Apache-2.0）；
配对依赖 [spake2-java](https://github.com/Flyfish233/spake2-java)。
完整声明见 [NOTICE](NOTICE)。

## 相关文档

- [`CHANGELOG.md`](CHANGELOG.md) — 版本更新日志
- [`docs/release.md`](docs/release.md) — 发布流程
- [`docs/stream-guide.md`](docs/stream-guide.md) — 自己的 M3U 地址与源流录制
- [`docs/drm-own-content.md`](docs/drm-own-content.md) — 自有内容为何仍截不到
- [`PRIVACY.md`](PRIVACY.md) — 隐私说明

## License

**源码可见、双轨授权，不是开源软件。** 源代码公开可查阅、可自行编译，
但使用权分轨：个人/家庭非商业使用免费；商业使用须事先取得书面授权
或购买授权码。GitHub 显示的 license 类型为 Other。全文见 [LICENSE](LICENSE)。
