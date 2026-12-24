import 'dart:io';

import 'app_data.dart';

/// 地区平台自有账号登录（通用框架，2026-12-22；
/// 2026-12-24 登录入口审计后保留）：
/// 官方页登录、登录态只留本机 WebView 会话、App 不读取/
/// 不导出 Cookie、游客解析优先、被登录墙拦下才借登录态
/// 在页面内重试（App 内 WebView 解析与登录页共用同一
/// 会话，页面自己携带登录态）。付费/会员/DRM/地区限制
/// 不因登录而绕过，拿不到如实报错。
///
/// 保留判定（逐平台核登录方式，2026-12-24）：11 个平台
/// 都有非 Google 的自有登录路径——ABEMA 邮箱/ID 账号
/// 切换、CHZZK Naver 账号、SOOP 自有 ID、meWATCH
/// meconnect 邮箱、Viu 邮箱/手机号、iQIYI 国际版邮箱/
/// 手机号、WeTV 邮箱/手机号、TrueID 手机号/邮箱、LiTV
/// 邮箱/手机号、TVer ID 邮箱验证码/密码、Niconico 邮箱/
/// 手机号。部分平台同时提供 Google 按钮，但 Google 会
/// 拦截 App 内 WebView 登录（YouTube 实测，Firefox UA
/// 无效），故入口保留、文案明确请用平台自有账号、不要
/// 点 Google 登录。各平台登录均未真机逐项验收。
///
/// 这里只存每平台一个布尔标记（用户确认登录完成），
/// 不存账号、密码或任何 Cookie。

/// Google 登录不可用提示（平台登录与取 Cookie 共用）：
/// Google 判定嵌入式 WebView 不安全并拦截登录，换 UA
/// 无效；平台自有账号（邮箱/手机号/ID）不受此限。
const googleLoginWarning =
    '不要用 Google 登录（App 内会被 Google 拦截），请用平台自己的账号（邮箱/手机号/ID）登录。';

class PlatformLoginSpec {
  const PlatformLoginSpec({
    required this.id,
    required this.displayName,
    required this.loginUrl,
    required this.note,
  });

  /// 与 WebSharePlatform.id 对齐（解析侧按 id 查规格）。
  final String id;

  /// 显示名（l10n key）。
  final String displayName;

  /// 官方入口（首页，用户在站内点登录；不猜深层登录
  /// 路径，避免平台改版后放假入口）。
  final String loginUrl;

  /// 登录能解决什么（一句，如实标注边界）。
  final String note;
}

/// 支持自有账号登录的地区平台（按实际需要：有免费账号
/// 体系、登录后免费内容更完整或游客常被登录墙拦的；
/// 判定依据见文件头，均为非 Google 自有登录路径）。
/// TVer 免费免登录为主，登录入口保留给站内收藏类需求；
/// 纯公共台/新闻直播不设登录，避免假入口。
const platformLoginSpecs = <PlatformLoginSpec>[
  PlatformLoginSpec(
    id: 'abema',
    displayName: 'ABEMA',
    loginUrl: 'https://abema.tv/',
    note: '用 ABEMA 邮箱/ID 账号登录（账号切换）；免费直播/点播，Premium 内容不因登录绕过',
  ),
  PlatformLoginSpec(
    id: 'chzzk',
    displayName: 'CHZZK',
    loginUrl: 'https://chzzk.naver.com/',
    note: '用 Naver 账号密码登录；成人/付费内容不绕',
  ),
  PlatformLoginSpec(
    id: 'soop',
    displayName: 'SOOP',
    loginUrl: 'https://www.sooplive.co.kr/',
    note: '用 SOOP 自有 ID/密码登录；直播/VOD，付费内容不绕',
  ),
  PlatformLoginSpec(
    id: 'mewatch',
    displayName: 'meWATCH',
    loginUrl: 'https://www.mewatch.sg/',
    note: '用 meconnect 邮箱账号登录；免费台回看，Prime 内容不因登录绕过',
  ),
  PlatformLoginSpec(
    id: 'viu',
    displayName: 'Viu',
    loginUrl: 'https://www.viu.com/',
    note: '用 Viu 邮箱/手机号账号登录；免费集，Premium 内容不因登录绕过',
  ),
  PlatformLoginSpec(
    id: 'iqiyi-intl',
    displayName: 'iQIYI 国际版',
    loginUrl: 'https://www.iq.com/',
    note: '用 iQIYI 邮箱/手机号账号登录；免费集，VIP 内容不因登录绕过',
  ),
  PlatformLoginSpec(
    id: 'wetv',
    displayName: 'WeTV',
    loginUrl: 'https://wetv.vip/',
    note: '用 WeTV 邮箱/手机号账号登录；免费集，VIP 内容不因登录绕过',
  ),
  PlatformLoginSpec(
    id: 'trueid',
    displayName: 'TrueID',
    loginUrl: 'https://trueid.net/',
    note: '用 TrueID 手机号/邮箱账号登录；免费公开内容，Plus 内容不因登录绕过',
  ),
  PlatformLoginSpec(
    id: 'litv',
    displayName: 'LiTV',
    loginUrl: 'https://www.litv.tv/',
    note: '用 LiTV 邮箱/手机号账号登录；免费 VOD/频道，付费频道不因登录绕过',
  ),
  PlatformLoginSpec(
    id: 'tver',
    displayName: 'TVer',
    loginUrl: 'https://tver.jp/',
    note: '用 TVer ID（邮箱验证码/密码）登录；免费点播免登录为主，登录供站内收藏',
  ),
  PlatformLoginSpec(
    id: 'niconico',
    displayName: 'Niconico',
    loginUrl: 'https://www.nicovideo.jp/',
    note: '用 Niconico 邮箱/手机号账号登录；直播/点播，付费频道不绕',
  ),
];

