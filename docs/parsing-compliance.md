# 解析合规说明（随 App 与 README 一同公开）

ScreenBridge 的源流解析遵循以下边界，代码与产品行为均可核查：

1. **只解析用户自己提供的内容**：用户粘贴的链接、导入的播单文件，
   仅此而已。App 不内置、不推荐、不分发任何节目源或侵权内容。
2. **不碰 DRM**：遇到 SAMPLE-AES 等内容保护方案如实报错，不解密、
   不绕过。支持的 AES-128 是 HLS 标准里用于传输保护的普通加密，
   密钥由源播单自身提供（#EXT-X-KEY），属于正常播放/录制范畴。
3. **不绕过付费墙与登录**：需要凭据的资源，用户用自己的账号在
   官方渠道获取；App 不代登录、不共享凭据。
4. **不外传用户数据**：播单地址、解析记录只存本地。可选的远程解析
   服务只处理用户明确粘贴的公开分享页链接，且带凭据的播单
   （如含 token 的地址）不会被发往第三方解析（代码层有专门判断）。
5. **录制内容仅供个人使用**：录制/截图功能用于个人时移、留存与
   再创作，用户对外发布时应自行确认权利与平台规则；分享流程中
   的编辑（打码等）正是为合规发布准备的工具。

如权利方认为某个解析行为越界，请通过仓库 Issue 或客服邮箱联系，
我们会优先处理。

## 底线 → 代码落点对照（维护者核查表）

每条底线必须有代码落点，没有落点的底线不算数。新增解析器时先补此表。

