/// 应用版本号。单一来源是 git tag：CI 发版时自动把 tag 写入这里和
/// pubspec.yaml（见 .github/workflows/release.yml 的 Stamp version 步骤）。
/// 本地保留的是上次发版的值，本地调试构建不受影响，不要再多处手改。
const String appVersion = '0.14.1';