/// 按平台 id 查登录规格（纯函数），不支持返回 null。
PlatformLoginSpec? platformLoginSpecFor(String id) {
  for (final s in platformLoginSpecs) {
    if (s.id == id) return s;
  }
  return null;
}

/// 解析失败需登录时的引导文案（纯函数）：已登录与未登录
/// 给不同下一步，不让用户重复登录碰运气。
String platformLoginHint(String displayName, {required bool loggedIn}) {
  if (loggedIn) {
    return '你已登录$displayName仍拿不到播放地址，可能是付费/会员、DRM 或地区限制（不绕过）。'
        '请先在官方页面确认这个内容用你的账号能播，再贴链接重试。';
  }
  return '可以点地址栏地球图标，在地区预设里点$displayName右侧的登录图标，'
      '用自己的账号在官方页面登录一次后重试解析（登录态只留本机）。';
}

/// 每平台登录标记的本机存储（只存布尔，不存凭据）。
class PlatformLoginState {
  PlatformLoginState._();

  static const fileName = '.sb_platform_login';

  static Map<String, bool>? _cached;

  static Future<Map<String, bool>> all() async {
    final cached = _cached;
    if (cached != null) return cached;
    var map = <String, bool>{};
    try {
      final dir = await AppData.documents();
      final f = File('${dir.path}${Platform.pathSeparator}$fileName');
      if (f.existsSync()) map = parsePlatformLoginFlags(f.readAsStringSync());
    } catch (_) {
      map = {};
    }
    _cached = map;
    return map;
  }

  static Future<bool> isLoggedIn(String id) async =>
      (await all())[id] ?? false;

  static Future<void> setLoggedIn(String id, bool value) async {
    final map = Map<String, bool>.of(await all());
    map[id] = value;
    _cached = map;
    try {
      final dir = await AppData.documents();
      await File('${dir.path}${Platform.pathSeparator}$fileName')
          .writeAsString(encodePlatformLoginFlags(map), flush: true);
    } catch (_) {
      // 落盘失败只影响重启后记忆，本次进程内标记仍生效。
    }
  }

  /// 单测注入：清掉进程内缓存。
  static void debugResetCache() => _cached = null;
}

/// flag 文件解析（纯函数）：每行 `id=1`，其余一律未登录，
/// 宁可不借登录态，不可误判已登录。
Map<String, bool> parsePlatformLoginFlags(String? content) {
  final out = <String, bool>{};
  if (content == null) return out;
  for (final line in content.split('\n')) {
    final eq = line.indexOf('=');
    if (eq <= 0) continue;
    final id = line.substring(0, eq).trim();
    if (id.isEmpty) continue;
    out[id] = line.substring(eq + 1).trim() == '1';
  }
  return out;
}

/// flag 文件编码（纯函数）：只写已登录平台，顺序稳定。
String encodePlatformLoginFlags(Map<String, bool> map) {
  final ids = map.entries.where((e) => e.value).map((e) => e.key).toList()
    ..sort();
  return ids.map((id) => '$id=1').join('\n');
}
