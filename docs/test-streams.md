# 公开测试流清单（源流功能回归用）

改解析/录制相关代码后，至少过一遍这张表。用前先在浏览器里确认链接还活着
（公开测试流偶尔会迁移）。全部为公开演示流，仅用于功能测试。

| 场景 | 地址 | 期望 |
|---|---|---|
| TS 点播（多码率 master） | https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8 | 能播放、能录制出 stream.ts |
| TS 点播（Apple 示例） | https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8 | master 选最高码率并录制 |
| fMP4/CMAF 点播 | https://demo.unified-streaming.com/k8s/features/stable/video/tears-of-steel/tears-of-steel.ism/.m3u8 | 录制出 stream.mp4，可直接播放 |
| 直播（滑动窗口） | https://test-streams.mux.dev/pts_shift/master.m3u8 | 录制不漏段（按序号跟踪），可随时停止 |
| AES-128 加密 | 用 tools 或本地脚本自建（见 apps/mobile/test/hls_test.dart 的固定向量先过单测） | 录制产物可播放；密钥只下载一次 |

自动化部分：parseM3u / pickBestVariant / parseMediaPlaylist / AES 解密
已有单元测试（apps/mobile/test/hls_test.dart），改动后先跑 `flutter test`。
