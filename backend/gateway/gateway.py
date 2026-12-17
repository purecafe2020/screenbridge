#!/usr/bin/env python3
"""ScreenBridge 自建解析网关。

职责：给 ScreenBridge App 提供它已经会说的 /parser?url= 接口，
把不同来源的分享链接路由到合适的开源引擎，再把结果统一成
{"code":200,"data":{"url":..., "title":..., "headers":{...}}}：

- 抖音 / TikTok：优先交给同 Compose 里的 Douyin_TikTok_Download_API
  （v4 同步接口），失败再退回 yt-dlp；
- 其余站点：yt-dlp（1500+ 站点）；
- 网盘分享链接不在这里猜：网盘走 OpenList（用户挂载自己账号后拿直链），
  网关对网盘域名如实返回「请用 OpenList」提示，不假装能解。

合规与安全：
- 只部署在使用者自己的机器 / 局域网里，不内置任何账号与 Cookie；
  需要登录态的站点，Cookie 由使用者放在自己服务器的 cookies.txt。
- 配对上传（/pair/*、/cookies）：一次性短时令牌换取单次上传机会，
  使用者把自己导出的 Netscape cookies.txt 发到自己网关的
  COOKIES_FILE 路径（0600 原子落盘）；网关不记录、不回传 Cookie 内容。
- 解析只做「链接 → 可播放地址」的提取，不下载、不转存媒体文件。
- 磁力（/magnet/*、/library/*）：只处理使用者自己粘贴的磁力链接，
  下载引擎是使用者自己的 qBittorrent，文件只落在使用者自己的下载
  目录；网关不提供资源搜索/索引，不内置任何来源。qBittorrent
  凭据只存在网关配置（环境变量）里，永不下发给 App。
- 默认只应监听局域网；切勿把端口直接暴露到公网。
"""

import base64
import json
import mimetypes
import os
import re
import secrets
import shutil
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DOUYIN_API_BASE = os.environ.get("DOUYIN_API_BASE", "").rstrip("/")
# Cookie 文件路径：compose 注入 YTDLP_COOKIES=/config/cookies.txt；
# 手动运行时也可用 COOKIES_FILE 指定同一路径。未配置时 /cookies
# 如实拒绝（不猜路径、不写到别处）。
COOKIES_FILE = (os.environ.get("YTDLP_COOKIES")
                or os.environ.get("COOKIES_FILE", ""))
DOUYIN_CONFIG_FILE = os.environ.get("DOUYIN_CONFIG", "")
PORT = int(os.environ.get("GATEWAY_PORT", "8080"))

# 磁力 / 媒体库配置（全部可选；未配置时 /magnet/* 如实返回
# not_configured + 配置指引，解析功能不受影响）：
#   QBIT_URL            qBittorrent Web UI 地址，如 http://192.168.0.1:8081
#   QBIT_USER/QBIT_PASS qBittorrent Web UI 账号密码（只存网关侧）
#   MAGNET_DOWNLOAD_DIR 网关能读到的下载目录（与 qBittorrent 下载目录
#                       同一物理目录；媒体库扫描与文件服务只限此目录内）
#   QBIT_SAVE_PATH      可选：添加任务时传给 qBittorrent 的 savepath
#                       （qBittorrent 视角的路径，与网关容器内路径不同时用）
QBIT_URL = os.environ.get("QBIT_URL", "").rstrip("/")
QBIT_USER = os.environ.get("QBIT_USER", "")
QBIT_PASS = os.environ.get("QBIT_PASS", "")
MAGNET_DOWNLOAD_DIR = os.environ.get("MAGNET_DOWNLOAD_DIR", "")
QBIT_SAVE_PATH = os.environ.get("QBIT_SAVE_PATH", "")

DOUYIN_HOSTS = ("douyin.com", "tiktok.com", "iesdouyin.com")
CLOUD_HOSTS = (
    "pan.baidu.com", "aliyundrive.com", "alipan.com", "quark.cn", "uc.cn",
    "115.com", "123pan.com", "123684.com", "xunlei.com", "weiyun.com",
    "lanzou", "ctfile.com", "cowtransfer.com", "caiyun.139.com",
)


def route_for(url: str) -> str:
    """按域名决定路由：'douyin' / 'cloud' / 'ytdlp'。纯函数，可单测。"""
    u = url.lower()
    if any(h in u for h in DOUYIN_HOSTS):
        return "douyin"
    if any(h in u for h in CLOUD_HOSTS):
        return "cloud"
    return "ytdlp"


def _clean_douyin_url(url: str) -> str:
    """playwm→play 并剥 logo_name 叠加参数。纯函数。"""
    url = url.replace("/playwm/", "/play/").replace("playwm?", "play?")
    parts = urllib.parse.urlsplit(url)
    query = [
        (k, v) for k, v in urllib.parse.parse_qsl(parts.query, keep_blank_values=True)
        if k != "logo_name"
    ]
    return urllib.parse.urlunsplit(
        parts._replace(query=urllib.parse.urlencode(query)))


def _watermark_rank(key: str, url: str) -> int:
    """2=明示无水印，1=未知，0=已知带水印。纯函数。"""
    k = key.lower()
    u = url.lower()
    if ("no_watermark" in k or "nowatermark" in k or k.startswith("nwm_")
            or "srcnomark" in k or "srcnowark" in k
            or k in ("playaddr", "mainmvurl", "mainmvurls")):
        return 2
    if (k in ("downloadaddr", "download_addr") or k.startswith("wm_")
            or "/playwm/" in u or "playwm?" in u or "logo_name=" in u
            or "wm_video" in u):
        return 0
    return 1


def extract_douyin_url(obj) -> str | None:
    """从 Douyin API 的 hybrid 响应里挑可播放地址。纯函数，可单测。

    无水印优先：nwm_*/download_no_watermark_addr/playAddr
    等明示无水印字段 > 未知 > download_addr/playwm/logo_name
    带水印；只剩带水印时派生 play 并剥 logo_name。
    """
    found: list[tuple[int, int, str]] = []

    def walk(node, key_hint=""):
        if isinstance(node, dict):
            for k, v in node.items():
                # url_list 是容器键，保留父键（play_addr/
                # download_addr）作水印判定依据
                walk(v, key_hint if k == "url_list" and key_hint else k)
        elif isinstance(node, list):
            for v in node:
                walk(v, key_hint)
        elif isinstance(node, str):
            s = node.strip()
            if s.startswith("http"):
                # play/play_addr 键优先于泛化 url 键
                key_bonus = 1 if "play" in key_hint.lower() else 0
                found.append((_watermark_rank(key_hint, s), key_bonus, s))

    walk(obj)
    if not found:
        return None
    found.sort(key=lambda item: (item[0], item[1]), reverse=True)
    rank, _, url = found[0]
    return _clean_douyin_url(url) if rank == 0 else url


