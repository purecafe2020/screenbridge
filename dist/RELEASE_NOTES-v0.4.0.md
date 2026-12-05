# ScreenBridge v0.4.0

用手机或电脑给安卓电视 / 智能投影截图，电视端零安装。

## 能做什么

- 局域网发现或直接输入电视 IP，ADB 配对连接
- 一键截图保存到相册，支持加水印、文字、时间戳
- 录屏（单段最长 180 秒）
- 源流录制：粘贴自己的 M3U 地址，直接录 HLS 流（绕开屏幕 DRM）

## 本次包含

- Android 安装包：`screenbridge-android-v0.4.0.apk`
- Windows 版：`screenbridge-windows-v0.4.0.zip`（含 Java ADB 桥，解压后运行 `screenbridge_mobile.exe`）

## 使用前要知道

1. 电视需开启「开发者选项 → 无线调试」，手机/电脑与电视在同一局域网
2. Windows 版需要本机安装 **JDK 21**（Kadb 需要），桥接层已随包附带
3. 受 DRM 保护的内容（Netflix、B站TV 等）系统层面截不到，App 会给出提示
4. Windows exe 未签名，首次运行点「更多信息 → 仍要运行」

## 完整说明

https://github.com/purecafe2020/screenbridge
