# 已弃用：Android TV Host（v1 方案）

这个模块是 v1 阶段的「电视端 Host」实现：在电视/盒子上安装 APK，
用 `MediaProjection` 抓屏，通过自定义 HTTP 协议把画面传给手机。

**它不再是主路线**，原因见 [`../../docs/plan-v2-adb.md`](../../docs/plan-v2-adb.md)：

1. 需要前台服务常驻，电视上长期挂通知
2. 电视的省电策略容易杀掉后台服务
3. 部分设备上抓硬件解码视频会返回黑帧
4. 电视重启后授权失效，需重新点「允许」
5. 与「电视端零安装」的目标冲突

## 保留原因

当某台电视**无法开启无线调试**（部分厂商阉割了该功能）时，这个 APK 仍是可用的备选。
它可以独立编译安装，不依赖主程序。

## 自行编译

```bash
cd hosts/legacy-android-tv
./gradlew assembleDebug
# 产物：app/build/outputs/apk/debug/app-debug.apk
```

首次编译需在 `local.properties` 写入 `sdk.dir=<你的 Android SDK 路径>`。

## 注意

- 本模块的代码不再演进，也不会修 bug
- 它依赖的自定义协议在 `../../packages/protocol/` 中，同样标记为 legacy
- 使用前请阅读 [`../../docs/threat-model.md`](../../docs/threat-model.md)：该方案传输为明文 HTTP