def pick_ytdlp_stream(info: dict) -> tuple[str, dict] | None:
    """从 yt-dlp extract_info 结果里挑「音画合一」的最佳格式。纯函数，可单测。

    只取同时带音视频轨的单个文件（App 播放器直接能播），优先 mp4、
    同容器取最高分辨率；只有分离流时返回 None（不硬拼）。
    返回 (url, headers)。
    """
    headers = dict(info.get("http_headers") or {})
    formats = info.get("formats") or []
    muxed = [
        f for f in formats
        if f.get("url")
        and f.get("vcodec") not in (None, "none")
        and f.get("acodec") not in (None, "none")
    ]
    if muxed:
        def score(f):
            # TikTok/Douyin 的 download 格式带水印：无水印
            # 优先于清晰度，只有带水印时才用它。
            marker = " ".join(
                str(f.get(k) or "")
                for k in ("format_id", "format_note", "format")
            ).lower()
            watermarked = (
                "download" in marker or "watermark" in marker
                or "/playwm/" in f["url"] or "logo_name=" in f["url"]
            )
            return (
                0 if watermarked else 1,
                1 if f.get("ext") == "mp4" else 0,
                f.get("height") or 0,
                f.get("tbr") or 0,
            )

        best = max(muxed, key=score)
        merged = dict(headers)
        merged.update(best.get("http_headers") or {})
        return best["url"], merged
    # HLS master playlist 兜底：清单本身带音轨 rendition，
    # App 的 libmpv 能直接播（X/Facebook 部分内容只有 HLS）。
    hls = [
        f for f in formats
        if f.get("url")
        and (f.get("protocol") in ("m3u8", "m3u8_native")
             or ".m3u8" in f["url"])
    ]
    if hls:
        best = max(hls, key=lambda f: (f.get("height") or 0, f.get("tbr") or 0))
        merged = dict(headers)
        merged.update(best.get("http_headers") or {})
        return best["url"], merged
    # 单格式结果（info 本身就是一条流）：X/Instagram/小红书等
    # 提取器常只给一条 mp4 且不填 codec 字段，扩展名对就采用。
    if info.get("url") and (
        info.get("vcodec") not in (None, "none")
        or info.get("ext") in ("mp4", "m3u8")
        or ".mp4" in info["url"]
        or ".m3u8" in info["url"]
    ):
        return info["url"], headers
    # 播放列表型结果（频道/合集链接）：取第一个条目再挑一次，
    # 不展开整表（App 只播用户贴的这一条）。
    entries = info.get("entries") or []
    for entry in entries:
        if isinstance(entry, dict):
            picked = pick_ytdlp_stream(entry)
            if picked:
                return picked
    return None


def classify_ytdlp_error(message: str) -> str:
    """把 yt-dlp 的英文报错翻译成可行动的中文提示（纯函数，可单测）。

    解析失败最常见三类：需要登录 Cookie、服务器连不上该站点、
    内容本身不可见。提示直接回给 App 显示，用户能自助排查。
    """
    m = message.lower()
    if any(k in m for k in (
        "not available in your country", "not available in your region",
        "geo-restricted", "geo restricted", "blocked in your country",
        "地区", "所在国家", "お住まいの地域", "海外からは",
        "국내에서만", "지역 제한",
    )):
        return "该内容有地区限制：解析服务器所在地区看不到这个视频（本工具不绕地区限制）"
    if any(k in m for k in (
        "video unavailable", "has been removed", "was deleted",
        "does not exist", "not found", "404", "已删除", "不存在",
    )):
        return "内容不存在或已被删除/设为私密，链接可能已失效"
    if "not a bot" in m or "confirm you're not" in m:
        return "站点要求验证访问者身份：把你自己浏览器的 cookies.txt 放到 backend/config/ 后重试（见 backend/README）"
    if any(k in m for k in (
        "login", "sign in", "cookies", "authentication",
        "private", "not available for", "age-restricted", "confirm your age",
        "ログイン", "로그인",
    )):
        return "该站点需要登录态：把你自己浏览器的 cookies.txt 放到 backend/config/ 后重试（见 backend/README）"
    if any(k in m for k in (
        "timed out", "timeout", "connection", "network",
        "name or service not known", "getaddrinfo", "ssl",
        "unable to download webpage",
    )):
        return "解析服务器连不上该站点：确认部署机器能打开这个网站（海外站点常需代理）"
    if "rate" in m or "429" in m or "too many" in m:
        return "被站点限流：稍等几分钟再试，或配上自己的 Cookie"
    if "unsupported url" in m or "no video" in m:
        return "这个链接里没有可提取的视频（可能是图文/专栏，或链接已失效）"
    return "提取失败：链接可能已失效，或站点改版导致提取器暂时失效（可更新 yt-dlp 后重试）"


DOUYIN_RISK_HINT = (
    "抖音风控拦截了服务端解析（Web 接口要求浏览器实时签名，服务端模拟签名已失效）。"
    "请在 App 内直接贴抖音链接解析（App 内 WebView 解析），"
    "或用引导模式在抖音里复制直链后粘贴播放。"
)


def is_douyin_risk_error(message: str) -> bool:
    """抖音风控失败特征（纯函数，可单测）：403 / Argus / a_bogus / fresh cookies。"""
    m = message.lower()
    return any(k in m for k in (
        "403", "argus", "a_bogus", "blocked", "fresh cookies",
        "uifid", "风控",
    ))


def resolve_via_douyin_api(url: str) -> tuple[str, dict, str]:
    endpoint = (
        f"{DOUYIN_API_BASE}/api/hybrid/video_data"
        f"?url={urllib.parse.quote(url, safe='')}&minimal=false"
    )
    req = urllib.request.Request(endpoint, headers={"User-Agent": "ScreenBridge-Gateway"})
    with urllib.request.urlopen(req, timeout=30) as res:
        obj = json.loads(res.read().decode("utf-8", "replace"))
    direct = extract_douyin_url(obj)
    if not direct:
        raise RuntimeError("Douyin API 没有返回可播放地址")
    title = ""
    data = obj.get("data") if isinstance(obj, dict) else None
    if isinstance(data, dict):
        title = str(data.get("desc") or data.get("title") or "")
    return direct, {"Referer": "https://www.douyin.com"}, title