| 底线 | 代码落点 |
|---|---|
| 只解析用户粘贴的链接，不批量抓取 | 各 resolver 的 resolve() 只接受单条用户输入；B 站解析器不提供频道/搜索/批量入口，分集上限 20；YouTube 解析器只接受单条视频链接（watch / youtu.be / Shorts 等） |
| 不碰 DRM | hls_recorder / stream_frame 对 SAMPLE-AES 等如实抛错；解析器不处理任何 DRM 方案 |
| 不绕过付费墙/会员/地区限制 | B 站解析器只用游客身份（buvid 由公开指纹接口下发、仅存内存）；playurl 无 durl（需登录/大会员/付费）时如实报错，不伪造身份、不借用 Cookie；YouTube 解析器先用公开 Innertube 接口游客解析（多游客客户端依次重试，无 API key）；游客全部失败且原因是机器人检查/要求登录、且用户已在设置里用自己的账号登录过 YouTube 时，才借 WebView 登录会话在 youtube.com 页面上下文里重试一次（TVHTML5/MWEB/VISIONOS，见下行）；playabilityStatus 非 OK（会员/年龄验证/私密等真权限问题）或各客户端都无可用流时转交用户自己的解析服务、仍失败如实报错；不解密签名（signatureCipher 格式一律不取）；真合流播放只用接口直接给出的分离音视频流地址同播，不拼接、不改写地址；直播只取接口给出的 hlsManifestUrl |
| 不代登录、不存凭据 | 全部解析器不要求用户输入任何平台账号密码（登录只发生在平台官方页面里）；游客指纹不落盘、不跨启动；播放头只含公开防盗链 Referer/UA |
| YouTube 只用用户自己的账号登录态 | YoutubeResolver 游客优先不变；仅当游客全部失败且失败分类为机器人检查（botCheck）或要求登录（loginRequired）、且本机开关 `.sb_yt_login` 开启（用户在设置「登录 YouTube（自己的账号）」里经官方页面登录并确认）时，才经 web_page.dart 的 evalWebPage 在 youtube.com 页面上下文里以用户自己的会话 POST Innertube player（TVHTML5→MWEB→VISIONOS，credentials:'include'，SAPISIDHASH 只在页面内计算、只发往 YouTube 自己）；Cookie 只留在 WebView 会话，App 不读取（页面内算哈希除外）、不导出、不落盘、不进日志/诊断（诊断只记 auth=webview 与客户端名）；开关关闭时机器人检查报错附「可在设置里登录自己的 YouTube 账号后重试」引导，停用开关只停止借用、不清除 WebView 会话（设置页文案如实说明，彻底退出在 YouTube 页面内操作）；付费/会员/私密/年龄限制借登录态拿不到仍如实报错并注明「登录解析也未成功」，不绕过；单链接手动触发，不批量 |
| 带凭据的地址不发第三方 | RemoteParserResolver.canHandle 只认领明确的网盘/社交分享页域名；含凭据的播单走本地 M3U 解析（v0.14.0 回归修复） |
| 本机能解的不外送 | detect 优先级：B 站、YouTube、抖音、通用平台分享页 App 内解析排在解析服务之前，本机直连 |
| 通用平台 WebView 解析同抖音底线 | WebShareResolver（X/Instagram/Facebook/Reddit/TikTok/Threads/Twitch/快手/微博/小红书/西瓜/头条/皮皮虾/学习强国/央视频）与抖音共用 web_page.dart 隐藏 WebView 层：只打开用户粘贴的单个分享链接、只读探针、提取页面已暴露地址（平台 JSON 键/og:video/JSON-LD/<video>/已加载资源）；不伪造签名、不读 Cookie、不绕登录墙/付费墙/地区限制；Reddit HLS 派生验证可达才用、失败回退原地址。优酷/爱奇艺/芒果TV/腾讯视频等 DRM/付费墙平台不在 App 内认领，番茄/喜马拉雅等闭源平台永不解析（见 docs/parsing-coverage.md） |
| 回退链不扩大外送范围 | App 内解析失败自动转交解析服务仅限已知平台分享页域名（resolveViaBackendOrThrow 按 host 精确匹配）；带凭据播单永不外送；抖音登录墙/验证码/已删除不转交（后端同样解不了，不激怒风控）；解析服务也失败时抛回原始诚实错误并注明已转交 |
| 抖音 WebView 解析不伪造签名；水印处理透明 | DouyinResolver 用系统 WebView（Android）/ WebView2 隐藏加载（Windows，运行时缺失时如实报错并引导安装，不崩溃、不静默改走后端）打开用户粘贴的单个分享链接，页面 JS 自行运行；桥里只读评估页面自身数据（全局变量/<video>/已加载资源），不改页面行为、不读取/导出 Cookie。播放地址优先页面暴露的无水印档位（play_addr/bit_rate/download_no_watermark_addr）；带水印标记（playwm/logo_name）时派生无标记变体且必须验证可达才用，验证失败回退原始带水印地址，download_addr 垫底。通用平台同理：TikTok playAddr、快手 mainMvUrls、小红书 originVideoKey 等明示无水印档优先，downloadAddr 等带水印档垫底不作清晰度档；只选平台公开暴露的档位，不做像素级去水印/遮挡。登录墙/验证码/下载引导页/私密/已删除如实分类报错并附诊断摘要（classifyDouyinPage）；瘦身壳页自动换页面形态重试（移动分享页→桌面视频页→iesdouyin 直达）。仍不绕 DRM/付费/登录。服务端抖音引擎被风控拦截时网关返回专属提示，引导 App 内解析 |
| 微信视频号只用用户自己的元宝登录态 | WechatChannelsResolver 在腾讯元宝官方页面上下文里以用户自己的登录态调元宝解析接口（get_parse_result），再调 finder-preview get_feed_info 拿 videoUrl 与 decodeKey；登录经官方登录页（Android 原生 WebView Activity / Windows 内嵌 WebView2），Cookie 只留在 WebView 会话，App 不读取、不导出、不发往腾讯以外任何地方；不用任何第三方解析服务（其背后是他人账号）。只解用户自己能看的公开内容，付费/会员/私密/已删除/地区限制如实分类拒绝（wxFeedErrorMessage）。文件头 ISAAC64 解密只用 feed 接口返回给已授权会话的 decodeKey（类同 HLS AES-128 密钥在播放列表），本机 loopback 解密代理边拉边解、只绑 127.0.0.1；单链接手动触发，不批量。登录态失效抛 YuanbaoLoginRequiredException 引导重新登录，不借用他人凭据 |
| 播放 TLS 校验默认开启，跳过校验仅限单次兜底且透明 | 播放器默认 `tls-verify=yes` 并喂内置 Mozilla CA 包（`assets/cacert.pem`，MPL-2.0）；仅当证书校验失败且带 CA 仍失败时，才对该次播放重试一次 `tls-verify=no`，状态栏如实说明，下次 open 自动恢复校验。取舍：跳过校验的单次播放存在中间人风险，但只影响用户自己贴的公开播放地址、不携带凭据/Cookie，且不跳过就完全播不出；绝不全局静默关闭 |
| 无人推流直播与转推同一闸门 | 播单循环推流（loop_push.dart）为注册版，复用 relayGate + 首次合规确认；来源只能是用户自选的本地文件 / 自加的 HLS 地址 / 最近播放频道，目标只能是用户填写的 RTMP 地址，推流码内存-only 不落盘，播单仅存元数据；无内置内容、无平台账号打通；本地文件只 remux H.264+AAC，其他编码如实跳过记日志；电视画面为直播源不进播单 |
| 个人包装只加自己品牌 | 封面卡/片头片尾/昵称 Logo 均为用户自己的素材与标识；不提供去除、遮挡他人水印或品牌标识的功能；多通道推流每路推流码内存-only，平台预设只填地址模板，抖音/快手/视频号无权限时不假装打通 |
| 解析失败如实报错 | 全部解析路径以 StreamSourceException 呈现真实原因，不伪造结果、不静默降级到可疑来源 |
| 后端用户自建自营 | 解析服务地址由用户在设置中填写；App 不内置任何公共解析服务地址，不运营解析后端 |
| 后端网关只做提取不做转存 | backend/gateway 只返回直链与播放头，不下载/不保存媒体；网盘域名如实返回 OpenList 指引，不猜测直链 |
| 整文件下载防滥用（安全向，非付费墙） | 单文件手动触发、无批量/全部下载入口、同时只允许一个任务；首次下载前一次性合规确认（DownloadGuard）；每日量上限 20 个文件 / 10 GiB，按完成量计、跨日清零（DownloadQuota）；免费/注册一视同仁 |
| 解析结果整文件下载不扩大来源范围 | 下载只作用于解析器已合规取得的直链（StreamDownloader），与播放同一来源、同一播放头；HLS 列表不是文件，完整保存走既有录制管线，不另开通道 |
| 后端凭据只在用户自己服务器 | 抖音 Cookie / yt-dlp cookies.txt / OpenList 网盘账号都在使用者自建环境；App 与网关代码不内置任何凭据；backend/.gitignore 拦截凭据文件入库 |

