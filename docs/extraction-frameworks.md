# 解析框架选型（历史文档，已 superseded）

> **2026-12-25 做减法后失效**：自建解析网关全套（backend/、
> 配对、Cookie 上传、解析转交）已撤除，全部解析在 App 内完成。
> 本文保留作历史选型记录，不再代表现行架构；现行口径见
> docs/parsing-coverage.md 与 docs/parsing-compliance.md。


## 现状（已核查代码）

平台解析器与网盘解析器目前只做两件事：认直链、给引导文案。
真正的解析只有一条路：用户自配的远程解析服务（/parser?url= 接口）。
所以"弱"是结构性的：App 内解析能力为零，全靠外置后端。

## 结论

**能用开源方案实现基本功能，但要分三层，没有哪层是"塞个框架进 App"：**

| 层 | 覆盖 | 方案 | 许可 |
|---|---|---|---|
| App 内直解 | YouTube | youtube_explode_dart（纯 Dart，pub.dev 在维护）：元数据/流/播放列表/字幕，无需 API key。**已落地（2026-12-09，youtube_resolver.dart）：未引第三方库，自研约 200 行 Dart，复用其 ANDROID sdkless 客户端（Innertube player 直连、无 API key、无登录态），只取带直接 url 的合成流（≤720p），不解密签名、不合流** | 宽松（接入前复核 pub.dev 页） |
| App 内直解 | B站 | 无现成 Dart 库；自研 WBI 签名 + playurl（公开算法，BBDown、yt-dlp 同路线），约几百行 Dart | 自研，无外部许可问题 |
| 用户自建后端 | 抖音/快手/小红书/微博/TikTok/X 等 | yt-dlp（1500+ 站点）+ Douyin_TikTok_Download_API（v5 游客身份池） | Unlicense / Apache-2.0 |
| 用户自建后端 | 网盘全家桶 | OpenList（AList 社区分叉）：阿里/百度/夸克/UC/迅雷/115/123/蓝奏/OneDrive 等 40+ 驱动，Docker 一行部署，给直链与 WebDAV | AGPL-3.0（用户自部署未修改版，无分发义务问题） |

App 侧对接点现成：解析服务接口已支持 /parser?url= 风格后端；
要补的只是「服务预设」与 OpenList 的文件浏览 API（二期）。

## 实证记录（B站 WBI 尖刺实验，2026-12-09）

用等价算法在服务器上实测：nav 接口取 WBI 密钥成功、spi 指纹
接口成功；view/playurl 两步被 B 站风控拦截（HTTP 412，机房 IP
典型待遇）。结论有二：
1. 算法路径成立（与 BBDown/yt-dlp 的公开实现一致）；
2. **解析放用户手机侧（家庭网络）比放机房服务器更抗风控**——
   这是 App 内直解层存在的硬理由，后端层也应优先让用户自建
   （自己的 IP、自己的账号 Cookie），而不是我们运营公共解析服务。

## 实证记录（YouTube 解析，2026-12-09）

对告五人《好不容易》（youtu.be/zSKxseO-hto）在服务器上实测：
- watch 页 GET 可达（HTTP 200），ytInitialPlayerResponse 完整，
  playabilityStatus OK，标题/作者/时长（303 秒）与原视频一致；
- 但 WEB 客户端的 streamingData 里 **formats 为空，adaptiveFormats
  22 条全无 url、也无 signatureCipher**（走 serverAbrStreamingUrl
  的 SABR 路线）：WEB 端直链提取已死，解析必须走 Innertube
  player 接口的 ANDROID 客户端（youtube_explode_dart 的默认路线），
  它才给带直接 url 的合成流；
- 本机准备环境的出口代理拦截了到 youtubei 的 POST（策略拒绝，
  非 YouTube 拦截），所以最后一跳（ANDROID 客户端取合成流）与
  B 站一样，需用户在家庭网络真机上测一次才算打通；
- 解析逻辑已用该视频的真实响应结构做单测锁定：无合成流时如实
  报错、不硬拼；v1 只取 ≤720p 合成流，1080p（itag 137 + 140
  分离流）需合流，是二期。

## 维护成本（必须算进决策）

这类解析是与平台风控的长期拉锯战：
- 调研样本：近一个月抖音相关开源仓库的技术 issue 中约三成是
  403 / 验证弹窗 / 签名失效（来源：everyinfra 2026-11 实测统计）；
- 头部项目 MediaCrawler（7.1 万星）已于 2026-12-05 因合规归档删库，
  另一个抖音仓库 2026-06 因合规审查清空。依赖随时可能消失。

对策：解析做成可替换的插件层（现有 resolver 注册表正是这个形状），
签名器与解析器分离、可独立更新；后端给的是 Compose 打包，
上游更新跟着换镜像版本，App 本体不陪葬。

## 落地顺序

1. **App 内**：YouTube（接库）+ B站（自研 WBI 解析器 + 单测）。
   覆盖双市场各一个最大头，零后端、零新增账号风险。
2. **后端包**：✅ 已落地（backend/ 目录）：Docker Compose
   （自研统一网关 + yt-dlp 内置 + Douyin_TikTok_Download_API v4
   + OpenList）+ 部署说明 backend/README.md。网关实现 App 已有的
   /parser?url= 接口并回传播放头（App 侧已透传）。抖音选 v4 而非
   v5：v5 是带 PostgreSQL/Redis 的重型全家桶，个人解析场景过重；
   v4 同步接口够用，代价是使用者要在自己服务器上配自己的抖音
   Cookie。网盘分享链接网关不猜直链，如实指引 OpenList 转存路径。
3. **二期**：OpenList 文件浏览对接（网盘当媒体库逛）、YouTube
   高清音视频分离合成、B站 DASH 多清晰度选择 UI。

## 合规口径（与 docs/parsing-compliance.md 一致）

解析对象始终是用户自己提供的链接、用户自己账号里的内容；
后端由用户自建自营，App 不内置任何平台凭据、不运营公共解析服务、
不碰 DRM 与付费墙。平台条款风险在部署说明里如实告知用户。
