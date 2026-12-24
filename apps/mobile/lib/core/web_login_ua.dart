/// Android 可见登录页的 User-Agent 选择（2026-12-23 全平台
/// 登录审计；2026-12-24 入口审计后修订）。
///
/// 背景：Google 登录会把嵌入式 WebView 判定为「此浏览器或
/// 应用可能不安全」拒绝登录，桌面 Chrome UA 与桌面 Firefox
/// UA 在 Android WebView 里实测（2026-12-23/24，YouTube）
/// 均被拦。故 YouTube/Google 登录入口已撤除；保留的平台
/// 登录（11 个地区平台、X/Instagram 取 Cookie）都有非
/// Google 的自有账号路径，文案明确请用平台账号、不要点
/// Google 登录按钮。
///
/// Firefox UA 保留给这些保留入口：Facebook/Naver/Kakao/
/// LINE 等非 Google 第三方 OAuth 弹窗与各平台登录页沿用
/// 已有页面形态，不因撤 Google 入口顺手改动未真机验收的
/// 登录形态。只换可见登录页；隐藏解析桥仍用各平台桌面/
/// 移动 Chrome UA（页面提取形态已实测，Cookie 会话与 UA
/// 无关、共用同一 WebView 会话），Windows 登录页仍用桌面
/// Chrome UA。
const androidWebLoginUa = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) '
    'Gecko/20100101 Firefox/140.0';

/// 国内平台（抖音/Bilibili/微博/小红书）取 Cookie 登录页的
/// 移动 Chrome UA：这些平台没有 Google OAuth，登录以短信/
/// 扫码为主，移动版页面在手机上更好操作，保持原有形态
/// 不动，避免为修海外 OAuth 把国内登录改坏。
const cookieLoginMobileUa =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
    'Chrome/120 Mobile Safari/537.36';
