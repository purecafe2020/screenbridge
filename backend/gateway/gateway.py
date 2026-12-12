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
- 只做「链接 → 可播放地址」的提取，不下载、不转存媒体文件。
- 默认只应监听局域网；切勿把端口直接暴露到公网。
"""

import json
import os
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DOUYIN_API_BASE = os.environ.get("DOUYIN_API_BASE", "").rstrip("/")
COOKIES_FILE = os.environ.get("YTDLP_COOKIES", "")
DOUYIN_CONFIG_FILE = os.environ.get("DOUYIN_CONFIG", "")
PORT = int(os.environ.get("GATEWAY_PORT", "8080"))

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


def extract_douyin_url(obj) -> str | None:
    """从 Douyin API 的 hybrid 响应里挑可播放地址。纯函数，可单测。

    优先无水印字段（nwm_video_url*），其次任意 play_addr / download_addr
    里的 http 地址；都没有返回 None（调用方如实报错）。
    """
    found: dict[str, str] = {}

    def walk(node, key_hint=""):
        if isinstance(node, dict):
            for k, v in node.items():
                walk(v, k)
        elif isinstance(node, list):
            for v in node:
                walk(v, key_hint)
        elif isinstance(node, str):
            s = node.strip()
            if s.startswith("http"):
                found.setdefault(key_hint, s)

    walk(obj)
    for key in ("nwm_video_url_HQ", "nwm_video_url", "nwm_video_url_ HQ"):
        if key in found:
            return found[key]
    for key, val in found.items():
        if "play" in key or "download" in key:
            return val
    return next(iter(found.values()), None)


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
            return (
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


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # 只打状态行，不记录查询参数（链接可能含隐私）
        pass

    def _json(self, status: int, payload: dict):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/health":
            # 只报告 Cookie 配置文件是否存在（布尔），永不回传内容/路径细节
            self._json(200, {
                "ok": True,
                "service": "screenbridge-gateway",
                "cookies_file_present": bool(
                    COOKIES_FILE and os.path.exists(COOKIES_FILE)
                ),
                "douyin_config_present": bool(
                    DOUYIN_CONFIG_FILE and os.path.exists(DOUYIN_CONFIG_FILE)
                ),
            })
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
