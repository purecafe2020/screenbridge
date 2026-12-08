# winget 提交说明

前置：Windows 包走 SignPath 签名后，winget 审核更顺；未签名也能提交，
但用户安装时会看到 SmartScreen 提示，README 里要写清。

## 首次提交

```powershell
winget install wingetcreate
wingetcreate new https://github.com/purecafe2020/screenbridge/releases/download/v<VERSION>/screenbridge-windows-v<VERSION>.zip
```

或手工改本目录三个模板文件（版本号、下载地址、ZIP 的 SHA-256），
再 fork microsoft/winget-pkgs 提 PR 到
`manifests/p/purecafe2020/ScreenBridge/<VERSION>/`。

## 后续版本

```powershell
wingetcreate update purecafe2020.ScreenBridge -v <VERSION> -u <新版 ZIP 地址> --submit
```

注意：installer.yaml 里写的是 Release 资产名 screenbridge-windows-v<版本>.zip，
与 .github/workflows/release.yml 的产物命名保持一致，改名要同步改这里。
