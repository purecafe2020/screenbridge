# 分发渠道现状与接入说明

## 已有：GitHub Releases（主渠道）

- 打 `v*` tag 后，CI（.github/workflows/release.yml）并行构建
  Windows（windows-latest）与 Android（ubuntu-latest），产物附到同一个 Release。
- 版本号单一来源 = git tag，CI 自动写入 pubspec.yaml 与 version.dart。
- 每个平台随包发布 `SHA256SUMS-<platform>.txt`；App 内更新器下载后
  先验 SHA-256 再安装，不一致直接拒装（旧 Release 无此文件时跳过）。

## Obtainium（安卓，零成本先上）

用户在 Obtainium 里添加本仓库地址即可订阅更新、自动拉 APK：
`https://github.com/purecafe2020/screenbridge`
无需任何仓库侧改动，建议把这一句写进 README 的下载小节。

## winget（Windows）

清单模板在 `dist/winget/`，提交步骤见该目录 README。
注意 exe 文件名以实际构建产物为准（Flutter Windows 产物名随项目名）。

## F-Droid / IzzyOnDroid（安卓）

- F-Droid 主仓库要求全部依赖可从源码构建；本项目依赖 media_kit 的
  预编译 libmpv，主仓库过审希望不大，不建议投入。
- IzzyOnDroid（通过其仓库接入 F-Droid 客户端）接受 GitHub Release APK，
  门槛低得多，是更现实的选择：到 IzzyOnDroid 仓库提 issue 申请收录即可，
  前提是 Release APK 保持现在的签名连续性。

## 国内镜像（可选）

GitHub 在国内访问不稳是已知问题。可选方案：发版后把同一批产物
（连同 SHA256SUMS）同步一份到 Gitee Release 或网盘直链，并在 README
给出镜像入口。同步动作建议手动/半自动，不要进 CI 主流程（凭据与
稳定性成本高于收益），更新器仍只认 GitHub（校验靠 SHA256SUMS 兜底，
镜像包与官方包字节一致即可互换）。
