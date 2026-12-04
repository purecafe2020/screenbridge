# 发布新版本（自动更新依赖这一步）

App 启动时会请求 `https://api.github.com/repos/purecafe2020/screenbridge/releases/latest`，
取最新 Release 里**第一个 `.apk` 附件**的下载地址。没有 Release 或没有 APK 时，App 什么都不提示。

所以自动更新能不能用，取决于有没有按下面流程发版。

## 步骤

1. **改版本号**（两处必须一致）
   - `apps/mobile/pubspec.yaml` 的 `version:`
   - `apps/mobile/lib/core/version.dart` 的 `appVersion`
   - 例如都改成 `0.4.0`

2. **打包**
   ```bash
   cd apps/mobile
   flutter build apk --release
   ```
   产物：`build/app/outputs/flutter-apk/app-release.apk`

3. **提交并打 tag**
   ```bash
   git add -A
   git commit -m "release: v0.4.0"
   git tag v0.4.0
   git push origin main
   git push origin v0.4.0
   ```

4. **在 GitHub 上创建 Release**
   - 打开 `https://github.com/purecafe2020/screenbridge/releases/new`
   - Tag 选刚才的 `v0.4.0`
   - Title 写 `v0.4.0`
   - 说明里写本版改了什么（这段会显示在 App 的更新弹窗里）
   - **把 `app-release.apk` 拖进附件区**
   - 点 Publish release

5. **验证**
   - 旧版本 App 重新打开，等几秒应弹出「发现新版本 v0.4.0」
   - 点下载 → 下载完会交给系统安装器

## 版本号规则

用 `v主.次.修`，例如 `v0.4.0`。App 按数字比较，只有比当前版本大才提示。

## 两个坑

- **只发布源码压缩包不算**——必须有 `.apk` 附件，否则 App 不会提示更新
- **国内网络**下 `github.com/.../releases/download/...` 可能很慢或打不开。
  如果发现下载失败，考虑把 APK 传到国内可直连的图床/对象存储，
  然后在 Release 说明里给出备用地址（当前版本还不支持自动切换备用源）
