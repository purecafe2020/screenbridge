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

## 安全说明

- 签名算法内置在 App 和服务端（对称密钥），懂技术的人逆向能自己造码——这是"防君子"级别，挡住普通转发够用。
- 真正防转发靠的是设备数上限（一码 2 台）+ 发卡平台"一码一卖"。
- 设备 ID 用 App 生成的随机 UUID 存本地；用户清除 App 数据会重置计数机会，但普通用户不会这么做。

## 接口（供 App 对接）

```
POST https://<你的worker>/activate
body: { "code": "SBPRO-...", "deviceId": "<uuid>" }

返回:
  { "ok": true, "used": 1, "max": 2 }              激活成功
  { "ok": false, "reason": "invalid" }             码无效/过期/伪造
  { "ok": false, "reason": "limit", ... }          超过 2 台
```
