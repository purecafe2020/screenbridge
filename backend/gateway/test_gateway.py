"""网关纯函数单测：python3 -m unittest test_gateway -v（不需要网络与 yt-dlp）。"""

import unittest

from gateway import (
    DOUYIN_RISK_HINT,
    extract_douyin_url,
    is_douyin_risk_error,
    pick_ytdlp_stream,
    route_for,
)


class RouteTest(unittest.TestCase):
    def test_douyin_hosts(self):
        self.assertEqual(route_for("https://v.douyin.com/abc/"), "douyin")
        self.assertEqual(route_for("https://www.tiktok.com/@u/video/1"), "douyin")

    def test_cloud_hosts(self):
        self.assertEqual(route_for("https://pan.baidu.com/s/1xxx"), "cloud")
        self.assertEqual(route_for("https://www.alipan.com/s/xxx"), "cloud")

    def test_default_ytdlp(self):
        self.assertEqual(route_for("https://www.youtube.com/watch?v=x"), "ytdlp")
        self.assertEqual(route_for("https://vimeo.com/123"), "ytdlp")


class DouyinExtractTest(unittest.TestCase):
    def test_prefers_no_watermark(self):
        obj = {
            "code": 200,
            "data": {
                "desc": "标题",
                "video_data": {
                    "wm_video_url": "https://cdn.example.com/wm.mp4",
                    "nwm_video_url": "https://cdn.example.com/clean.mp4",
                },
            },
        }
        self.assertEqual(extract_douyin_url(obj), "https://cdn.example.com/clean.mp4")

    def test_falls_back_to_play_addr(self):
        obj = {"data": {"video": {"play_addr": {"url_list": ["https://cdn.example.com/p.mp4"]}}}}
        self.assertEqual(extract_douyin_url(obj), "https://cdn.example.com/p.mp4")

    def test_derives_clean_from_playwm_logo(self):
        obj = {"data": {"video": {"download_addr": {"url_list": [
            "https://aweme.snssdk.com/aweme/v1/playwm/?logo_name=x&video_id=a"]}}}}
        self.assertEqual(
            extract_douyin_url(obj),
            "https://aweme.snssdk.com/aweme/v1/play/?video_id=a")

    def test_play_addr_beats_download_addr(self):
        obj = {"data": {"video": {
            "download_addr": {"url_list": ["https://cdn.example.com/dl.mp4"]},
            "play_addr": {"url_list": ["https://cdn.example.com/play.mp4"]},
        }}}
        self.assertEqual(extract_douyin_url(obj),
                         "https://cdn.example.com/play.mp4")

    def test_none_when_no_url(self):
        self.assertIsNone(extract_douyin_url({"code": 400, "data": {}}))


class YtdlpPickTest(unittest.TestCase):
    def test_picks_highest_muxed_mp4(self):
        info = {
            "title": "t",
            "http_headers": {"User-Agent": "UA"},
            "formats": [
                {"url": "https://x/360.mp4", "ext": "mp4", "height": 360,
                 "vcodec": "avc", "acodec": "aac", "tbr": 500},
                {"url": "https://x/720.mp4", "ext": "mp4", "height": 720,
                 "vcodec": "avc", "acodec": "aac", "tbr": 1200},
                {"url": "https://x/1080v.mp4", "ext": "mp4", "height": 1080,
                 "vcodec": "avc", "acodec": "none", "tbr": 2500},
            ],
        }
        picked = pick_ytdlp_stream(info)
        self.assertIsNotNone(picked)
        url, headers = picked
        self.assertEqual(url, "https://x/720.mp4")  # 1080 是纯视频分离流，不取
        self.assertEqual(headers.get("User-Agent"), "UA")

    def test_none_when_only_split_streams(self):
        info = {"formats": [
            {"url": "https://x/v.mp4", "ext": "mp4", "height": 1080,
             "vcodec": "avc", "acodec": "none"},
            {"url": "https://x/a.m4a", "ext": "m4a",
             "vcodec": "none", "acodec": "aac"},
        ]}
        self.assertIsNone(pick_ytdlp_stream(info))




class WatermarkPickTest(unittest.TestCase):
    def test_clean_format_beats_watermarked_download(self):
        info = {"formats": [
            {"url": "https://x/dl.mp4", "ext": "mp4", "height": 1080,
             "vcodec": "avc", "acodec": "aac", "format_id": "download_addr"},
            {"url": "https://x/play.mp4", "ext": "mp4", "height": 720,
             "vcodec": "avc", "acodec": "aac", "format_id": "play_addr"},
        ]}
        self.assertEqual(pick_ytdlp_stream(info)[0], "https://x/play.mp4")


