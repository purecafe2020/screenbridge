/// Android 可见登录页的 User-Agent 选择（2026-12-23 全平台
/// 登录审计）。
///
/// 背景：Google 登录会把嵌入式 WebView 判定为「此浏览器或
/// 应用可能不安全」拒绝登录，桌面 Chrome UA 在 Android
/// WebView 里实测（2026-12-23 手机截图，YouTube）同样被拦，
/// Google 识别的不只是 UA 字符串。桌面 Firefox UA 是同类
/// App（Grayjay 等）绕过该拦截的已知做法。
///
/// 适用范围：所有可能出现 Google / Facebook / Apple 等
/// 第三方 OAuth 的 Android 可见登录页——YouTube、11 个地区
/// 平台（meWATCH/Viu/iQIYI/WeTV/TrueID 等普遍提供 Google
/// 登录，CHZZK/SOOP/Niconico 有 Naver/Kakao/LINE 等 OAuth
/// 弹窗）、取 Cookie 目标里的 X / Instagram。只换可见登录
/// 页；隐藏解析桥仍用各平台桌面/移动 Chrome UA（页面提取
/// 形态已实测，Cookie 会话与 UA 无关、共用同一 WebView
/// 会话），Windows 登录页仍用桌面 Chrome UA（WebView2
/// 不是 Google 拦截的嵌入式形态）。
const androidWebLoginUa = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) '
    'Gecko/20100101 Firefox/140.0';

/// 国内平台（抖音/Bilibili/微博/小红书）取 Cookie 登录页的
/// 移动 Chrome UA：这些平台没有 Google OAuth，登录以短信/
/// 扫码为主，移动版页面在手机上更好操作，保持原有形态
/// 不动，避免为修海外 OAuth 把国内登录改坏。
const cookieLoginMobileUa =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
    'Chrome/120 Mobile Safari/537.36';
