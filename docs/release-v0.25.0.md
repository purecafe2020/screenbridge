# ScreenBridge v0.25.0 发版说明（草稿）

## 中文

解析播放深度修复版。这一版来自多平台逐条长播深度测试：
抖音、B站、YouTube、Facebook、X、Instagram、Reddit、微博
逐个播满数分钟，暴露的问题统一修复后合并。

- 点播中途断流/音频解码出错同位置自动恢复，不再整集失败；
  连播只在真播完时切下一集。
- 探针能通但播放器被 CDN 掐断时，自动本地中转拉取播放。
- B站长合集全集可选（点哪集解析哪集）；Facebook 预览流
  识别并换备选/如实提示。
- 播放器补齐基本盘：进度条常驻、清晰度切换、硬解/软解、
  音轨/字幕轨；多档平台默认最高清晰度。
- 合流双轨下载合并为带声音文件（注册版），失败如实报错。
- 最近播放恢复频道列表与断点；直链过期自动重解析续播。
- YouTube 被机器人检查时刷新游客身份重试，并给出可执行
  出路（换出口，或自建解析服务用自己的账号）。出口被平台
  标记时游客解析可能仍失败，本工具不绕过平台检查。

## English

Deep playback-fix release, from multi-platform long-play testing
(Douyin, Bilibili, YouTube, Facebook, X, Instagram, Reddit, Weibo).

- Mid-stream interruptions and audio decode errors recover in
  place; auto-next only fires at the real end.
- Local relay fallback when the probe connects but the player
  connection is cut by the CDN.
- Full Bilibili collections (resolve on tap); Facebook preview
  streams detected with fallback or honest notice.
- Player basics: always-visible seek bar, quality switching,
  hardware/software decode toggle, audio/subtitle tracks;
  highest quality tier by default on multi-tier platforms.
- Merged dual-track download to a single file with sound (Pro);
  failures reported honestly, never a silent file.
- Recent playback restores the channel list and position;
  expired direct links re-resolve and resume automatically.
- YouTube bot checks: guest identity refreshed once, then
  executable options are reported (switch exit, or self-hosted
  parser with your own account). When an exit is flagged by the
  platform, guest resolving may still fail — no bypass is offered.