class HlsFallbackTest(unittest.TestCase):
    def test_accepts_hls_master_playlist(self):
        info = {"formats": [
            {"url": "https://cdn.example.com/v720.m3u8",
             "protocol": "m3u8_native", "vcodec": "avc1", "acodec": "none",
             "height": 720},
            {"url": "https://cdn.example.com/v360.m3u8",
             "protocol": "m3u8_native", "vcodec": "avc1", "acodec": "none",
             "height": 360},
        ]}
        picked = pick_ytdlp_stream(info)
        self.assertIsNotNone(picked)
        self.assertEqual(picked[0], "https://cdn.example.com/v720.m3u8")


class ClassifyErrorTest(unittest.TestCase):
    def test_login_hint(self):
        from gateway import classify_ytdlp_error
        self.assertIn("登录态", classify_ytdlp_error(
            "ERROR: [facebook] Login required to access this content"))

    def test_network_hint(self):
        from gateway import classify_ytdlp_error
        self.assertIn("连不上", classify_ytdlp_error(
            "ERROR: Unable to download webpage: timed out"))

    def test_rate_limit_hint(self):
        from gateway import classify_ytdlp_error
        self.assertIn("限流", classify_ytdlp_error("HTTP Error 429"))

    def test_generic_hint(self):
        from gateway import classify_ytdlp_error
        self.assertIn("提取失败", classify_ytdlp_error("something odd"))


class PlatformPickTest(unittest.TestCase):
    """X/IG/FB/Reddit/快手/微博/小红书等平台的格式形态。"""

    def test_x_muxed_variants_pick_highest(self):
        info = {"formats": [
            {"url": "https://video.twimg.com/v/360.mp4", "ext": "mp4",
             "height": 360, "vcodec": "h264", "acodec": "aac", "tbr": 632},
            {"url": "https://video.twimg.com/v/720.mp4", "ext": "mp4",
             "height": 720, "vcodec": "h264", "acodec": "aac", "tbr": 2176},
        ]}
        self.assertEqual(pick_ytdlp_stream(info)[0],
                         "https://video.twimg.com/v/720.mp4")

    def test_instagram_single_mp4_without_codecs(self):
        info = {"url": "https://scontent.cdninstagram.com/reel.mp4",
                "ext": "mp4", "title": "reel"}
        self.assertEqual(pick_ytdlp_stream(info)[0], info["url"])

    def test_reddit_hls_beats_silent_dash(self):
        info = {"formats": [
            {"url": "https://v.redd.it/a/DASH_720.mp4", "ext": "mp4",
             "height": 720, "vcodec": "avc", "acodec": "none"},
            {"url": "https://v.redd.it/a/HLSPlaylist.m3u8",
             "protocol": "m3u8_native", "height": 720,
             "vcodec": "avc", "acodec": "none"},
        ]}
        self.assertEqual(pick_ytdlp_stream(info)[0],
                         "https://v.redd.it/a/HLSPlaylist.m3u8")

    def test_playlist_entries_first_playable(self):
        info = {"entries": [
            {"formats": []},
            {"url": "https://cdn.example.com/a.mp4", "ext": "mp4"},
        ]}
        self.assertEqual(pick_ytdlp_stream(info)[0],
                         "https://cdn.example.com/a.mp4")


class ClassifyPlatformErrorTest(unittest.TestCase):
    def test_region_hint(self):
        from gateway import classify_ytdlp_error
        self.assertIn("地区限制", classify_ytdlp_error(
            "ERROR: This video is not available in your country"))

    def test_deleted_hint(self):
        from gateway import classify_ytdlp_error
        self.assertIn("已被删除", classify_ytdlp_error(
            "ERROR: [youtube] Video unavailable. This video has been removed"))

    def test_bot_check_hint(self):
        from gateway import classify_ytdlp_error
        self.assertIn("cookies.txt", classify_ytdlp_error(
            "Sign in to confirm you're not a bot"))


class DouyinRiskErrorTest(unittest.TestCase):
    def test_risk_control_signatures(self):
        self.assertTrue(is_douyin_risk_error("HTTP Error 403: Blocked by ArgusSecurityPlugin"))
        self.assertTrue(is_douyin_risk_error("Fresh cookies needed"))
        self.assertTrue(is_douyin_risk_error("a_bogus signature missing"))

    def test_unrelated_errors_not_risk(self):
        self.assertFalse(is_douyin_risk_error("HTTP Error 404: Not Found"))
        self.assertFalse(is_douyin_risk_error("timed out"))

    def test_hint_points_to_in_app_parsing(self):
        self.assertIn("App 内", DOUYIN_RISK_HINT)
        self.assertIn("风控", DOUYIN_RISK_HINT)


