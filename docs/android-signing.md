# Android 签名与"签名冲突"问题

## 为什么会出现"签名冲突"

Android 不允许签名不同的 APK 覆盖安装。历史上冲突来自三处：

- CI 在全新 runner 上构建，Flutter 自动生成临时 debug keystore，**每次签名都不同**
- 本机 `flutter run` 的 debug/profile 构建用本机 debug key，与 release 包签名不同
- 本地 versionCode 恒为 1，CI 包 versionCode 也恒为 1，升级/降级判定全靠运气

最坑的一点：`flutter run` 安装失败（签名冲突**或**版本降级）时，
Flutter 工具会**自动卸载已装的旧版再重装**，App 数据（授权凭证、
电视配对/ADB 密钥、收藏、登录会话）随卸载一起没了。所以签名和
versionCode 必须一起治，不能只治一半。

## 现在的规则（2026-12-23 起）

固定签名密钥，本地和 CI 共用。密钥**不进仓库**（公开仓库泄露密钥
等于任何人都能用你的名义发应用），而是：

- 本地：`apps/mobile/signing/screenbridge.jks`（已被 .gitignore 忽略，
  `*.jks`/`*.keystore`/`key.properties` 全仓忽略）
- CI：从 GitHub Secret `ANDROID_KEYSTORE_B64`（base64）运行时还原

固定签名指纹：`SHA-256 d7bd3591...8850`

构建类型签名（`apps/mobile/android/app/build.gradle.kts`）：

| 构建 | 有 keystore 时 | 无 keystore 时 |
|---|---|---|
| release | 固定密钥 | **直接构建失败**（不产出不兼容的包） |
| debug（`flutter run`） | 固定密钥，可覆盖 release 包、数据保留 | 回退自动 debug key（仅为新 clone 能编） |
| profile | 固定密钥 | 回退自动 debug key |

⚠️ 无 keystore 的 debug 包**不能**覆盖手机上已装的 release 包：
签名冲突时 Flutter 会自动卸载旧版丢数据。在装有正式版的手机上
测试前，先把 keystore 放回 `apps/mobile/signing/`。

CI（`.github/workflows/release.yml`）：

- 没配 `ANDROID_KEYSTORE_B64` secret 时**在还原密钥那一步直接失败**
  并报明确错误，不再假装"回退 debug 签名"（旧文案与 gradle 实际
  行为不符：release 缺密钥本来就会构建失败，只是失败得晚、报得糊）。
- 版本打戳 `version: <tag>+<run_number>`：Android versionCode =
  run_number，随 CI 运行单调递增，正式版升级永远不是"降级"。

## versionCode 与本地测试（重要）

本地 pubspec 不带 `+build`，本地构建 versionCode = 1。手机上装的
若是 CI 正式版（versionCode = 当次 run_number，如 123），直接
`flutter run` 会被 Android 判为**版本降级**拒绝安装，Flutter 随即
自动卸载旧版——数据又没了。覆盖测试时带上不小于已装 versionCode
的 build number：

```powershell
# 先看已装 versionCode（手机已连接、adb 在 PATH）
adb shell dumpsys package io.screenbridge.screenbridge_mobile | Select-String versionCode
# 再用不小于它的 build number 跑（例：已装 123 就用 123 或更大）
cd apps\mobile
flutter run --build-number=123
```

签名一致 + versionCode 不降级，覆盖安装才真正保留数据。

## CI 需要配置的 Secret（在 GitHub 网页做）

仓库 → Settings → Secrets and variables → Actions → New repository secret：

| 名称 | 值 |
|---|---|
| `ANDROID_KEYSTORE_B64` | keystore 文件的 base64 文本 |

生成 base64 的命令（在有 keystore 的机器上）：

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("apps/mobile/signing/screenbridge.jks"))
```

## 一次性过渡：旧 debug 签名安装仍会冲突一次

如果手机上现在装的是旧的 debug 签名包（或签名与固定密钥不同的包），
新包（固定密钥）仍无法直接覆盖，Android 层面无解，必须卸载一次。
**卸载前先记下/备份**（App 内暂无数据导出功能）：

1. **授权码**：把注册码/Gumroad 码记下来。重装后重新输入即可激活：
   - Gumroad 码验证不计次（`increment_uses_count=false`），随便重输；
   - 国内码一码限 2 台，设备标识用 ANDROID_ID——注意 ANDROID_ID
     按签名区分，换签名后算新设备、占一个新名额；名额满时服务端
     KV 可清（联系支持/发卡人）。
2. **电视配对**：卸载丢配对记录和 ADB 主机密钥，装新版后重新配对一次。
3. **平台登录**：YouTube/地区平台/元宝登录会话在 WebView 里，
   卸载即丢，装新版后逐个重新登录（登录标记若被系统备份恢复，
   失效标记会自动清除并引导重登，不会假报已登录）。
4. 收藏/历史/设置：系统云备份/换机迁移开启时可恢复
   （`allowBackup` 已显式开启，备份范围 files/sharedpref/database；
   WebView Cookie 不进备份）。是否恢复取决于手机厂商备份开关，
   不保证——重要内容先截图留底。

这次卸载装上固定密钥的包之后就稳了：之后所有正式版、以及带
keystore 的本地 debug/profile 构建都同签名，覆盖安装保留数据。

## 注意

- 千万不要删除/丢失 keystore 文件，否则签名又变，用户又得卸载
- 不要把 keystore、key.properties、base64 文本提交进仓库或发到聊天里
- 覆盖安装失败时先停下看原因（签名？降级？），**不要顺手卸载**，
  卸载即丢数据；应用内更新提示同样会提醒这一点
