# 以后自己上传：一键脚本

push.ps1 内容见仓库根目录。用法：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File push.ps1 -Message "这次改了什么"
```

详细解释见 `docs/push-guide.md`。

# 构建审计（发版前预检）

```bash
python3 scripts/audit-build.py
```

把 2026-12-13 v0.23.0 七轮 CI 往返的病因（Kotlin DSL `#` 注释、
NDK 版本漂移、abiFilters 未清、find_library 重根、弃用字段、
`tar tzf | head` 管道陷阱、BUILD_SHARED_LIBS 大小写、解压目录名）
固化成 21 项秒级检查。CI 两个 job 的第一步都会跑它，本地发版前
也先跑一遍，全 PASS 再打 tag。
