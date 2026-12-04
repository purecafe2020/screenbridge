# 以后怎么自己上传到 GitHub

仓库已经配好了，**你不用记复杂命令**。在本机打开 PowerShell，运行一条就行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Users\jlcgg\Documents\Loomy Workspace\ScreenBridge\push.ps1" -Message "这次改了什么"
```

脚本会自动完成：添加全部改动 → 提交 → 推送到 GitHub。

## 为什么不能直接 `git push`

这台机器访问 `github.com` 有两个坑：

1. **HTTPS 被 DNS 投毒**，连不上
2. SSH 22 端口会被本机代理的 fake-ip（`198.18.x.x`）拦截

所以仓库的 remote 已经设成 `ssh://git@ssh.github.com:443/...`，密钥放在工作区
`.screenbridge-ssh\id_ed25519`。脚本里会临时指定这把密钥，**不需要改你的全局 git 配置**。

## 手动执行（想自己敲命令时）

在 PowerShell 里依次执行：

```powershell
cd "C:\Users\jlcgg\Documents\Loomy Workspace\ScreenBridge"
$env:GIT_SSH_COMMAND = "ssh -i `"C:\Users\jlcgg\Documents\Loomy Workspace\.screenbridge-ssh\id_ed25519`" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20"
git add -A
git -c user.name="purecafe2020" -c user.email="48848280+purecafe2020@users.noreply.github.com" commit -m "说明"
git push origin main
```

## 验证有没有推上去

```powershell
git -c core.autocrlf=false ls-remote --heads origin
```

能看到 `refs/heads/main` 加一串编号，就是成功了。

## 注意

- **密钥别删**：删了就得重新生成并回 GitHub 账号换公钥
- **不要切回 HTTPS 地址**：会卡在超时
- 仓库地址：`https://github.com/purecafe2020/screenbridge`
