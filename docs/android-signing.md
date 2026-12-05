# Android 签名与"签名冲突"问题

## 为什么会出现"签名冲突"

Android 不允许签名不同的 APK 覆盖安装。你手机上原来的包和 GitHub Actions 构建的包签名不一致：

- CI 在全新 runner 上构建，Flutter 自动生成一个临时 debug keystore，**每次签名都不同**
- 本机构建用的是本机的另一个 keystore

结果就是自动更新下载的包装不上，提示"签名冲突"。

## 解决办法：固定一个签名密钥

现在仓库里配置了一个固定 keystore，本地和 CI 都用它签名。密钥**不进仓库**（公开仓库泄露密钥等于任何人都能用你的名义发应用），而是：

- 本地：`apps/mobile/signing/screenbridge.jks`（已被 .gitignore 忽略）
- CI：从 GitHub Secret `ANDROID_KEYSTORE_B64`（base64）运行时还原

固定签名指纹：`SHA-256 d7bd3591...8850`

## CI 需要配置的 Secret（在 GitHub 网页做）

仓库 → Settings → Secrets and variables → Actions → New repository secret：

| 名称 | 值 |
|---|---|
| `ANDROID_KEYSTORE_B64` | keystore 文件的 base64 文本 |

生成 base64 的命令（在有 keystore 的机器上）：

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("apps/mobile/signing/screenbridge.jks"))
```

**没配这个 secret 也不会挂**——workflow 会回退到 debug 签名。但那种包签名又不一定和已装的一致，所以强烈建议配上。

## 用户这次必须做一次：卸载旧包

因为新包签名（`d7bd...`）和手机上已装的旧包签名都不同，Android 不允许直接覆盖。

**这次一次性操作**：
1. 手机上卸载已装的 ScreenBridge
2. 从 Release 下载 v0.5.1（或更新版本）的 APK 安装

之后就稳了——所有新版本都用同一个固定 keystore 签名，App 内自动更新可以直接覆盖，不用再卸载。

## 注意

- 卸载会丢掉 App 内的设备配对记录和 ADB 密钥（主机密钥），装新版后需要重新配对一次电视
- 千万不要删除 keystore 文件，否则签名又变，用户又得卸载
