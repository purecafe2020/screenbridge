# Windows 的"不安全"提示怎么处理

## 为什么会弹

Flutter 打出来的 exe **没有代码签名**（本机检查：`Get-AuthenticodeSignature` → `NotSigned`）。
Windows SmartScreen 对没有签名、没有下载信誉的新程序一律拦截，提示"已保护你的电脑"。

这不是病毒，也不是文件损坏。任何个人开发者第一次发布 exe 都会遇到。

## 只是自己用 / 验证功能

弹窗里点 **「更多信息」→「仍要运行」**。

或者直接用终端启动（不经过资源管理器的 SmartScreen 提示）：

```powershell
& "C:\Users\jlcgg\Documents\Loomy Workspace\ScreenBridge\apps\mobile\build\windows\x64\runner\Release\screenbridge_mobile.exe"
```

如果文件是**从网上下载的**（不是本机编译的），还可能带 `Zone.Identifier` 标记，
可以解除：右键 → 属性 → 勾选"解除锁定"，或：

```powershell
Unblock-File -Path "你的exe路径"
```

**不要关闭整个 SmartScreen /  Defender** —— 那会把真正的防护也关掉。

## 要对外发布

按性价比排序：

### 1. 代码签名证书（推荐）

| 类型 | 效果 | 大致成本 |
|---|---|---|
| OV 证书 | 消除"未知发布者"；SmartScreen 警告需累积信誉后消失 | 几百元/年 |
| EV 证书 | 签名后立刻建立 SmartScreen 信誉，基本不弹警告 | 一两千元/年，通常带硬件令牌 |

拿到证书后，仓库里已备好签名脚本：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File desktop/windows/sign.ps1 `
  -PfxPath "C:\certs\my.pfx" -PfxPassword "你的密码"
```

它会给 Release 目录下**所有 exe 和 dll** 签名并加时间戳，最后逐个验证签名状态。
注意：**签名要在每次 `flutter build windows` 之后重做**，重新打包会丢签名。

EV 证书在硬件令牌里，signtool 通常用 `/csp <CSP名> /k <私钥名> /n <证书主题>` 替代 `/f /p`，
拿到证书按服务商给的说明改一下脚本参数即可。

### 2. 免费：向 Microsoft 提交 SmartScreen 检查

把安装包/EXE 提交给 Microsoft Defender SmartScreen 审核，通过后该文件不再报警。
免费，但要等审核，且换版本后要重新提交。

### 3. Microsoft Store

打包成 MSIX 上架商店，用户从商店下载不弹此提示。
需要开发者账号和商店审核，适合想长期正规分发的场景。

## 我的建议

现在先用「更多信息 → 仍要运行」把功能验证完；等真要推广时上 **OV 证书 + SmartScreen 提交**，
对个人开源工具这个组合够用，不必一上来就买 EV。
