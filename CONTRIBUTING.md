# 参与贡献

欢迎！ScreenBridge 是个人维护的开源项目，贡献入口按"好上手"排序：

## 最容易参与：设备兼容矩阵

在 Issue 里按模板报你的设备：电视/投影型号、系统版本、无线调试是否
可用、截图/录屏是否成功。数据会汇总进 README 的兼容矩阵，帮后来人
少踩坑——这类贡献不需要写代码。

## 最适合写代码：新增一个解析器

解析器在 `apps/mobile/lib/core/stream_resolver.dart`，一个源类型一个
`StreamResolver` 实现（`canHandle` 判断 + `resolve` 解析），UI 与录制
都不用改。新增步骤：

1. 实现 resolver，在 `StreamResolvers.all` 里按优先级注册；
2. 给解析逻辑写单测（参考 `apps/mobile/test/playlist_test.dart`），
   用公开测试流或构造样本，不要用带凭据的真实地址；
3. 守住合规边界（见 `docs/parsing-compliance.md`）：只处理用户自己
   提供的链接，不碰 DRM、不绕过付费墙、不内置任何节目源。

播单格式解析（M3U/TXT/EPG 等）在 `hls_recorder.dart` /
`hls_playlist.dart`，同样要求纯函数 + 单测。

## 开发环境

Flutter 3.47.9（与 CI 一致）。`apps/mobile` 下：
`flutter analyze` 保持零问题，`flutter test` 保持全过，再提 PR。

## 发版

只有维护者打 tag 发版；CI 会自动盖版本号并双平台构建，
流程见 `docs/commercial-ops.md` 的发版清单。