def resolve_via_ytdlp(url: str) -> tuple[str, dict, str]:
    import yt_dlp  # 延迟导入：单测纯函数时不需要装 yt-dlp

    opts = {"quiet": True, "no_warnings": True, "skip_download": True,
            "noplaylist": True}
    if COOKIES_FILE and os.path.exists(COOKIES_FILE):
        opts["cookiefile"] = COOKIES_FILE
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(url, download=False)
    picked = pick_ytdlp_stream(info or {})
    if not picked:
        raise RuntimeError("该链接只有分离的音视频流，没有可直接播放的合成流（网关不做合成转码）")
    direct, headers = picked
    return direct, headers, str(info.get("title") or "")


DRM_HOSTS = (
    "coupangplay.com", "tving.com", "wavve.com", "catchplay.com",
    "netflix.com",
)


def drm_platform_for(url: str) -> str | None:
    """DRM/付费墙平台识别（纯函数）：Coupang Play/TVING/Wavve/
    CatchPlay/Netflix 为 Widevine DRM + 付费订阅，yt-dlp 无
    提取器，网关如实引导，不假装能解、不绕 DRM/地区限制。"""
    host = urllib.parse.urlparse(url).hostname or ""
    host = host.lower()
    for h in DRM_HOSTS:
        if host == h or host.endswith("." + h):
            return h
    return None


def resolve(url: str) -> dict:
    if drm_platform_for(url):
        raise RuntimeError(
            "该平台是 DRM/付费墙流媒体（Coupang Play/TVING/Wavve/"
            "CatchPlay/Netflix 同类），无法提取播放地址"
            "（不绕 DRM、不绕地区限制）；请在官方 App 观看，"
            "自有文件可贴直链播放。"
        )
    route = route_for(url)
    if route == "cloud":
        raise RuntimeError(
            "网盘分享链接请先在 OpenList 里转存/挂载你自己账号中的文件，"
            "再把文件直链粘贴到 App 播放；网关不猜测网盘直链。"
        )
    errors = []
    if route == "douyin" and DOUYIN_API_BASE:
        try:
            direct, headers, title = resolve_via_douyin_api(url)
            return {"url": direct, "headers": headers, "title": title, "via": "douyin-api"}
        except Exception as e:  # 抖音引擎失败 → 退回 yt-dlp 再试一次
            errors.append(f"douyin-api: {e}")
    try:
        direct, headers, title = resolve_via_ytdlp(url)
        return {"url": direct, "headers": headers, "title": title, "via": "yt-dlp"}
    except Exception as e:
        if route == "douyin" and (
            is_douyin_risk_error(str(e))
            or any(is_douyin_risk_error(x) for x in errors)
        ):
            raise RuntimeError(DOUYIN_RISK_HINT) from e
        # 分离流提示本身已是可行动信息，不再套通用分类话术
        if "分离的音视频流" in str(e):
            errors.append(str(e))
        else:
            errors.append(classify_ytdlp_error(str(e)))
    raise RuntimeError("；".join(errors) or "解析失败")


# ---------------------------------------------------------------------------
# 磁力任务 + 媒体库（P1）：网关代理 qBittorrent Web API，App 不直连
# qBittorrent（凭据不出网关）。下载发生在使用者自己的服务器上，
# 网关只做任务管理与已完成文件的 Range 文件服务。
# ---------------------------------------------------------------------------

MAGNET_SETUP_GUIDANCE = (
    "在网关环境变量里配置 qBittorrent：QBIT_URL=http://<服务器IP>:<Web UI端口>、"
    "QBIT_USER=<Web UI账号>、QBIT_PASS=<Web UI密码>、"
    "MAGNET_DOWNLOAD_DIR=<下载目录（网关可读的路径）>，"
    "并在 qBittorrent 设置里开启 Web UI；改完重启网关。"
    "凭据只存在网关侧，不会下发到 App。"
)

# 做种策略默认值（方案 §5）：分享率 1.0 或做种 24 小时先到为准，
# 对 BT 生态友好又不无限占用上行；用户可在 qBittorrent 里改。
MAGNET_RATIO_LIMIT = 1.0
MAGNET_SEEDING_TIME_LIMIT_MIN = 24 * 60


class MagnetError(Exception):
    """磁力/媒体库的诚实错误：code 供 App 分支，msg/guidance 直接显示。"""

    def __init__(self, code: str, msg: str, guidance: str = "",
                 status: int = 502):
        super().__init__(msg)
        self.code = code
        self.msg = msg
        self.guidance = guidance
        self.status = status

    def payload(self) -> dict:
        return {"code": self.status, "error": self.code,
                "msg": self.msg, "guidance": self.guidance}


_MAGNET_RE = re.compile(
    r"magnet:\?xt=urn:btih:([0-9a-fA-F]{40}|[2-7a-zA-Z]{32})"
    r"(?:&[^\s<>\"']*)?",
    re.IGNORECASE,
)


def extract_magnet(text: str) -> str | None:
    """从粘贴文本里截出磁力链接本体（纯函数，可单测）。

    分享文案常带标题汉字，只取 magnet:?xt=urn:btih:... 本体；
    找不到合法 info-hash 返回 None。
    """
    m = _MAGNET_RE.search(text or "")
    return m.group(0) if m else None


def magnet_info_hash(magnet: str) -> str | None:
    """磁力链接 → 小写 hex info-hash（纯函数，可单测）。

    支持 40 位 hex 与 32 位 base32 两种 btih 形态；非法返回 None。
    """
    m = _MAGNET_RE.search(magnet or "")
    if not m:
        return None
    raw = m.group(1)
    if len(raw) == 40:
        return raw.lower()
    try:
        return base64.b32decode(raw.upper()).hex()
    except Exception:
        return None


def magnet_configured() -> bool:
    return bool(QBIT_URL and QBIT_USER)


