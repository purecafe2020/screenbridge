# Windows 代码签名：怎么拿到证书

> 先纠正一个旧说法：我之前的 `sign.ps1` 假设证书是 `.pfx` 文件。
> **这条路已经过时了**——见下面的规则变化。

## 一、2023 年后的规则变化（很重要）

CA/Browser Forum《代码签名基线要求》规定：

- **2023-06-01 起**：所有公开信任的代码签名证书（OV **和** EV），私钥必须在合规硬件密码模块
  （FIPS 140-2 Level 2+，USB Token 或云 HSM）中生成、存储和使用。
  → **CA 不再以 `.pfx` 文件形式交付私钥**。
- **2026-03-01 起**：证书最长有效期压到 **460 天**，不能再一次买 2–3 年。

所以：

- 自己 `New-SelfSignedCertificate` 导出的 `.pfx` 是**自签名**，SmartScreen 不认，只证明"文件没被改"，不消除警告。
- 买 commercial 证书也**不会收到 pfx**，会收到硬件令牌或云签名服务。

## 二、推荐路线（唯一）：SignPath Foundation 免费签名

适合你的原因：

- 项目是 **Apache-2.0**（OSI 批准的开源许可证）、公开仓库、持续维护 → 符合资格
- **免费**
- **不需要个人身份认证**，也不需要公司营业执照
- 证书由 SignPath Foundation 签发，私钥在他们的 HSM 上，**你不用碰硬件令牌**
- 证书链接到你的仓库，用户能验证"这个 exe 确实由该仓库构建"
- GitHub Actions 原生集成

官方说明：https://signpath.org/ （Free Code Signing for Open Source software）

### 前提：仓库必须公开

SignPath 要验证"二进制确实由公开仓库构建"。你的仓库目前是 Private，
**需要先改成 Public**（仓库 Settings → General → Danger Zone → Change visibility）。

这一步你定：如果暂时不想公开，就只能用下面的商业方案。

### 申请步骤

1. 打开 https://signpath.org/ → **Apply**
2. 填写：
   - 仓库地址：`https://github.com/purecafe2020/screenbridge`
   - 许可证：Apache-2.0
   - Releases 地址：`https://github.com/purecafe2020/screenbridge/releases`
3. 等待审核（社区反馈通常 1–2 周）
4. 通过后，在 SignPath 面板创建 Project，上传制品配置：
   `.signpath/artifact-configuration.xml`（仓库里已备好骨架）
5. 在 SignPath 里把 GitHub 仓库关联为 **Trusted Build System**（需安装 SignPath GitHub App）
6. 创建 signing policy（例如 `release-signing`），指定审批人
7. 在 GitHub → Settings → Secrets and variables → Actions 里加：
   - Variables：`SIGNPATH_ORGANIZATION_ID`、`SIGNPATH_PROJECT_SLUG`、`SIGNPATH_POLICY_SLUG`
   - Secret：`SIGNPATH_API_TOKEN`
8. 打 `v*` tag 触发 release workflow；若策略要求，在 SignPath 面板批准签名请求

### 制品配置

仓库里的 `.signpath/artifact-configuration.xml` 用了 `zip-file` 根节点——
GitHub Actions 上传的 artifact 默认就是 ZIP，SignPath 文档要求这种形态。

建议：**先上传一个真实构建产物样本**让 SignPath 自动分析并生成配置，
再和仓库里的骨架对照调整。官方建议这么做，比手写更可靠：
https://docs.signpath.io/artifact-configuration

## 三、如果不想公开仓库：商业证书

| 类型 | 价格（第三方渠道汇总，以 CA 实际报价为准） | 说明 |
|---|---|---|
| OV | 约 ¥1,800–3,500/年 | 消除"未知发布者"；SmartScreen 信誉仍需累积 |
| EV | 约 ¥3,500–6,500/年 + 令牌 ¥300–800 | 口碑最好，能更快去掉警告；通常要求企业主体 |
| IV（个人） | 比 OV 便宜 | 个人可办，但和 OV 一样要累积信誉 |

渠道：DigiCert、Sectigo、GlobalSign 官方或授权代理商。
核验要营业执照、组织法定名称、电话回拨、D-U-N-S；EV 还可能要律师函/视频见证。
拿到的是硬件令牌或云签名服务，不是 pfx。

## 四、不推荐的路线

| 路线 | 为什么不推荐 |
|---|---|
| 自签名证书 | SmartScreen 不认，警告不会消失 |
| Azure Artifact Signing（原 Trusted Signing） | 约 $9.99/月很划算，但**个人申请目前限美国/加拿大**，国内用不了 |
| 关闭 SmartScreen/Defender | 把真正的防护也关了，绝对不要 |

## 五、关于"签名后还弹不弹警告"

SmartScreen 看两件事：**有没有签名**，以及**签名者/文件有没有信誉**。
签名只是让信誉"有地方挂"，新证书仍可能弹几天到几周。

SignPath Foundation 的证书签在 Foundation 名下，它本身已有大量开源软件信誉，
通常比新买的公司证书更快消除警告——但这属于微软的信誉机制，我们无法保证时长。

## 六、我的建议

1. 把仓库转 Public
2. 申请 SignPath Foundation（免费、无需身份、无需令牌）
3. 等审核期间继续用「更多信息 → 仍要运行」验证功能
4. 审核通过后我把 GitHub Actions 签名 workflow 接上，以后打 tag 自动出签名包

只有当你**坚持不公开仓库**时，才考虑花钱买 OV 证书。