class DrmPlatformTest(unittest.TestCase):
    def test_drm_hosts_recognized(self):
        from gateway import drm_platform_for
        for u in (
            "https://www.coupangplay.com/title/1",
            "https://www.tving.com/contents/1",
            "https://www.wavve.com/player/1",
            "https://www.catchplay.com/title/1",
            "https://www.netflix.com/watch/1",
        ):
            self.assertIsNotNone(drm_platform_for(u), u)

    def test_free_platforms_not_drm(self):
        from gateway import drm_platform_for
        self.assertIsNone(drm_platform_for("https://tver.jp/episodes/1"))
        self.assertIsNone(drm_platform_for("https://abema.tv/video/1"))

    def test_jp_kr_geo_and_login_hints(self):
        from gateway import classify_ytdlp_error
        self.assertIn("地区限制", classify_ytdlp_error(
            "お住まいの地域ではご覧いただけません"))
        self.assertIn("地区限制", classify_ytdlp_error(
            "국내에서만 시청 가능합니다"))
        self.assertIn("登录态", classify_ytdlp_error("ログインが必要です"))

# ---------------------------------------------------------------------------
# 磁力 P1：qBittorrent 全 mock（注入 transport，不走真实网络），
# HTTP 层用本地回环临时端口验证路由/Range/错误形态。
# ---------------------------------------------------------------------------

import base64 as _b64
import json as _json
import os as _os
import tempfile as _tempfile
import threading as _threading
import urllib.error as _urlerr
import urllib.request as _urlreq
from http.server import ThreadingHTTPServer as _Server

import gateway as _gw

_HASH = "0123456789abcdef0123456789abcdef01234567"
_MAGNET = f"magnet:?xt=urn:btih:{_HASH}&dn=test"


class FakeQbit:
    """记录所有调用的假 qBittorrent transport。"""

    def __init__(self, login_ok=True, unreachable=False):
        self.calls = []
        self.login_ok = login_ok
        self.unreachable = unreachable

    def __call__(self, method, url, form, headers):
        self.calls.append((method, url, form, headers))
        if self.unreachable:
            raise OSError("connection refused")
        if url.endswith("/api/v2/auth/login"):
            if not self.login_ok:
                return 200, {}, b"Fails."
            return 200, {"Set-Cookie": "SID=fakesession; HttpOnly"}, b"Ok."
        if url.endswith("/api/v2/torrents/info"):
            return 200, {}, _json.dumps([{
                "hash": _HASH, "name": "movie", "state": "downloading",
                "progress": 0.5, "size": 1000, "downloaded": 500,
                "dlspeed": 100, "upspeed": 10, "eta": 5, "ratio": 0.1,
                "num_seeds": 3, "num_leechs": 1, "category": "screenbridge",
                "save_path": "/downloads", "added_on": 1, "completion_on": 0,
            }]).encode()
        if "/api/v2/torrents/files" in url:
            return 200, {}, _json.dumps([
                {"index": 0, "name": "movie.mkv", "size": 900,
                 "progress": 0.5, "priority": 1, "availability": 1.0},
                {"index": 1, "name": "readme.txt", "size": 100,
                 "progress": 0.0, "priority": 0, "availability": 1.0},
            ]).encode()
        return 200, {}, b""


class MagnetPureTest(unittest.TestCase):
    def test_extract_and_hash_hex(self):
        text = f"【标题】{_MAGNET} 复制打开"
        self.assertEqual(_gw.extract_magnet(text), _MAGNET)
        self.assertEqual(_gw.magnet_info_hash(_MAGNET), _HASH)

    def test_base32_hash(self):
        b32 = _b64.b32encode(bytes.fromhex(_HASH)).decode().rstrip("=")
        self.assertEqual(len(b32), 32)
        self.assertEqual(
            _gw.magnet_info_hash(f"magnet:?xt=urn:btih:{b32}"), _HASH)

    def test_invalid_magnet(self):
        self.assertIsNone(_gw.extract_magnet("magnet:?xt=urn:btih:xyz"))
        self.assertIsNone(_gw.magnet_info_hash("https://example.com/x"))

    def test_parse_range(self):
        self.assertIsNone(_gw.parse_range("", 100))
        self.assertEqual(_gw.parse_range("bytes=0-9", 100), (0, 9))
        self.assertEqual(_gw.parse_range("bytes=90-", 100), (90, 99))
        self.assertEqual(_gw.parse_range("bytes=-10", 100), (90, 99))
        self.assertEqual(_gw.parse_range("bytes=0-9999", 100), (0, 99))
        for bad in ("bytes=100-", "bytes=50-40", "bytes=0-1,3-4", "junk"):
            with self.assertRaises(_gw.MagnetError) as cm:
                _gw.parse_range(bad, 100)
            self.assertEqual(cm.exception.status, 416)