class QbitClient:
    """qBittorrent Web API 客户端（Cookie 会话，凭据只在网关侧）。

    transport 可注入以便单测 mock（不走真实网络）：
    transport(method, url, form_dict_or_None, headers) ->
        (status, headers_dict, body_bytes)，网络错误抛 OSError。
    """

    def __init__(self, base: str, user: str, password: str,
                 transport=None, timeout: float = 10.0):
        self.base = base.rstrip("/")
        self.user = user
        self.password = password
        self.timeout = timeout
        self._transport = transport or self._urllib_transport
        self._cookie = ""
        self._lock = threading.Lock()

    def _urllib_transport(self, method, url, form, headers):
        data = None
        hdrs = dict(headers)
        if form is not None:
            data = urllib.parse.urlencode(form).encode("utf-8")
            hdrs["Content-Type"] = "application/x-www-form-urlencoded"
        req = urllib.request.Request(url, data=data, headers=hdrs,
                                     method=method)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as res:
                return res.status, dict(res.headers.items()), res.read()
        except urllib.error.HTTPError as e:
            return e.code, dict(e.headers.items() if e.headers else []), \
                e.read() if hasattr(e, "read") else b""

    def _call(self, method: str, path: str, form=None, headers=None):
        hdrs = {"Referer": self.base}
        if self._cookie:
            hdrs["Cookie"] = self._cookie
        if headers:
            hdrs.update(headers)
        try:
            return self._transport(method, self.base + path, form, hdrs)
        except OSError as e:
            raise MagnetError(
                "unreachable",
                f"连不上 qBittorrent（{self.base}）：{e}",
                "确认 qBittorrent 正在运行、Web UI 已开启，"
                "且 QBIT_URL 的地址/端口正确（网关与 qBittorrent 需互通）。",
            ) from e

    def login(self) -> None:
        status, headers, body = self._call(
            "POST", "/api/v2/auth/login",
            {"username": self.user, "password": self.password})
        # qBittorrent 登录成功返回 200 + "Ok." + Set-Cookie: SID=...；
        # 账号密码错误返回 200 + "Fails."；连续失败被封返回 403。
        if status == 403:
            raise MagnetError(
                "auth_failed",
                "qBittorrent 拒绝登录（403）：可能因多次失败被临时封禁 IP",
                "等几分钟再试；确认 QBIT_USER/QBIT_PASS 与 qBittorrent "
                "Web UI 账号密码一致。")
        if status != 200 or body.strip() != b"Ok.":
            raise MagnetError(
                "auth_failed",
                "qBittorrent 登录失败：账号或密码不正确",
                "确认网关环境变量 QBIT_USER/QBIT_PASS 与 qBittorrent "
                "设置 → Web UI 里的账号密码一致，改完重启网关。")
        cookie = headers.get("Set-Cookie") or headers.get("set-cookie") or ""
        self._cookie = cookie.split(";")[0].strip()

    def api(self, method: str, path: str, form=None):
        """带会话的 API 调用；403（会话过期）自动重登一次再重试。"""
        with self._lock:
            if not self._cookie:
                self.login()
            status, _h, body = self._call(method, path, form)
            if status == 403:
                self._cookie = ""
                self.login()
                status, _h, body = self._call(method, path, form)
            if status == 403:
                raise MagnetError(
                    "auth_failed",
                    "qBittorrent 登录态被拒绝（403）",
                    "确认 QBIT_USER/QBIT_PASS 正确，且 Web UI 未封禁网关 IP。")
            if status == 404:
                raise MagnetError("not_found", "qBittorrent 里没有这个任务"
                                  "（可能已被删除，或元数据尚未到达）",
                                  "", status=404)
            if status >= 400:
                raise MagnetError(
                    "qbit_error",
                    f"qBittorrent 返回 HTTP {status}："
                    f"{body.decode('utf-8', 'replace').strip()[:200]}")
            return body

    def api_json(self, method: str, path: str, form=None):
        body = self.api(method, path, form)
        if not body.strip():
            return None
        try:
            return json.loads(body.decode("utf-8", "replace"))
        except Exception as e:
            raise MagnetError("qbit_error",
                              "qBittorrent 返回了无法解析的数据") from e


_qbit_client: QbitClient | None = None
_qbit_lock = threading.Lock()


def get_qbit() -> QbitClient:
    """取（或建）qBittorrent 客户端；未配置如实报错，不假装可用。"""
    global _qbit_client
    if not magnet_configured():
        raise MagnetError(
            "not_configured",
            "网关尚未配置 qBittorrent，磁力任务不可用",
            MAGNET_SETUP_GUIDANCE, status=503)
    with _qbit_lock:
        if _qbit_client is None:
            _qbit_client = QbitClient(QBIT_URL, QBIT_USER, QBIT_PASS)
        return _qbit_client


def normalize_task(t: dict) -> dict:
    """qBittorrent torrents/info 条目 → App 任务模型（纯函数，可单测）。"""
    return {
        "hash": t.get("hash") or "",
        "name": t.get("name") or "",
        "state": t.get("state") or "",
        "progress": t.get("progress") or 0,
        "size": t.get("size") or 0,
        "downloaded": t.get("downloaded") or 0,
        "dlspeed": t.get("dlspeed") or 0,
        "upspeed": t.get("upspeed") or 0,
        "eta": t.get("eta") or 0,
        "ratio": t.get("ratio") or 0,
        "numSeeds": t.get("num_seeds") or 0,
        "numLeechs": t.get("num_leechs") or 0,
        "category": t.get("category") or "",
        "savePath": t.get("save_path") or "",
        "addedOn": t.get("added_on") or 0,
        "completionOn": t.get("completion_on") or 0,
    }


def normalize_file(f: dict) -> dict:
    """qBittorrent torrents/files 条目 → App 文件模型（纯函数，可单测）。"""
    return {
        "index": f.get("index", 0),
        "name": f.get("name") or "",
        "size": f.get("size") or 0,
        "progress": f.get("progress") or 0,
        "priority": f.get("priority", 1),
        "availability": f.get("availability", -1),
    }


def magnet_add(magnet: str, sequential: bool = True) -> dict:
    """添加磁力任务：先暂停取元数据（供 App 选文件），顺序下载 +
    首尾分片优先（边下边播前提），分享率/做种时长上限防无限占用上行。"""
    link = extract_magnet(magnet or "")
    info_hash = magnet_info_hash(link or "")
    if not link or not info_hash:
        raise MagnetError(
            "invalid_magnet",
            "不是合法的磁力链接（需要 magnet:?xt=urn:btih:<hash> 形态）",
            "", status=400)
    qbit = get_qbit()
    form = {
        "urls": link,
        "category": "screenbridge",
        "paused": "true",   # qBittorrent 4.x
        "stopped": "true",  # qBittorrent 5.x（未知参数会被忽略）
        "sequentialDownload": "true" if sequential else "false",
        "firstLastPiecePrioritized": "true" if sequential else "false",
    }
    if QBIT_SAVE_PATH:
        form["savepath"] = QBIT_SAVE_PATH
    qbit.api("POST", "/api/v2/torrents/add", form)
    # 分享限制单独设（add 接口不带）；失败不回滚任务，如实附带警告。
    warning = ""
    try:
        qbit.api("POST", "/api/v2/torrents/setShareLimits", {
            "hashes": info_hash,
            "ratioLimit": str(MAGNET_RATIO_LIMIT),
            "seedingTimeLimit": str(MAGNET_SEEDING_TIME_LIMIT_MIN),
            "inactiveSeedingTimeLimit": "-2",
        })
    except MagnetError as e:
        warning = f"任务已添加，但做种限制设置失败：{e.msg}"
    return {"hash": info_hash, "warning": warning}


