# ScreenBridge 自建解析后端（三件套）部署说明

把这套服务跑在**你自己的**电脑 / NAS / 小主机上，ScreenBridge App 里
贴的分享链接就发给它换直链播放。四个组件：

| 组件 | 作用 | 对外端口 |
|---|---|---|
| gateway（本仓库自带） | 统一入口，实现 App 的 `/parser?url=` 接口，按来源路由 | 8080 |
| yt-dlp（网关内置） | 通用引擎：YouTube、X、Instagram、快手、小红书、微博等 1500+ 站点 | — |
| Douyin_TikTok_Download_API v4 | 抖音 / TikTok 专用引擎（网关优先用它，失败退回 yt-dlp） | 仅内网 |
| OpenList | 网盘聚合：挂载你自己的阿里/百度/夸克/UC/迅雷/115/123 等网盘 | 5244 |

## Windows 一键部署（最省事）

1. 装好 [Docker Desktop](https://www.docker.com/products/docker-desktop/) 并启动，
   等它显示 Engine running。
2. 在本文件夹里运行 `deploy-windows.ps1`（右键 → 使用 PowerShell 运行；
   若被执行策略拦截，用
   `powershell -ExecutionPolicy Bypass -File .\deploy-windows.ps1`）。
3. 脚本会自动：备齐目录 → 抽取抖音引擎默认配置 → 构建并启动全部服务 →
   等待网关健康检查通过 → 打印要填进 App 的地址
   （`http://<局域网IP>:8080`，可能有多个 IP，挑与手机同一网段的那个）。
4. 抖音 Cookie 是唯一需要手动补的一步：编辑生成的 `douyin-web.yaml`
   换上你自己的抖音 Cookie 后，重新运行脚本即可（不换也能跑，
   抖音走 yt-dlp 兜底、成功率低一些）。

## 快速开始（手动 / 其他系统）

前置：一台能长期开机的机器（Windows / macOS / Linux / NAS 均可），
装好 Docker 与 Docker Compose。

```bash
cd backend
mkdir -p config openlist-data
# 1) 先单独把抖音引擎的配置拷出来（第一次需要）：
docker run --rm evil0ctal/douyin_tiktok_download_api:V4.1.2 \
  cat /app/crawlers/douyin/web/config.yaml > douyin-web.yaml
# 2) 编辑 douyin-web.yaml，把里面的 Cookie 换成你自己浏览器里的抖音 Cookie
#    （这是你自己的账号、只存在你自己的服务器上；不换的话抖音解析会失败，
#     网关会自动退回 yt-dlp，但成功率低一些）
# 3) 启动全部：
docker compose up -d --build
# 4) 自检：
curl http://localhost:8080/health
curl "http://localhost:8080/parser?url=<一条分享链接>"
```

## App 里怎么填

手机与这台机器连同一个局域网（或同一组网），在 App 的
「设置 → 解析服务」里填：`http://<机器的局域网IP>:8080`，保存。
之后贴快手、小红书、微博、YouTube、X 等分享链接即可解析播放；
B 站、YouTube 公开视频与抖音分享链接 App 内已能解析（抖音走 App 内
WebView，页面自行签名），不经过后端。注意：抖音服务端引擎当前被平台
风控拦截（Web 接口要求浏览器实时 a_bogus 签名），网关贴抖音链接会
如实提示改用 App 内解析；TikTok 仍走网关，成功率取决于风控。

## OpenList 怎么用（网盘）

1. 浏览器打开 `http://<局域网IP>:5244`，初始密码在容器日志里
   （`docker logs sb-openlist`）。
2. 在「存储」里逐个添加你自己的网盘账号（阿里、百度、夸克等）。
3. 找到要看的视频文件，复制它的直链（或用 WebDAV 地址），
   粘贴到 App 的源流页播放。

网盘**分享链接**（别人发你的那种）请先在对应网盘 App 里转存到
你自己的空间，再回 OpenList 取直链——网关不会猜测网盘直链，
这是有意保留的合规边界。

## 需要登录态的站点（可选）

个别站点（如 Instagram、X 内容）需要 Cookie 才能提取。
把**你自己**的 cookies.txt（浏览器扩展导出的 Netscape 格式）放到
`backend/config/cookies.txt`，网关会自动带上。注意 config 目录必须可写——yt-dlp 解析后会回写刷新 Cookie，只读挂载会导致解析失败。Cookie 只存在你
自己的服务器上，不经过任何第三方。

### 配对上传 Cookie（免手动拷文件）

不想手动拷文件时，App 可走网关配对接口把你导出的 cookies.txt
发到你自己的网关（与手动放文件等价，落到同一个路径）：

1. `POST /pair/start`（无请求体）→ 返回一次性配对码
   `token`（10 分钟有效，同一时刻只有一个有效，再次发起作废上一个）
   与二维码载荷模板 `payload_hint`
   （`screenbridge://pair?gateway=<gateway_base_url>&token=<token>`，
   App 填入自己连的网关地址与配对码拼二维码）。
2. `POST /pair/claim`，请求体 `{"token": "<配对码>"}` → 校验通过即
   消费配对码（不可重用），返回单次上传令牌 `upload_token`
   （10 分钟有效，只能成功上传一次）。错误/过期/已用的配对码统一
   返回 401 `invalid_token`。
3. `POST /cookies`，请求体
   `{"upload_token": "<上传令牌>", "cookies_netscape": "<cookies.txt 全文>"}`
   → 网关校验 Netscape 格式（每行 7 个 Tab 分隔字段，上限 256KB）
   后原子写入 Cookie 文件路径（权限 0600），响应只报保存的条数，
   永不回传 Cookie 内容，网关日志也不记录。格式错误返回 400 并指出
   行号（不回显内容），此时上传令牌不消费，改好后可在有效期内重试。

写入路径由环境变量 `YTDLP_COOKIES`（或 `COOKIES_FILE`）指定，
docker compose 已默认 `/config/cookies.txt`（即宿主机
`backend/config/cookies.txt`），开箱可用；手动运行网关时需自己设置，
未设置时 `/cookies` 如实返回 503 `not_configured` 并给出配置指引，
不会把 Cookie 写到别处。令牌只存在网关内存里，重启网关即全部失效。
与网关其它接口一样，配对接口只应在局域网/自有组网内使用，
不要把端口转发到公网。

## 磁力任务（可选高级项，需你自己的 qBittorrent）

App 磁力默认零配置：引擎内置、本机下载边下边播，不需要本节的
任何配置。本节是给已有服务器的用户准备的可选高级路线——下载
落到服务器而不是手机：网关转交给你自己的 qBittorrent 下载，
已完成文件进媒体库，App 经网关 Range 文件服务播放（可 seek）。
配置好后，App 磁力页右上角会出现「服务器下载（高级）」入口；
不配置则该入口不出现，默认本机路线不受影响。两条路线都只处理
你自己粘贴的磁力链接，不提供资源搜索/索引/推荐，不内置来源。

1. **启用 qBittorrent Web UI**：在你自己的 qBittorrent 里打开
   「设置 → Web UI」，勾选启用，记下端口，并设置账号密码
   （不要用默认密码）。Web UI 只应在本机/局域网内可达，不要映射公网。
2. **填环境变量**：在 `backend/` 下新建 `.env`（已被 gitignore，不会进仓库），
   按你的实际值填（下面是示例，改成你的）：

   ```bash
   # 示例值，请替换
   QBIT_URL=http://192.168.0.1:8081
   QBIT_USER=admin
   QBIT_PASS=<你的 Web UI 密码>
   # 可选：qBittorrent 已有下载目录时，指向它（宿主机路径，示例）
   MAGNET_DOWNLOAD_HOST_DIR=/data/downloads
   # 可选：qBittorrent 视角的保存路径与网关不同时才填（示例）
   # QBIT_SAVE_PATH=/data/downloads
   ```

   `QBIT_PASS` 只存在网关侧，App 不直连 qBittorrent、拿不到凭据。
   `MAGNET_DOWNLOAD_DIR` 是网关容器内的路径，compose 已默认
   `/magnet-downloads`，一般不用改；要改必须与 compose 的挂载目标一致。
3. **目录挂载**：compose 已把宿主机目录（默认 `backend/magnet-downloads/`，
   或 `MAGNET_DOWNLOAD_HOST_DIR` 指定的目录）挂到网关的
   `/magnet-downloads`。关键是**网关与 qBittorrent 看到同一份文件**：
   要么让 qBittorrent 的下载目录就是这个宿主机目录，要么把
   `MAGNET_DOWNLOAD_HOST_DIR` 指向 qBittorrent 现有的下载目录；
   两边路径写法不同时再用 `QBIT_SAVE_PATH` 告诉 qBittorrent 往哪存。
4. **重启并自检**：`docker compose up -d --build` 后
   `curl http://localhost:8080/health`，看 `magnet` 字段：
   `configured` / `reachable` / `downloadDirReady` 都为 true 即通。
   App 里「设置 → 解析服务」填网关地址后，磁力页即可添加任务
   （创建任务是注册版功能，查看任务与媒体库免费；首次添加有合规确认）。
5. **做种策略**：新任务默认分享率 1.0 或做种 24 小时先到为准，
   可在 qBittorrent 里逐个调整。顺序下载 + 首尾分片优先已开启，
   但当前版本只播放**已完成**文件（边下边播、进播单推流是后续版本）。

**仅局域网**：网关 8080 与 qBittorrent Web UI 端口都不要转发到公网——
网关没有账号鉴权，暴露公网等于替全网开下载服务；外出使用请走
Tailscale 等自有组网。

## 安全须知（重要）

- 这套服务**只应在家庭局域网或你自己的组网（如 Tailscale）内使用**，
  不要把 8080 / 5244 端口转发到公网：网关没有账号鉴权，
  暴露公网等于替全网开解析服务，还有被滥用的法律风险。
- 抖音 Cookie、网盘账号都只配在你自己的服务器上，定期更换；
  建议用不常用的账号，不要用主力账号。
- 平台接口变化时解析会阶段性失效：先 `docker compose pull` 与
  `docker compose up -d --build` 升级各组件，再看对应开源项目的
  issue 区，这是这类工具的常态维护成本。

## 合规口径

与 App 内 `docs/parsing-compliance.md` 一致：解析对象是使用者自己
提供的链接与自己账号里的内容；后端由使用者自建自营，ScreenBridge
不运营公共解析服务、不内置任何平台凭据、不碰 DRM 与付费墙。
