# ScreenBridge 隐私政策

更新日期：2026-12-10

ScreenBridge（以下简称"本应用"）是一款把安卓电视 / 投影画面捕获到手机、
平板或电脑上的工具。本政策说明本应用处理哪些信息、如何处理。先说结论：

**本应用没有账号体系，不含广告，不含任何统计、分析或广告 SDK，
不收集、不上传你的截图、录像和文件。**

## 一、只存在你设备上的数据

以下数据仅保存在你的设备本地，不会上传到任何服务器：

- 你捕获的截图、录像，以及解析后下载的文件（保存在系统相册或你
  自选的文件夹中）；
- 你的设置与偏好：语言、水印设置、昵称与签名、频道收藏、地址历史、
  你配置的解析后端地址；
- 授权状态（激活成功后保存在本机的凭证）。

卸载应用即一并删除。

## 二、本应用的网络通信（逐项列明）

1. **连接你的电视**：通过局域网内的 ADB 无线调试协议，连接你自己
   的安卓电视 / 盒子 / 投影。通信只发生在你的局域网内。
2. **授权验证**（仅当你输入授权码时）：把授权码和一个设备标识发送
   到激活服务器，用于验证授权码真伪，并执行"一码最多激活 2 台
   设备"的计数。通过 Gumroad 购买的授权码，会向 Gumroad 官方接口
   核验。除此之外不发送任何其他信息。
3. **检查更新**：向 GitHub 读取最新版本信息；你确认更新后下载安装
   包，并在安装前校验其 SHA-256 哈希。
4. **源流解析**：
   - B 站、YouTube 的公开视频由本应用在你的设备上直接向平台请求
     解析，链接不经过任何中间服务器；
   - 其他平台与网盘链接，只有在你**自行配置了自建解析后端**时，
     才会发送到**你配置的那个地址**（你自己电脑 / NAS 上的服务）；
     未配置时不会发送给任何人；
   - 你输入的播放列表（M3U 等）地址由你的设备直接访问。
5. **Star 计数**：设置页会向 GitHub 读取本仓库的公开 Star 数，
   仅用于决定是否显示推广入口，不发送你的个人信息。

## 三、权限说明

| 权限 | 用途 |
|---|---|
| 网络访问 / 网络状态 / Wi-Fi 状态 | 连接电视、解析与播放源流、检查更新 |
| 局域网访问 / Wi-Fi 多播 | 在局域网内发现并连接你的电视设备 |
| 请求安装应用包 | 安装你确认下载的更新包（仍需你手动确认） |
| 存储（仅 Android 9 及以下） | 把截图保存到系统相册；Android 10 起改用系统媒体库接口，不再需要此权限 |

## 四、第三方服务

本应用会与以下第三方服务发生上述有限通信，它们对数据的处理适用
各自的隐私政策：GitHub（版本信息与 Star 数）、Gumroad（授权核验，
仅限 Gumroad 渠道购买的授权码）、Cloudflare（激活服务器的运行
平台）。本应用不向任何第三方出售或共享你的个人信息——因为我们
根本不持有。

## 五、未成年人

本应用是通用工具软件，不面向未成年人收集任何信息（同样因为
不收集任何人的信息）。

## 六、政策更新与联系

本政策如有变更，会在本页面更新并注明日期。
如对隐私有任何疑问，请联系：admin@lnjianlong.com，
或在 GitHub 仓库提交 Issue：
https://github.com/purecafe2020/screenbridge

---

## Privacy Policy (English summary)

Effective: 2026-12-10

ScreenBridge has **no accounts, no ads, and no analytics or tracking
SDKs**. It does not collect or upload your captures, recordings, or
files. Captures, downloads, settings, and preferences stay on your
device and are removed when you uninstall.

Network traffic is limited to: (1) connecting to your own Android TV
over your LAN via ADB wireless debugging; (2) license verification —
only when you enter a license code, the code plus a device identifier
are sent to the activation server to verify it and enforce the
2-device limit (Gumroad-issued codes are verified against Gumroad's
official API); (3) update checks against GitHub, with SHA-256
verification before install; (4) stream parsing — Bilibili and YouTube
public videos are resolved on-device directly with the platforms,
other links are sent only to a self-hosted backend **you** configure
(never to us), and playlists are fetched by your device directly;
(5) reading the repo's public GitHub star count.

Contact: admin@lnjianlong.com ·
https://github.com/purecafe2020/screenbridge