def magnet_list() -> list:
    data = get_qbit().api_json("GET", "/api/v2/torrents/info") or []
    return [normalize_task(t) for t in data if isinstance(t, dict)]


def magnet_files(info_hash: str) -> dict:
    """文件列表；元数据未到达时 qBittorrent 返回 404/空，如实报
    ready=false 让 App 继续轮询，不假装没有文件。"""
    h = (info_hash or "").strip().lower()
    if not re.fullmatch(r"[0-9a-f]{40}", h):
        raise MagnetError("invalid_hash", "任务 hash 不合法", "", status=400)
    try:
        data = get_qbit().api_json(
            "GET", f"/api/v2/torrents/files?hash={h}")
    except MagnetError as e:
        if e.code == "not_found":
            return {"hash": h, "ready": False, "files": []}
        raise
    files = [normalize_file(f) for f in (data or []) if isinstance(f, dict)]
    return {"hash": h, "ready": bool(files), "files": files}


def _qbit_pause_resume(qbit: QbitClient, action: str, info_hash: str):
    """pause/resume：qBittorrent 5.x 改名 stop/start，老端点 404 时退回新名。"""
    old, new = ("pause", "stop") if action == "pause" else ("resume", "start")
    try:
        qbit.api("POST", f"/api/v2/torrents/{old}", {"hashes": info_hash})
    except MagnetError as e:
        if e.code != "not_found":
            raise
        qbit.api("POST", f"/api/v2/torrents/{new}", {"hashes": info_hash})


def magnet_control(info_hash: str, action: str,
                   file_ids=None, priority=None) -> dict:
    h = (info_hash or "").strip().lower()
    if not re.fullmatch(r"[0-9a-f]{40}", h):
        raise MagnetError("invalid_hash", "任务 hash 不合法", "", status=400)
    qbit = get_qbit()
    if action in ("pause", "resume"):
        _qbit_pause_resume(qbit, action, h)
    elif action in ("delete", "deleteFiles"):
        qbit.api("POST", "/api/v2/torrents/delete", {
            "hashes": h,
            "deleteFiles": "true" if action == "deleteFiles" else "false",
        })
    elif action == "filePrio":
        ids = [int(i) for i in (file_ids or [])]
        if not ids:
            raise MagnetError("invalid_request", "filePrio 需要 fileIds",
                              "", status=400)
        prio = 1 if priority is None else int(priority)
        if prio not in (0, 1, 6, 7):
            raise MagnetError("invalid_request",
                              "priority 只支持 0（跳过）/1（正常）/6/7",
                              "", status=400)
        qbit.api("POST", "/api/v2/torrents/filePrio", {
            "hash": h,
            "id": "|".join(str(i) for i in ids),
            "priority": str(prio),
        })
    else:
        raise MagnetError(
            "invalid_action",
            "action 只支持 pause/resume/delete/deleteFiles/filePrio",
            "", status=400)
    return {"hash": h, "action": action}


# —— 媒体库：只扫下载目录、只服务下载目录内的文件 ——

MEDIA_EXTS = {
    ".mp4": "video", ".mkv": "video", ".mov": "video", ".webm": "video",
    ".ts": "video", ".flv": "video", ".avi": "video", ".wmv": "video",
    ".m4v": "video", ".mpg": "video", ".mpeg": "video", ".rmvb": "video",
    ".mp3": "audio", ".flac": "audio", ".aac": "audio", ".m4a": "audio",
    ".ogg": "audio", ".opus": "audio", ".wav": "audio", ".ape": "audio",
    ".srt": "subtitle", ".ass": "subtitle", ".ssa": "subtitle",
    ".vtt": "subtitle",
}
_LIBRARY_MAX_ENTRIES = 2000


def _download_root() -> str:
    if not MAGNET_DOWNLOAD_DIR:
        raise MagnetError(
            "not_configured",
            "网关尚未配置下载目录（MAGNET_DOWNLOAD_DIR），媒体库不可用",
            MAGNET_SETUP_GUIDANCE, status=503)
    root = os.path.realpath(MAGNET_DOWNLOAD_DIR)
    if not os.path.isdir(root):
        raise MagnetError(
            "not_configured",
            f"下载目录不存在或网关读不到：{MAGNET_DOWNLOAD_DIR}",
            "确认 MAGNET_DOWNLOAD_DIR 指向 qBittorrent 的下载目录，"
            "且网关进程/容器对该目录有读权限（容器需挂载同一目录）。",
            status=503)
    return root


def library_id_for(rel_path: str) -> str:
    """相对路径 → URL 安全的媒体库 id（纯函数，可单测）。"""
    return base64.urlsafe_b64encode(
        rel_path.encode("utf-8")).decode("ascii").rstrip("=")


def library_path_for(file_id: str) -> str:
    """媒体库 id → 下载目录内的真实路径；路径穿越一律拒绝。"""
    root = _download_root()
    try:
        padded = file_id + "=" * (-len(file_id) % 4)
        rel = base64.urlsafe_b64decode(padded.encode("ascii")).decode("utf-8")
    except Exception as e:
        raise MagnetError("invalid_id", "媒体库文件 id 不合法", "",
                          status=400) from e
    path = os.path.realpath(os.path.join(root, rel))
    if path != root and not path.startswith(root + os.sep):
        raise MagnetError("invalid_id", "文件不在下载目录内，拒绝服务",
                          "", status=403)
    if not os.path.isfile(path):
        raise MagnetError("not_found", "媒体库里没有这个文件"
                          "（可能已被删除或移动）", "", status=404)
    return path


def library_list() -> list:
    root = _download_root()
    items = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        for name in filenames:
            if name.startswith(".") or name.endswith((".part", ".!qB")):
                continue  # 未完成文件不进媒体库（边下边播是二期）
            ext = os.path.splitext(name)[1].lower()
            kind = MEDIA_EXTS.get(ext)
            if not kind:
                continue
            full = os.path.join(dirpath, name)
            try:
                st = os.stat(full)
            except OSError:
                continue
            rel = os.path.relpath(full, root)
            items.append({
                "id": library_id_for(rel),
                "name": name,
                "relPath": rel,
                "size": st.st_size,
                "mtime": int(st.st_mtime),
                "ext": ext.lstrip("."),
                "kind": kind,
            })
            if len(items) >= _LIBRARY_MAX_ENTRIES:
                break
        if len(items) >= _LIBRARY_MAX_ENTRIES:
            break
    items.sort(key=lambda x: x["mtime"], reverse=True)
    return items


