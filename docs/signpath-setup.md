# SignPath Foundation 申请与配置（按顺序做）

> 前置：**仓库必须公开**。当前仍是 Private，需先在
> GitHub → Settings → Danger Zone → Change visibility → Make public。

## 1. 申请（在 signpath.org 网页做）

打开 https://signpath.org/ → **Apply**，按下面填：

| 字段 | 填什么 |
|---|---|
| Repository URL | `https://github.com/purecafe2020/screenbridge` |
| License | Apache-2.0（OSI 批准，符合资格） |
| Releases URL | `https://github.com/purecafe2020/screenbridge/releases` |
| Project description | 可贴 README 首屏那句：用手机/电脑给安卓电视截图，电视端零安装 |
| 用途声明 | 开源个人项目，非商业分发，不收集用户数据 |

申请理由可以写：

> ScreenBridge is an open-source tool that captures screenshots from Android TV
> devices over ADB on the local network. We need Authenticode signing so Windows
> users are not blocked by SmartScreen. The repository is public, Apache-2.0
> licensed, and releases are built by public GitHub Actions workflows from tags.

审核通常 1–2 周。等待期间继续用「更多信息 → 仍要运行」验证功能。

## 2. 审核通过后（在 SignPath 面板做）

1. **创建 Project**
2. 上传制品配置：`.signpath/artifact-configuration.xml`
   - 建议先上传一个真实构建产物样本，让 SignPath 自动生成配置再对照
3. 把 GitHub 仓库关联为 **Trusted Build System**
   - 安装 SignPath GitHub App 并授权该仓库
4. 创建 **signing policy**，例如 `release-signing`，指定你自己为 approver
5. 创建 **REST API access token**（submitter 权限）

## 3. 在 GitHub 仓库配置（Settings → Secrets and variables → Actions）

**Variables（4 个）**：

| 名称 | 值 |
|---|---|
| `SIGNPATH_ORGANIZATION_ID` | SignPath 面板里的 Organization ID |
| `SIGNPATH_PROJECT_SLUG` | 你建的 Project slug |
| `SIGNPATH_POLICY_SLUG` | `release-signing` |
| （无） | — |

**Secrets（1 个）**：

| 名称 | 值 |
|---|---|
| `SIGNPATH_API_TOKEN` | 第 5 步拿到的 token |

## 4. 发版流程

仓库里已备好 `.github/workflows/release-windows.yml`，它会自动：

1. JDK 21 + Flutter 环境
2. 构建 Java ADB 桥
3. `flutter build windows --release`
4. 把桥接层放到 exe 同级的 `bridge/` 目录（**发布包自包含**）
5. 打成 ZIP
6. 提交给 SignPath 签名，等待批准
7. 签好的 ZIP 上传到 Release

你只需要：

```powershell
git tag v0.5.0
git push origin v0.5.0
```

然后到 Actions 页看进度；如果 policy 要求审批，去 SignPath 面板点批准。

## 5. 两个仍需注意的点

- **Java 21 仍需用户本机安装**：ZIP 里带了桥接 jar，但没带 JRE（~200 MB）。
  要么在文档里写明要求 JDK 21，要么后续把精简 JRE 一起打进包里（更好，但包会变大）。
- **签名不等于立刻没警告**：SmartScreen 还看信誉。SignPath Foundation 的证书签在
  Foundation 名下，它已有大量开源软件信誉，通常比新公司证书更快生效，但时长不由我们控制。