class MagnetGatewayHttpTest(unittest.TestCase):
    """回环 HTTP 集成：monkeypatch 网关全局配置与 qBittorrent 客户端。"""

    def setUp(self):
        self.tmp = _tempfile.mkdtemp()
        with open(_os.path.join(self.tmp, "movie.mkv"), "wb") as f:
            f.write(b"0123456789" * 10)  # 100 字节
        _os.makedirs(_os.path.join(self.tmp, "sub"))
        with open(_os.path.join(self.tmp, "sub", "ep.mp4"), "wb") as f:
            f.write(b"x" * 10)
        with open(_os.path.join(self.tmp, "skip.part"), "wb") as f:
            f.write(b"x")
        self.fake = FakeQbit()
        self._saved = (_gw.QBIT_URL, _gw.QBIT_USER, _gw.QBIT_PASS,
                       _gw.MAGNET_DOWNLOAD_DIR, _gw._qbit_client)
        _gw.QBIT_URL = "http://qbit.local:8081"
        _gw.QBIT_USER = "admin"
        _gw.QBIT_PASS = "secret"
        _gw.MAGNET_DOWNLOAD_DIR = self.tmp
        _gw._qbit_client = _gw.QbitClient(
            _gw.QBIT_URL, _gw.QBIT_USER, _gw.QBIT_PASS,
            transport=self.fake)
        _gw._health_cache.update({"at": 0.0, "magnet": None})
        self.server = _Server(("127.0.0.1", 0), _gw.Handler)
        self.port = self.server.server_address[1]
        self.thread = _threading.Thread(target=self.server.serve_forever,
                                         daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        (_gw.QBIT_URL, _gw.QBIT_USER, _gw.QBIT_PASS,
         _gw.MAGNET_DOWNLOAD_DIR, _gw._qbit_client) = self._saved

    def _req(self, method, path, body=None, headers=None):
        data = _json.dumps(body).encode() if body is not None else None
        req = _urlreq.Request(
            f"http://127.0.0.1:{self.port}{path}", data=data,
            method=method,
            headers={"Content-Type": "application/json", **(headers or {})})
        try:
            with _urlreq.urlopen(req, timeout=5) as res:
                return res.status, dict(res.headers.items()), res.read()
        except _urlerr.HTTPError as e:
            return e.code, dict(e.headers.items()), e.read()

    def test_add_sets_sequential_and_share_limits(self):
        status, _h, body = self._req("POST", "/magnet/add",
                                     {"magnet": _MAGNET})
        self.assertEqual(status, 200)
        self.assertEqual(_json.loads(body)["data"]["hash"], _HASH)
        add = [c for c in self.fake.calls
               if c[1].endswith("/torrents/add")][0]
        self.assertEqual(add[2]["sequentialDownload"], "true")
        self.assertEqual(add[2]["firstLastPiecePrioritized"], "true")
        self.assertEqual(add[2]["paused"], "true")
        limits = [c for c in self.fake.calls
                  if c[1].endswith("/torrents/setShareLimits")][0]
        self.assertEqual(limits[2]["ratioLimit"], "1.0")
        self.assertEqual(limits[2]["seedingTimeLimit"], "1440")
        # 登录 cookie 被后续请求带上，凭据不出现在响应里
        self.assertIn("SID=fakesession", add[3].get("Cookie", ""))
        self.assertNotIn(b"secret", body)

    def test_add_invalid_magnet_400(self):
        status, _h, body = self._req("POST", "/magnet/add",
                                     {"magnet": "https://example.com"})
        self.assertEqual(status, 400)
        self.assertEqual(_json.loads(body)["error"], "invalid_magnet")

    def test_list_and_files(self):
        status, _h, body = self._req("GET", "/magnet/list")
        self.assertEqual(status, 200)
        task = _json.loads(body)["data"][0]
        self.assertEqual(task["name"], "movie")
        self.assertEqual(task["dlspeed"], 100)
        status, _h, body = self._req("GET", f"/magnet/files?hash={_HASH}")
        data = _json.loads(body)["data"]
        self.assertTrue(data["ready"])
        self.assertEqual(data["files"][1]["priority"], 0)

    def test_control_actions(self):
        for action, endpoint, form_key, form_val in (
            ("pause", "/torrents/pause", "hashes", _HASH),
            ("resume", "/torrents/resume", "hashes", _HASH),
            ("delete", "/torrents/delete", "deleteFiles", "false"),
            ("deleteFiles", "/torrents/delete", "deleteFiles", "true"),
        ):
            status, _h, _b = self._req(
                "POST", "/magnet/control",
                {"hash": _HASH, "action": action})
            self.assertEqual(status, 200, action)
            call = [c for c in self.fake.calls
                    if c[1].endswith(endpoint)][-1]
            self.assertEqual(call[2][form_key], form_val)
        status, _h, _b = self._req(
            "POST", "/magnet/control",
            {"hash": _HASH, "action": "filePrio",
             "fileIds": [1], "priority": 0})
        self.assertEqual(status, 200)
        call = [c for c in self.fake.calls
                if c[1].endswith("/torrents/filePrio")][0]
        self.assertEqual(call[2], {"hash": _HASH, "id": "1",
                                   "priority": "0"})

    def test_library_list_and_range(self):
        status, _h, body = self._req("GET", "/library/list")
        items = _json.loads(body)["data"]
        names = {i["name"] for i in items}
        self.assertEqual(names, {"movie.mkv", "ep.mp4"})  # .part 不进库
        movie = [i for i in items if i["name"] == "movie.mkv"][0]
        status, headers, body = self._req(
            "GET", f"/library/file/{movie['id']}")
        self.assertEqual(status, 200)
        self.assertEqual(len(body), 100)
        self.assertEqual(headers.get("Accept-Ranges"), "bytes")
        status, headers, body = self._req(
            "GET", f"/library/file/{movie['id']}",
            headers={"Range": "bytes=10-19"})
        self.assertEqual(status, 206)
        self.assertEqual(body, b"0123456789")
        self.assertEqual(headers.get("Content-Range"), "bytes 10-19/100")
        status, _h, body = self._req(
            "GET", f"/library/file/{movie['id']}",
            headers={"Range": "bytes=-5"})
        self.assertEqual((status, body), (206, b"56789"))
        status, headers, _b = self._req(
            "GET", f"/library/file/{movie['id']}",
            headers={"Range": "bytes=1000-"})
        self.assertEqual(status, 416)
        self.assertEqual(headers.get("Content-Range"), "bytes */100")

    def test_library_traversal_rejected(self):
        evil = _gw.library_id_for("../etc/passwd")
        status, _h, body = self._req("GET", f"/library/file/{evil}")
        self.assertEqual(status, 403)
        self.assertEqual(_json.loads(body)["error"], "invalid_id")
        abs_evil = _gw.library_id_for("/etc/passwd")
        status, _h, _b = self._req("GET", f"/library/file/{abs_evil}")
        self.assertIn(status, (403, 404))

    def test_health_extended(self):
        # 探活走独立客户端；把 QbitClient 换成注入 fake 的工厂验证形态
        orig = _gw.QbitClient
        _gw.QbitClient = lambda *a, **k: orig(
            *a, transport=self.fake,
            **{k2: v for k2, v in k.items() if k2 != "transport"})
        try:
            status, _h, body = self._req("GET", "/health")
        finally:
            _gw.QbitClient = orig
        magnet = _json.loads(body)["magnet"]
        self.assertTrue(magnet["configured"])
        self.assertTrue(magnet["qbitReachable"])
        self.assertTrue(magnet["qbitAuthOk"])
        self.assertIsNotNone(magnet["diskFreeBytes"])

    def test_auth_failed(self):
        _gw._qbit_client = _gw.QbitClient(
            _gw.QBIT_URL, _gw.QBIT_USER, "wrong",
            transport=FakeQbit(login_ok=False))
        status, _h, body = self._req("GET", "/magnet/list")
        self.assertEqual(status, 502)
        payload = _json.loads(body)
        self.assertEqual(payload["error"], "auth_failed")
        self.assertIn("QBIT_PASS", payload["guidance"])

    def test_unreachable(self):
        _gw._qbit_client = _gw.QbitClient(
            _gw.QBIT_URL, _gw.QBIT_USER, _gw.QBIT_PASS,
            transport=FakeQbit(unreachable=True))
        status, _h, body = self._req("GET", "/magnet/list")
        self.assertEqual(status, 502)
        self.assertEqual(_json.loads(body)["error"], "unreachable")

    def test_not_configured(self):
        _gw.QBIT_URL = ""
        _gw.QBIT_USER = ""
        _gw._qbit_client = None
        status, _h, body = self._req("POST", "/magnet/add",
                                     {"magnet": _MAGNET})
        self.assertEqual(status, 503)
        payload = _json.loads(body)
        self.assertEqual(payload["error"], "not_configured")
        self.assertIn("QBIT_URL", payload["guidance"])


# ---------------------------------------------------------------------------
# 配对 + Cookie 上传：状态机/校验/落盘单测（注入 now 测过期，
# 不真等 10 分钟）+ 回环 HTTP 集成。Cookie 样本值用假值，
# 并断言它永不出现在任何响应/错误里。
# ---------------------------------------------------------------------------

import stat as _stat

_COOKIE_LINE = ".example.com\tTRUE\t/\tTRUE\t1893456000\tsession\tFAKESECRETVALUE"
_COOKIES_TEXT = "# Netscape HTTP Cookie File\n" + _COOKIE_LINE + "\n"


class PairingTestBase(unittest.TestCase):
    def setUp(self):
        self.tmp = _tempfile.mkdtemp()
        self.cookies_path = _os.path.join(self.tmp, "cookies.txt")
        self._saved_cookies_file = _gw.COOKIES_FILE
        _gw.COOKIES_FILE = self.cookies_path
        _gw._reset_pairing_state()

    def tearDown(self):
        _gw.COOKIES_FILE = self._saved_cookies_file
        _gw._reset_pairing_state()

    def _upload_token(self, now=1000.0):
        started = _gw.pair_start(now=now)
        return _gw.pair_claim(started["token"], now=now)["upload_token"]


class PairStartClaimTest(PairingTestBase):
    def test_start_shape_and_claim(self):
        started = _gw.pair_start(now=1000.0)
        self.assertGreaterEqual(len(started["token"]), 32)
        self.assertEqual(started["expires_in"], 600)
        self.assertIn("<token>", started["payload_hint"])
        claimed = _gw.pair_claim(started["token"], now=1001.0)
        self.assertGreaterEqual(len(claimed["upload_token"]), 32)
        self.assertEqual(claimed["expires_in"], 600)
        self.assertNotEqual(claimed["upload_token"], started["token"])

    def test_tokens_are_random(self):
        tokens = {_gw.pair_start(now=1000.0)["token"] for _ in range(20)}
        self.assertEqual(len(tokens), 20)

    def test_single_active_pair_token(self):
        first = _gw.pair_start(now=1000.0)["token"]
        second = _gw.pair_start(now=1000.0)["token"]
        with self.assertRaises(_gw.PairError) as cm:
            _gw.pair_claim(first, now=1000.0)
        self.assertEqual(cm.exception.status, 401)
        self.assertIn("upload_token", _gw.pair_claim(second, now=1000.0))

    def test_new_start_invalidates_upload_token(self):
        upload_token = self._upload_token()
        _gw.pair_start(now=1000.0)  # 重新发起配对，旧上传令牌作废
        with self.assertRaises(_gw.PairError):
            _gw.upload_cookies(upload_token, _COOKIES_TEXT, now=1000.0)
        self.assertFalse(_os.path.exists(self.cookies_path))

    def test_wrong_token_rejected_but_real_one_survives(self):
        token = _gw.pair_start(now=1000.0)["token"]
        for wrong in ("wrong", "", None, 12345, "配对码伪造", token + "x"):
            with self.assertRaises(_gw.PairError) as cm:
                _gw.pair_claim(wrong, now=1000.0)
            self.assertEqual(cm.exception.code, "invalid_token")
            self.assertEqual(cm.exception.status, 401)
        self.assertIn("upload_token", _gw.pair_claim(token, now=1000.0))

    def test_claim_consumes_pair_token(self):
        token = _gw.pair_start(now=1000.0)["token"]
        _gw.pair_claim(token, now=1000.0)
        with self.assertRaises(_gw.PairError):
            _gw.pair_claim(token, now=1000.0)  # 重用拒绝

    def test_pair_token_expiry(self):
        token = _gw.pair_start(now=1000.0)["token"]
        with self.assertRaises(_gw.PairError):
            _gw.pair_claim(token, now=1000.0 + 600)  # 到期即失效
        token2 = _gw.pair_start(now=2000.0)["token"]
        self.assertIn("upload_token",
                      _gw.pair_claim(token2, now=2000.0 + 599))


class CookieUploadTest(PairingTestBase):
    def test_upload_writes_0600_and_reports_count_only(self):
        result = _gw.upload_cookies(self._upload_token(), _COOKIES_TEXT,
                                     now=1000.0)
        self.assertTrue(result["saved"])
        self.assertEqual(result["cookie_count"], 1)
        self.assertNotIn("FAKESECRETVALUE", _json.dumps(result))
        with open(self.cookies_path, encoding="utf-8") as f:
            self.assertEqual(f.read(), _COOKIES_TEXT)
        mode = _stat.S_IMODE(_os.stat(self.cookies_path).st_mode)
        self.assertEqual(mode, 0o600)
        # 原子写不留临时文件
        self.assertEqual(_os.listdir(self.tmp), ["cookies.txt"])

    def test_upload_token_single_use(self):
        upload_token = self._upload_token()
        _gw.upload_cookies(upload_token, _COOKIES_TEXT, now=1000.0)
        other = _COOKIES_TEXT.replace("FAKESECRETVALUE", "OTHERVALUE")
        with self.assertRaises(_gw.PairError) as cm:
            _gw.upload_cookies(upload_token, other, now=1000.0)
        self.assertEqual(cm.exception.status, 401)
        with open(self.cookies_path, encoding="utf-8") as f:
            self.assertIn("FAKESECRETVALUE", f.read())  # 未被覆盖

    def test_wrong_and_expired_upload_token(self):
        upload_token = self._upload_token()
        with self.assertRaises(_gw.PairError):
            _gw.upload_cookies("wrong", _COOKIES_TEXT, now=1000.0)
        with self.assertRaises(_gw.PairError):
            _gw.upload_cookies(upload_token, _COOKIES_TEXT, now=1600.0)
        self.assertFalse(_os.path.exists(self.cookies_path))

    def test_unset_cookies_file_refused_honestly(self):
        _gw.COOKIES_FILE = ""
        upload_token = self._upload_token()
        with self.assertRaises(_gw.PairError) as cm:
            _gw.upload_cookies(upload_token, _COOKIES_TEXT, now=1000.0)
        self.assertEqual(cm.exception.code, "not_configured")
        self.assertEqual(cm.exception.status, 503)
        self.assertIn("YTDLP_COOKIES", cm.exception.guidance)
        # 未配置不消费令牌：配好路径后同一令牌还能用
        _gw.COOKIES_FILE = self.cookies_path
        self.assertTrue(_gw.upload_cookies(
            upload_token, _COOKIES_TEXT, now=1000.0)["saved"])

    def test_missing_directory_refused(self):
        _gw.COOKIES_FILE = _os.path.join(self.tmp, "nope", "cookies.txt")
        with self.assertRaises(_gw.PairError) as cm:
            _gw.upload_cookies(self._upload_token(), _COOKIES_TEXT,
                               now=1000.0)
        self.assertEqual(cm.exception.code, "not_configured")
        self.assertFalse(_os.path.exists(_os.path.join(self.tmp, "nope")))

    def test_replaces_existing_and_tightens_permissions(self):
        with open(self.cookies_path, "w", encoding="utf-8") as f:
            f.write("old\n")
        _os.chmod(self.cookies_path, 0o644)
        _gw.upload_cookies(self._upload_token(), _COOKIES_TEXT, now=1000.0)
        with open(self.cookies_path, encoding="utf-8") as f:
            self.assertEqual(f.read(), _COOKIES_TEXT)
        self.assertEqual(
            _stat.S_IMODE(_os.stat(self.cookies_path).st_mode), 0o600)


class NetscapeValidateTest(PairingTestBase):
    def test_accepts_httponly_crlf_and_missing_header(self):
        text = ("#HttpOnly_.example.com\tTRUE\t/\tTRUE\t1893456000\t"
                 "session\tFAKESECRETVALUE\r\n"
                 "\r\n"
                 "# 注释行\r\n"
                 "example.com\tFALSE\t/path\tFALSE\t0\temptyval\t\r\n")
        normalized, count = _gw.validate_netscape_cookies(text)
        self.assertEqual(count, 2)
        self.assertTrue(normalized.startswith("# Netscape HTTP Cookie File\n"))
        self.assertNotIn("\r", normalized)
        self.assertTrue(normalized.endswith("\n"))

    def test_rejects_bad_lines_without_echoing_content(self):
        bad_texts = [
            ".example.com TRUE / TRUE 1893456000 session FAKESECRETVALUE",
            ".example.com\tTRUE\t/\tTRUE\t1893456000\tsession",  # 6 字段
            ".example.com\tMAYBE\t/\tTRUE\t1893456000\ts\tFAKESECRETVALUE",
            ".example.com\tTRUE\t/\tTRUE\tsoon\ts\tFAKESECRETVALUE",
            ".example.com\tTRUE\trelative\tTRUE\t1893456000\ts\tFAKESECRETVALUE",
            ".example.com\tTRUE\t/\tTRUE\t1893456000\t\tFAKESECRETVALUE",
            "bad domain\tTRUE\t/\tTRUE\t1893456000\ts\tFAKESECRETVALUE",
            "# 只有注释\n\n",
            "",
            "   \n",
            _COOKIE_LINE + "\x00",
        ]
        for text in bad_texts:
            with self.assertRaises(_gw.PairError, msg=text[:40]) as cm:
                _gw.validate_netscape_cookies(text)
            self.assertNotIn("FAKESECRETVALUE", cm.exception.msg)
            self.assertNotIn("FAKESECRETVALUE", cm.exception.guidance)

    def test_size_cap_and_token_not_consumed_on_bad_format(self):
        upload_token = self._upload_token()
        big = "# Netscape HTTP Cookie File\n" + (
            _COOKIE_LINE + "\n") * 5000  # 远超 256KB
        self.assertGreater(len(big.encode()), _gw.COOKIES_MAX_BYTES)
        with self.assertRaises(_gw.PairError) as cm:
            _gw.upload_cookies(upload_token, big, now=1000.0)
        self.assertEqual(cm.exception.code, "cookies_too_large")
        self.assertEqual(cm.exception.status, 413)
        with self.assertRaises(_gw.PairError):
            _gw.upload_cookies(upload_token, "不是 cookie", now=1000.0)
        self.assertFalse(_os.path.exists(self.cookies_path))
        # 格式/大小错误不消费令牌，改好后同一令牌可重试
        self.assertTrue(_gw.upload_cookies(
            upload_token, _COOKIES_TEXT, now=1000.0)["saved"])


class PairingConcurrencyTest(PairingTestBase):
    def _race(self, fn, n=8):
        barrier = _threading.Barrier(n)
        results, errors = [], []

        def run():
            barrier.wait()
            try:
                results.append(fn())
            except _gw.PairError as e:
                errors.append(e)

        threads = [_threading.Thread(target=run) for _ in range(n)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        return results, errors

    def test_concurrent_claim_exactly_one_wins(self):
        token = _gw.pair_start(now=1000.0)["token"]
        results, errors = self._race(
            lambda: _gw.pair_claim(token, now=1000.0))
        self.assertEqual(len(results), 1)
        self.assertEqual(len(errors), 7)

    def test_concurrent_upload_exactly_one_wins(self):
        upload_token = self._upload_token()
        results, errors = self._race(lambda: _gw.upload_cookies(
            upload_token, _COOKIES_TEXT, now=1000.0))
        self.assertEqual(len(results), 1)
        self.assertEqual(len(errors), 7)
        with open(self.cookies_path, encoding="utf-8") as f:
            self.assertEqual(f.read(), _COOKIES_TEXT)

    def test_concurrent_start_single_active(self):
        results, _errors = self._race(lambda: _gw.pair_start(now=1000.0))
        self.assertEqual(len(results), 8)
        wins = 0
        for r in results:
            try:
                _gw.pair_claim(r["token"], now=1000.0)
                wins += 1
            except _gw.PairError:
                pass
        self.assertEqual(wins, 1)


class PairingHttpTest(PairingTestBase):
    def setUp(self):
        super().setUp()
        self.server = _Server(("127.0.0.1", 0), _gw.Handler)
        self.port = self.server.server_address[1]
        self.thread = _threading.Thread(target=self.server.serve_forever,
                                         daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        super().tearDown()

    def _req(self, method, path, body=None):
        data = _json.dumps(body).encode() if body is not None else None
        req = _urlreq.Request(
            f"http://127.0.0.1:{self.port}{path}", data=data,
            method=method, headers={"Content-Type": "application/json"})
        try:
            with _urlreq.urlopen(req, timeout=5) as res:
                return res.status, res.read()
        except _urlerr.HTTPError as e:
            return e.code, e.read()

    def test_full_pairing_flow_over_http(self):
        status, body = self._req("POST", "/pair/start")
        self.assertEqual(status, 200)
        started = _json.loads(body)
        self.assertEqual(started["token"], started["data"]["token"])
        self.assertEqual(started["expires_in"], 600)
        self.assertIn("payload_hint", started)

        status, body = self._req("POST", "/pair/claim",
                                 {"token": "wrong"})
        self.assertEqual(status, 401)
        self.assertEqual(_json.loads(body)["error"], "invalid_token")

        status, body = self._req("POST", "/pair/claim",
                                 {"token": started["token"]})
        self.assertEqual(status, 200)
        upload_token = _json.loads(body)["upload_token"]

        status, body = self._req("POST", "/pair/claim",
                                 {"token": started["token"]})
        self.assertEqual(status, 401)  # 配对码已消费

        status, body = self._req("POST", "/cookies", {
            "upload_token": upload_token,
            "cookies_netscape": _COOKIES_TEXT})
        self.assertEqual(status, 200)
        self.assertTrue(_json.loads(body)["data"]["saved"])
        self.assertNotIn(b"FAKESECRETVALUE", body)
        with open(self.cookies_path, encoding="utf-8") as f:
            self.assertEqual(f.read(), _COOKIES_TEXT)
        self.assertEqual(
            _stat.S_IMODE(_os.stat(self.cookies_path).st_mode), 0o600)

        status, body = self._req("POST", "/cookies", {
            "upload_token": upload_token,
            "cookies_netscape": _COOKIES_TEXT})
        self.assertEqual(status, 401)  # 上传令牌单次

    def test_cookies_unconfigured_over_http(self):
        _gw.COOKIES_FILE = ""
        _s, body = self._req("POST", "/pair/start")
        token = _json.loads(body)["token"]
        _s, body = self._req("POST", "/pair/claim", {"token": token})
        upload_token = _json.loads(body)["upload_token"]
        status, body = self._req("POST", "/cookies", {
            "upload_token": upload_token,
            "cookies_netscape": _COOKIES_TEXT})
        self.assertEqual(status, 503)
        payload = _json.loads(body)
        self.assertEqual(payload["error"], "not_configured")
        self.assertNotIn(b"FAKESECRETVALUE", body)

    def test_pair_endpoints_are_post_only(self):
        for path in ("/pair/start", "/pair/claim", "/cookies"):
            status, _body = self._req("GET", path)
            self.assertEqual(status, 404, path)


if __name__ == "__main__":
    unittest.main()
