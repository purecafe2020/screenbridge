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


if __name__ == "__main__":
    unittest.main()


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
