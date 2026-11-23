# ScreenBridge Protocol v1

> 机器可读的单一真源是 [`protocol.json`](../packages/protocol/protocol.json)。本文件是给人看的说明；两者冲突时以 `protocol.json` 为准，并应立刻修正本文件。

## 1. 角色

- **Host**：能拿到屏幕像素的一端（本项目主路线为 Android TV / 智能投影 / 安卓盒子）。
- **Client**：移动端（Flutter，iOS + Android）。

## 2. 发现（UDP 广播）

- 端口：`41234/UDP`
- Host 每 2 秒向 `255.255.255.255:41234` 广播一条 announce JSON。
- Client 发出 probe，Host 立即单播回一条 announce，降低首屏等待。
- Android 侧接收广播必须持有 `WifiManager.MulticastLock`，否则系统会丢弃。

announce 示例：

```json
{"sb":1,"v":1,"id":"5f2a...","name":"客厅电视","host":"192.168.1.23","port":8710,
 "caps":["shot","mjpeg"],"pairRequired":true,"tls":false}
```

> 为什么不用 mDNS：M0 阶段 UDP 广播 40 行代码就能两端跑通，且不依赖路由器是否转发 mDNS；很多家用路由器与企业网会屏蔽 mDNS 组播，而广播同样常被屏蔽——两条路都留，M1 再补 mDNS。

## 3. 配对

1. Client 拉 `GET /v1/info`，拿到 `pairRequired`。
2. Host 屏幕常驻显示 6 位 PIN。
3. Client `POST /v1/pair`，带上 PIN 与自己的设备名。
4. Host 校验通过 → 返回 `token`（默认 24 小时）；连续 5 次错误锁定 5 分钟。
5. Client 将 token 存本地，后续请求带 `Authorization: Bearer <token>`。

**M0 的安全边界**：token 由 Host 侧 `HMAC-SHA256(hostSecret, tokenId|exp)` 生成，`hostSecret` 每次进程启动随机。这意味着**Host 重启后所有 token 失效**，M0 阶段可接受。M1 引入 X25519 长期密钥 + TLS + 指纹固定后，才能免 PIN 重连。

## 4. 截图

```
GET /v1/frame?monitor=0&format=jpeg&quality=85&scale=1.0
Authorization: Bearer <token>
```

响应为裸图片字节，附带 `X-SB-Width` / `X-SB-Height` / `X-SB-Ts`。

`X-SB-Ts` 是**采集那一刻**的 Unix 毫秒时间戳。这是延迟测量的核心机制：Client 收到时用 `now - Ts` 即为端到端延时，无需在图像里烧录时间、也不需要 OCR。

## 5. 实时流（MJPEG first-light）

```
GET /v1/stream.mjpg?monitor=0&fps=30&quality=80&scale=1.0
Authorization: Bearer <token>
```

`Content-Type: multipart/x-mixed-replace; boundary=sbframe`，每个 part 的头部同样带 `X-SB-Ts` / `X-SB-Seq`。

选 MJPEG 而非 WebRTC 作为 M0 的理由：**一天内可跑通、可用 curl 观察、不需要信令**。它的带宽代价（约 H.264 的 3–5 倍）正是 M0 要测出来的数据——如果 Wi-Fi 5 下 1080p30 MJPEG 直接撑不住，那 WebRTC 就从「可选优化」升为「M1 必做」。

## 6. 错误码

见 `protocol.json` 的 `errorCodes`。所有错误响应体统一为：

```json
{"error":{"code":"PIN_MISMATCH","message":"PIN 不正确"}}
```

Client 必须按 `code` 做逻辑分支，`message` 仅用于展示。

## 7. 版本演进

- `protocol` 字段标识协议族，`v` 标识主版本。
- Host 在 announce 中声明 `v`；Client 只连自己支持的 `v`，并在 UI 上把不支持的主机置灰并提示升级。
- 新增字段一律向后兼容；删除/改语义必须升 `v`。
