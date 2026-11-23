# ScreenBridge Mobile

Flutter 客户端，iOS + Android 双端。

## 开发

```bash
flutter pub get
flutter run
```

没有真机也可以开发：先启动仓库根的 `tools/mock-host`，再扫码/手动输入 IP 连接。

```bash
cd ../../tools/mock-host
dart run bin/mock_host.dart --pin 123456
```

## 结构

```
lib/
├─ core/
│  ├─ discovery.dart   UDP 广播发现
│  ├─ sb_client.dart   Protocol v1 客户端（info/pair/frame/stream）
│  └─ mjpeg.dart       multipart MJPEG 解析
├─ ui/
│  ├─ home_page.dart   扫描与设备列表
│  └─ device_page.dart 配对、预览、截图
└─ main.dart
```

## 测试

```bash
flutter test
```

覆盖协议模型解析、错误码分支与 MJPEG 跨分片解析。