## 直播推流 / 转推 / 切片（v0.18）

6. **电视画面推流只推自己的画面**：把已连接电视的画面推到用户自己
   填写的 RTMP 地址（用户自己的直播间）。受 DRM 保护的内容系统
   层面截不到，推流同样是黑屏，不绕过。
7. **转推只转用户有权分发的内容**：来源只能是用户自己解析输入的
   那一条流，目标只能是用户自己填写的 RTMP 地址与推流码。App
   不内置任何直播源、不与任何平台账号打通、不提供直播目录；
   产品文案只说「转推你有权分发的内容」，不以转播他人内容为卖点。
8. **切片与录制同一底线**：切片截取的是用户正在播放的直播最近
   约 60 秒，个人留存与再创作；对外发布时用户自行确认权利。

| 底线 | 代码落点 |
|---|---|
| 转推是注册版功能且需合规确认 | `License.canRelayStream` + `RelayConsent`（首次显式确认、持久化）；`relayGate()` 纯判定在 `live_push.dart`，界面与编排层双重把关 |
| 转推来源/目标全由用户提供 | `LivePushSession.startRelay` 只接受调用方传入的当前解析流 URL 与用户填写的 `RtmpTarget`；代码内无任何内置源地址或平台推流模板账号 |
| 同时只允许一路推流 | `LivePushSession._ensureNoActive` 全局互斥（电视推流与转推互斥） |
| 转推内容不落盘 | 转推管线分段只在内存中解复用后即发，不写文件；切片缓冲与之独立且停播即删 |
| 推流码不落盘、不进日志、界面脱敏 | `PushTargetStore` 只存服务器地址；`RtmpTarget.masked/toString` 永远脱敏；输入框默认隐藏 |
| 电视推流不绕 DRM | 走系统 `screenrecord`，与截图/录屏同一系统边界；黑屏如实呈现 |
| 推流失败如实报错 | RTMP 握手/connect/publish 任一步被拒即抛错并显示原因，不假装已开播 |