def parse_range(header: str, size: int) -> tuple[int, int] | None:
    """解析单段 Range（纯函数，可单测）。

    返回 (start, end_inclusive)；无 Range 头返回 None（整文件）；
    不合法/越界抛 MagnetError(416)。多段 Range 不支持，如实 416。
    """
    if not header:
        return None
    m = re.fullmatch(r"bytes=(\d*)-(\d*)", header.strip())
    if not m or (not m.group(1) and not m.group(2)):
        raise MagnetError("range_not_satisfiable",
                          "Range 请求不合法", "", status=416)
    if size <= 0:
        raise MagnetError("range_not_satisfiable",
                          "空文件无可服务的范围", "", status=416)
    if not m.group(1):  # 后缀范围 bytes=-N：最后 N 字节
        n = int(m.group(2))
        if n <= 0:
            raise MagnetError("range_not_satisfiable",
                              "Range 请求不合法", "", status=416)
        return (max(0, size - n), size - 1)
    start = int(m.group(1))
    if start >= size:
        raise MagnetError("range_not_satisfiable",
                          "Range 起点超出文件大小", "", status=416)
    end = int(m.group(2)) if m.group(2) else size - 1
    if end < start:
        raise MagnetError("range_not_satisfiable",
                          "Range 终点小于起点", "", status=416)
    return (start, min(end, size - 1))


_health_cache = {"at": 0.0, "magnet": None}
_health_lock = threading.Lock()


def magnet_health() -> dict:
    """磁力健康状态（/health 扩展）：只报连通性与磁盘剩余，不报内容。
    qBittorrent 探活结果缓存 30 秒，避免 /health 被拖慢。"""
    info = {
        "configured": magnet_configured(),
        "downloadDirConfigured": bool(MAGNET_DOWNLOAD_DIR),
        "downloadDirPresent": bool(
            MAGNET_DOWNLOAD_DIR and os.path.isdir(MAGNET_DOWNLOAD_DIR)),
        "qbitReachable": False,
        "qbitAuthOk": False,
        "diskFreeBytes": None,
        "diskTotalBytes": None,
    }
    if info["downloadDirPresent"]:
        try:
            usage = shutil.disk_usage(MAGNET_DOWNLOAD_DIR)
            info["diskFreeBytes"] = usage.free
            info["diskTotalBytes"] = usage.total
        except OSError:
            pass
    if not info["configured"]:
        return info
    now = time.time()
    with _health_lock:
        cached = _health_cache["magnet"]
        if cached is not None and now - _health_cache["at"] < 30:
            info.update(cached)
            return info
    probe = {"qbitReachable": False, "qbitAuthOk": False}
    try:
        # 独立短超时客户端探活，不污染正常会话
        QbitClient(QBIT_URL, QBIT_USER, QBIT_PASS, timeout=2.0).login()
        probe = {"qbitReachable": True, "qbitAuthOk": True}
    except MagnetError as e:
        probe["qbitReachable"] = e.code == "auth_failed"
    with _health_lock:
        _health_cache["at"] = now
        _health_cache["magnet"] = probe
    info.update(probe)
    return info


# ---------------------------------------------------------------------------
# 配对 + Cookie 上传：App 扫码/粘贴配对码 → 换单次上传令牌 →
# 把使用者自己导出的 Netscape cookies.txt 发到使用者自己的网关。
# 令牌全部一次性、短时有效、同一时刻只有一个有效（新发起作废旧的）；
# Cookie 内容只落盘到 COOKIES_FILE（0600、原子替换），
# 永不写日志、永不出现在任何响应/错误信息里（错误只报行号）。
# 网关本身无账号鉴权、只应监听局域网（见 README 安全须知），
# 配对令牌的作用是保证上传是使用者当次主动发起的，而非开放端点。
# ---------------------------------------------------------------------------

PAIR_TTL_SECONDS = 10 * 60      # 配对码有效期
UPLOAD_TTL_SECONDS = 10 * 60    # 上传令牌有效期
COOKIES_MAX_BYTES = 256 * 1024  # cookies 内容上限（UTF-8 字节）
# App 拼二维码载荷的模板提示：<gateway_base_url> 由 App 填自己连的
# 网关地址，<token> 填本次配对码。
PAIR_PAYLOAD_HINT = "screenbridge://pair?gateway=<gateway_base_url>&token=<token>"


class PairError(Exception):
    """配对/Cookie 上传的诚实错误：形态与 MagnetError 一致供 App 分支。"""

    def __init__(self, code: str, msg: str, guidance: str = "",
                 status: int = 400):
        super().__init__(msg)
        self.code = code
        self.msg = msg
        self.guidance = guidance
        self.status = status

    def payload(self) -> dict:
        return {"code": self.status, "error": self.code,
                "msg": self.msg, "guidance": self.guidance}


_pair_lock = threading.Lock()
_pair_state = {
    "pair_token": None, "pair_expires_at": 0.0,
    "upload_token": None, "upload_expires_at": 0.0,
}


def _reset_pairing_state() -> None:
    """清空配对状态（单测隔离用；进程重启同样清空，令牌只在内存）。"""
    with _pair_lock:
        _pair_state.update(pair_token=None, pair_expires_at=0.0,
                           upload_token=None, upload_expires_at=0.0)


def _token_matches(provided, expected, expires_at: float, now: float) -> bool:
    """常量时间比对 + 过期判定。provided 非字符串/为空一律不匹配。"""
    if not expected or not isinstance(provided, str) or not provided:
        return False
    if now >= expires_at:
        return False
    # compare_digest 对 str 只接受 ASCII，伪造的非 ASCII 令牌先编码
    return secrets.compare_digest(provided.encode("utf-8", "replace"),
                                  expected.encode("utf-8"))


def pair_start(now: float | None = None) -> dict:
    """发起配对：生成一次性配对码（secrets，10 分钟）。

    同一时刻只有一个有效配对码：再次发起作废上一个配对码，
    也作废此前已换出但未使用的上传令牌（整条配对链重新开始）。
    """
    now = time.monotonic() if now is None else now
    token = secrets.token_urlsafe(32)
    with _pair_lock:
        _pair_state.update(
            pair_token=token, pair_expires_at=now + PAIR_TTL_SECONDS,
            upload_token=None, upload_expires_at=0.0)
    return {"token": token, "expires_in": PAIR_TTL_SECONDS,
            "payload_hint": PAIR_PAYLOAD_HINT}


