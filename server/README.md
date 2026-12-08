# ScreenBridge 授权服务（Cloudflare Worker）

一码限 2 台设备。App 激活时联网调这个服务，服务端记设备数，超了就拒绝。

## 为什么需要它

离线码谁拿到都能激活，App 不知道"这码已经几台设备在用了"。服务端就是那个统一记账的地方。

## 部署步骤（全程网页操作，不用装软件）

1. 注册 Cloudflare：打开 https://dash.cloudflare.com/sign-up ，用邮箱注册（免费额度足够，不用绑卡）。

2. 建 KV 数据库（存设备数）：
   - 左侧菜单 Workers & Pages → KV
   - Create a namespace，名字随便填（如 `sb-license`）
   - 建好后，点它，复制页面上的 **Namespace ID**（一串字母数字，下面要用）

3. 建 Worker：
   - 左侧 Workers & Pages → Create → Create Worker
   - 名字随便填（如 `screenbridge-license`），点 Deploy
   - 进去后点 **Edit code**，把 `server/src/index.js` 的全部内容复制粘贴进去，覆盖原内容，点 Deploy

4. 绑定 KV 到 Worker：
   - 在这个 Worker 页面 → Settings → Variables
   - KV Namespace Bindings → Add binding
   - Variable name 填 `LICENSE_KV`（必须一模一样），KV namespace 选第 2 步建的那个
   - 点 Save and deploy

5. 测试是否成功：
   - 浏览器打开你的 Worker 地址（`https://screenbridge-license.你的账号.workers.dev/health`）
   - 显示 `{"ok":true,...}` 就成了

6. 把 Worker 地址告诉我（形如 `https://screenbridge-license.xxx.workers.dev`），我把 App 的激活接口改成调它。

## 费用

免费额度：每天 10 万次请求、KV 每日大量读写。你这个激活场景一天用不了几十次，**永久免费**。

## 安全说明（v2 起）

- 现行码是 SBPRO2-（Ed25519 非对称签名）：私钥只在发卡机本地
  （tools/gen_license.py --gen-keypair 生成），App 和本服务只放公钥验签，
  源码公开也造不出码。
- v1 旧码（SBPRO-）的对称密钥曾随源码公开，已视为泄露：服务端仅在过渡期
  接受，且密钥必须配成 Worker 的 Secret（LEGACY_SECRET），不要写回代码；
  LEGACY_SUNSET（unix 秒）到期后自动停用，App 侧日落时间是 2027-06-01。
- 防转发仍靠设备数上限（一码 2 台）+ 发卡平台"一码一卖"。
- 设备 ID 用 App 生成的随机 UUID 存本地；用户清除 App 数据会重置计数机会，但普通用户不会这么做。

## v2 部署追加配置

在 Worker 的 Settings → Variables 里补三个变量（改完 redeploy）：

```
PUBLIC_KEY_B64 = <gen-keypair 打印的公钥>   （普通变量，可见无妨）
LEGACY_SECRET  = <v1 旧密钥>                （必须用 Secret 类型，加密存储）
LEGACY_SUNSET  = 1798761600                 （普通变量；示例为 2027-01-01 UTC）
```

不配 LEGACY_SECRET 就等于立即停用全部 v1 码，按你的迁移节奏决定。

## 接口（供 App 对接）

```
POST https://<你的worker>/activate
body: { "code": "SBPRO-...", "deviceId": "<uuid>" }

返回:
  { "ok": true, "used": 1, "max": 2 }              激活成功
  { "ok": false, "reason": "invalid" }             码无效/过期/伪造
  { "ok": false, "reason": "limit", ... }          超过 2 台
```