def pair_claim(token, now: float | None = None) -> dict:
    """用配对码换单次上传令牌：校验通过即消费配对码（不可重用），
    换出的上传令牌 10 分钟内只能成功上传一次 Cookie。
    错误/过期/已用统一报 invalid_token，不给探测者区分信息；
    猜错不消费真配对码（避免局域网里有人乱猜把配对打断）。"""
    now = time.monotonic() if now is None else now
    upload_token = secrets.token_urlsafe(32)
    with _pair_lock:
        if not _token_matches(token, _pair_state["pair_token"],
                              _pair_state["pair_expires_at"], now):
            raise PairError(
                "invalid_token", "配对码无效或已过期",
                "在网关侧重新发起配对，用新的配对码在 10 分钟内完成。",
                status=401)
        _pair_state.update(
            pair_token=None, pair_expires_at=0.0,
            upload_token=upload_token,
            upload_expires_at=now + UPLOAD_TTL_SECONDS)
    return {"upload_token": upload_token, "expires_in": UPLOAD_TTL_SECONDS}


def validate_netscape_cookies(text) -> tuple[str, int]:
    """校验 Netscape cookies.txt 内容，返回 (规范化文本, cookie 条数)。

    每条 cookie 行须为 7 个 Tab 分隔字段：
    domain / flag(TRUE|FALSE) / path / secure(TRUE|FALSE) /
    expiry(非负整数) / name(非空) / value(可空)。
    空行与 # 注释行允许；#HttpOnly_ 前缀行按 cookie 行校验。
    规范化：CRLF→LF、缺文件头时补标准头、保证尾换行
    （yt-dlp/MozillaCookieJar 靠文件头识别格式）。
    错误只报行号，绝不回显行内容（里面是登录凭据）。
    """
    if not isinstance(text, str) or not text.strip():
        raise PairError("invalid_cookies", "Cookie 内容为空",
                        "导出 Netscape 格式 cookies.txt 后再上传。")
    try:
        size = len(text.encode("utf-8"))
    except UnicodeEncodeError:  # JSON 里混入的孤立代理字符等
        raise PairError("invalid_cookies", "Cookie 内容不是合法 UTF-8 文本",
                        "请上传浏览器扩展导出的 Netscape 格式文本文件。"
                        ) from None
    if size > COOKIES_MAX_BYTES:
        raise PairError(
            "cookies_too_large",
            f"Cookie 内容超过 {COOKIES_MAX_BYTES // 1024}KB 上限",
            "只导出需要的站点 Cookie，不要整浏览器全量导出。",
            status=413)
    if "\x00" in text:
        raise PairError("invalid_cookies", "Cookie 内容含非法字符",
                        "请上传浏览器扩展导出的 Netscape 格式文本文件。")
    lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    count = 0
    has_header = False
    for lineno, line in enumerate(lines, 1):
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("#"):
            if stripped in ("# Netscape HTTP Cookie File",
                            "# HTTP Cookie File"):
                has_header = True
                continue
            if not stripped.startswith("#HttpOnly_"):
                continue  # 普通注释行
            line = stripped[len("#HttpOnly_"):]
        fields = line.split("\t")
        ok = len(fields) == 7
        if ok:
            domain, flag, path, secure, expiry, name, _value = fields
            ok = (
                bool(domain) and " " not in domain
                and flag.upper() in ("TRUE", "FALSE")
                and path.startswith("/")
                and secure.upper() in ("TRUE", "FALSE")
                and expiry.isdigit()
                and bool(name)
            )
        if not ok:
            raise PairError(
                "invalid_cookies",
                f"第 {lineno} 行不是合法的 Netscape Cookie 行"
                "（需要 7 个 Tab 分隔字段）",
                "用浏览器扩展导出 Netscape 格式 cookies.txt，"
                "不要手工改成空格分隔。")
        count += 1
    if count == 0:
        raise PairError("invalid_cookies", "没有找到任何 Cookie 行",
                        "确认导出的是 Netscape 格式且包含已登录站点的 Cookie。")
    normalized = "\n".join(lines).rstrip("\n") + "\n"
    if not has_header:
        normalized = "# Netscape HTTP Cookie File\n" + normalized
    return normalized, count


def _write_cookies_file(text: str) -> int:
    """原子写 COOKIES_FILE：同目录临时文件 0600 → fsync → os.replace。
    返回写入字节数。COOKIES_FILE 未配置/目录不存在如实报错，不猜路径。"""
    if not COOKIES_FILE:
        raise PairError(
            "not_configured",
            "网关未配置 Cookie 文件路径，无法保存上传的 Cookie",
            "给网关设置环境变量 YTDLP_COOKIES（或 COOKIES_FILE）"
            "指向 cookies.txt 路径后重启网关；"
            "docker compose 部署已默认 /config/cookies.txt。",
            status=503)
    target = os.path.abspath(COOKIES_FILE)
    directory = os.path.dirname(target)
    if not os.path.isdir(directory):
        raise PairError(
            "not_configured",
            "Cookie 文件所在目录不存在或网关不可见",
            "确认 YTDLP_COOKIES/COOKIES_FILE 指向的目录已创建"
            "（容器部署需挂载该目录）且网关可写，改完重启网关。",
            status=503)
    data = text.encode("utf-8")
    fd, tmp_path = tempfile.mkstemp(dir=directory, prefix=".cookies-")
    try:
        os.fchmod(fd, 0o600)  # 内容写入前先收紧权限
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, target)
        os.chmod(target, 0o600)
    except OSError as e:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise PairError(
            "write_failed", f"Cookie 文件写入失败：{e.strerror or e}",
            "确认 Cookie 目录对网关进程可写（config 目录不能只读挂载）。",
            status=500) from e
    return len(data)


def upload_cookies(upload_token, cookies_netscape,
                   now: float | None = None) -> dict:
    """校验上传令牌 + Netscape 格式后落盘；成功即消费令牌（单次）。

    全程持锁：并发拿同一令牌上传只有一个能成功。
    格式错误/未配置/写入失败不消费令牌，用户改好后可在有效期内重试；
    响应只报条数与字节数，永不回传 Cookie 内容。
    """
    now = time.monotonic() if now is None else now
    with _pair_lock:
        if not _token_matches(upload_token, _pair_state["upload_token"],
                              _pair_state["upload_expires_at"], now):
            raise PairError(
                "invalid_token", "上传令牌无效或已过期",
                "重新发起配对，用新的配对码换取上传令牌后立即上传。",
                status=401)
        normalized, count = validate_netscape_cookies(cookies_netscape)
        written = _write_cookies_file(normalized)
        _pair_state.update(upload_token=None, upload_expires_at=0.0)
    return {"saved": True, "cookie_count": count, "bytes": written}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # 不记录请求行（磁力链接/查询参数含隐私）
        pass

    def _json(self, status: int, payload: dict):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _magnet_error(self, e: MagnetError):
        self._json(e.status, e.payload())

    def _read_json_body(self, max_bytes: int = 64 * 1024) -> dict:
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            raise MagnetError("invalid_request", "请求体长度不合法",
                              "", status=400) from None
        if length <= 0 or length > max_bytes:
            raise MagnetError("invalid_request", "请求体缺失或过大",
                              "", status=400)
        try:
            obj = json.loads(self.rfile.read(length).decode("utf-8"))
        except Exception as e:
            raise MagnetError("invalid_request", "请求体不是合法 JSON",
                              "", status=400) from e
        if not isinstance(obj, dict):
            raise MagnetError("invalid_request", "请求体必须是 JSON 对象",
                              "", status=400)
        return obj

    def _serve_library_file(self, file_id: str):
        """媒体库文件服务：Range 分段（播放 seek 天然支持），
        只服务下载目录内文件（library_path_for 做穿越防护）。"""
        try:
            path = library_path_for(urllib.parse.unquote(file_id))
            size = os.path.getsize(path)
            byte_range = parse_range(self.headers.get("Range", ""), size)
        except MagnetError as e:
            if e.status == 416:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self._magnet_error(e)
            return
        ctype = mimetypes.guess_type(path)[0] or "application/octet-stream"
        if byte_range is None:
            start, end, status = 0, size - 1, 200
        else:
            start, end, status = byte_range[0], byte_range[1], 206
        length = max(0, end - start + 1) if size else 0
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if status == 206:
            self.send_header("Content-Range",
                             f"bytes {start}-{end}/{size}")
        self.end_headers()
        if self.command == "HEAD" or length == 0:
            return
        with open(path, "rb") as f:
            f.seek(start)
            remaining = length
            while remaining > 0:
                chunk = f.read(min(256 * 1024, remaining))
                if not chunk:
                    break
                try:
                    self.wfile.write(chunk)
                except (BrokenPipeError, ConnectionResetError):
                    return  # 播放器 seek/关闭连接属正常
                remaining -= len(chunk)

    def do_HEAD(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path.startswith("/library/file/"):
            self._serve_library_file(parsed.path[len("/library/file/"):])
            return
        self._json(404, {"code": 404, "msg": "not found"})

    def _drain_body(self):
        """无请求体的端点也要吞掉客户端可能带的小 body，
        免得残留字节污染同连接的下一个请求。"""
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return
        if 0 < length <= 64 * 1024:
            self.rfile.read(length)

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        try:
            if parsed.path == "/pair/start":
                self._drain_body()
                data = pair_start()
                # data 信封与网关其它端点一致；顶层同名字段方便 App 直取
                self._json(200, {"code": 200, "data": data, **data})
                return
            if parsed.path == "/pair/claim":
                body = self._read_json_body()
                data = pair_claim(body.get("token"))
                self._json(200, {"code": 200, "data": data, **data})
                return
            if parsed.path == "/cookies":
                # 内容上限 256KB 在 upload_cookies 里按解码后字节数判；
                # 请求体上限放宽到 1MB 容 JSON 转义开销
                body = self._read_json_body(max_bytes=1024 * 1024)
                data = upload_cookies(body.get("upload_token"),
                                      body.get("cookies_netscape"))
                self._json(200, {"code": 200, "data": data, **data})
                return
            if parsed.path == "/magnet/add":
                body = self._read_json_body()
                data = magnet_add(str(body.get("magnet") or ""),
                                  sequential=body.get("sequential", True)
                                  is not False)
                self._json(200, {"code": 200, "data": data})
                return
            if parsed.path == "/magnet/control":
                body = self._read_json_body()
                data = magnet_control(
                    str(body.get("hash") or ""),
                    str(body.get("action") or ""),
                    file_ids=body.get("fileIds"),
                    priority=body.get("priority"))
                self._json(200, {"code": 200, "data": data})
                return
            self._json(404, {"code": 404, "msg": "not found"})
        except (MagnetError, PairError) as e:
            self._magnet_error(e)
        except Exception as e:  # 兜底诚实报错，不吞
            self._json(500, {"code": 500, "error": "internal",
                             "msg": f"网关内部错误：{e}", "guidance": ""})

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/health":
            # 只报告配置文件是否存在（布尔）与磁力连通性/磁盘剩余，
            # 永不回传内容/凭据/路径细节
            self._json(200, {
                "ok": True,
                "service": "screenbridge-gateway",
                "cookies_file_present": bool(
                    COOKIES_FILE and os.path.exists(COOKIES_FILE)
                ),
                "douyin_config_present": bool(
                    DOUYIN_CONFIG_FILE and os.path.exists(DOUYIN_CONFIG_FILE)
                ),
                "magnet": magnet_health(),
            })
            return
        try:
            if parsed.path == "/magnet/list":
                self._json(200, {"code": 200, "data": magnet_list()})
                return
            if parsed.path == "/magnet/files":
                qs = urllib.parse.parse_qs(parsed.query)
                info_hash = (qs.get("hash") or [""])[0]
                self._json(200, {"code": 200, "data": magnet_files(info_hash)})
                return
            if parsed.path == "/library/list":
                self._json(200, {"code": 200, "data": library_list()})
                return
            if parsed.path.startswith("/library/file/"):
                self._serve_library_file(parsed.path[len("/library/file/"):])
                return
        except MagnetError as e:
            self._magnet_error(e)
            return
        if parsed.path != "/parser":
            self._json(404, {"code": 404, "msg": "not found"})
            return
        qs = urllib.parse.parse_qs(parsed.query)
        url = (qs.get("url") or [""])[0].strip()
        if not url.startswith("http"):
            self._json(400, {"code": 400, "msg": "missing or invalid url"})
            return
        try:
            data = resolve(url)
            self._json(200, {"code": 200, "data": data})
        except Exception as e:
            self._json(502, {"code": 502, "msg": str(e)})

if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"screenbridge-gateway listening on :{PORT}", flush=True)
    server.serve_forever()
