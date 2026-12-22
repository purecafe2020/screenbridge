/// 地区预设（热门国家清单第1-3批，2026-12-22）：
/// 拼小众变现——港台新闻直播群、日韩平台、新马泰现成解析、
/// 公共台入口与付费电视抓屏指南。
///
/// 只放官方公开入口：新闻台官方 YouTube 频道直播页、
/// 平台官网。点选后填入地址栏走既有解析链（YouTube
/// 专用解析 / 平台分享页解析 / 自建解析服务），不新增
/// 抓取逻辑。需对应地区网络时如实标注；DRM/付费墙
/// 平台不进预设。频道 handle 与直播状态经 2026-12-22 逐个实测
/// （TVBS/東森/中天 24h 直播中，TVB/RTHK 事件直播）才收录，未核实的（Now 新闻/HK01 等）不放假入口。
class RegionalPreset {
  const RegionalPreset({
    required this.region,
    required this.name,
    required this.url,
    required this.note,
    this.needsRegionNetwork = false,
    this.captureGuide = false,
    this.homepageGuide = false,
    this.loginPlatformId,
  });

  /// 地区分组名（香港/台湾/日本/韩国/新加坡/马来西亚/泰国）。
  final String region;

  /// 显示名。
  final String name;

  /// 官方公开入口地址（填入地址栏解析）。
  final String url;

  /// 一句说明（直播/点播/需什么）。
  final String note;

  /// 是否需要对应地区网络（用户自备，不绕地区限制）。
  final bool needsRegionNetwork;

  /// 抓屏指南入口（第3批）：官方流限地区/无解析路线，
  /// 点选不解析，改弹零安装抓大屏说明（自己账号在电视/
  /// 盒子合法播放后抓屏；DRM/HDCP 黑屏不绕）。
  final bool captureGuide;

  /// 平台首页类入口：点选不把首页送去解析（必然失败），
  /// 改弹引导——去官网挑节目、复制站内链接贴回解析。
  /// 只有新闻直播类点选直解析。
  final bool homepageGuide;

  /// 可登录自己账号的平台 id（platform_login.dart 规格），
  /// 面板右侧出登录入口；null 不出（新闻直播/公共台等
  /// 无需登录，不放假入口）。
  final String? loginPlatformId;
}

const regionalPresets = <RegionalPreset>[
  // —— 香港：新闻 YouTube 直播群 ——
  RegionalPreset(
    region: '香港',
    name: '無綫新聞 TVB News 直播',
    url: 'https://www.youtube.com/@tvbnewsofficial/live',
    note: '事件/记者会直播，非 24 小时；未直播时会提示并给直播列表',
  ),
  RegionalPreset(
    region: '香港',
    name: '香港電台 RTHK 直播',
    url: 'https://www.youtube.com/@RTHK/live',
    note: '事件/节目直播，非 24 小时；未直播时会提示并给直播列表',
  ),
  RegionalPreset(
    region: '香港',
    name: 'Viu 免费内容',
    url: 'https://www.viu.com/',
    note: '韩/亚洲剧免费集；在站内复制节目链接贴回解析，Premium 用自己账号',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'viu',
  ),
  // 第3批抓屏线：官方流限港、无解析路线。
  RegionalPreset(
    region: '香港',
    name: 'ViuTV 抓屏指南',
    url: 'https://viu.tv/',
    note: '免费电视限香港；自己电视/盒子播放后零安装抓大屏',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
  RegionalPreset(
    region: '香港',
    name: 'HOY TV 抓屏指南',
    url: 'https://hoy.tv/',
    note: '免费电视限香港；自己电视/盒子播放后零安装抓大屏',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
  RegionalPreset(
    region: '香港',
    name: 'RTHK 官网抓屏指南',
    url: 'https://www.rthk.hk/',
    note: '官网部分限港；优先用上方 YouTube 直播，官网内容抓大屏',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
  // —— 台湾：新闻台 YouTube 直播群 ——
  RegionalPreset(
    region: '台湾',
    name: 'TVBS 新聞直播',
    url: 'https://www.youtube.com/@TVBSNEWS01/live',
    note: '官方频道 24 小时新闻直播',
  ),
  RegionalPreset(
    region: '台湾',
    name: '中天新聞直播',
    url: 'https://www.youtube.com/@%E4%B8%AD%E5%A4%A9%E6%96%B0%E8%81%9Ectinews/live',
    note: '官方频道 24 小时新闻直播',
  ),
  RegionalPreset(
    region: '台湾',
    name: '東森新聞直播',
    url: 'https://www.youtube.com/@newsebc/live',
    note: '官方频道 24 小时新闻直播',
  ),
  RegionalPreset(
    region: '台湾',
    name: 'LiTV 免费内容',
    url: 'https://www.litv.tv/',
    note: '免费 VOD/频道；在站内复制链接贴回解析，付费频道用自己账号',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'litv',
  ),
  // 第3批公共台/免费频道：指南+抓屏，不承诺解析。
  RegionalPreset(
    region: '台湾',
    name: '四季线上 4gTV 指南',
    url: 'https://www.4gtv.tv/',
    note: '免费频道免注册；公开页未实测，先指南+抓大屏',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
  RegionalPreset(
    region: '台湾',
    name: '公视+ PTS+ 指南',
    url: 'https://www.ptsplus.tv/',
    note: '免费注册观看；自己账号播放后抓大屏',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
  // —— 日本 ——
  RegionalPreset(
    region: '日本',
    name: 'TVer',
    url: 'https://tver.jp/',
    note: '民放见逃し免费点播；在站内复制节目链接贴回解析',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'tver',
  ),
  RegionalPreset(
    region: '日本',
    name: 'ABEMA',
    url: 'https://abema.tv/',
    note: '免费直播/点播；Premium 用自己账号，PPV 不碰',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'abema',
  ),
  RegionalPreset(
    region: '日本',
    name: 'ニコニコ生放送',
    url: 'https://live.nicovideo.jp/',
    note: '直播/点播；在站内复制链接贴回解析，部分内容限日本',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'niconico',
  ),
  // —— 韩国 ——
  RegionalPreset(
    region: '韩国',
    name: 'CHZZK',
    url: 'https://chzzk.naver.com/',
    note: 'Naver 直播；在站内复制直播间链接贴回解析，部分内容限韩国',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'chzzk',
  ),
  RegionalPreset(
    region: '韩国',
    name: 'SOOP',
    url: 'https://www.sooplive.co.kr/',
    note: '直播+VOD；在站内复制链接贴回解析，部分内容限韩国',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'soop',
  ),
  // —— 新加坡（第2批解析 + 第3批公共直播）——
  RegionalPreset(
    region: '新加坡',
    name: 'meWATCH',
    url: 'https://www.mewatch.sg/',
    note: '四语免费台直播/回看；在站内复制链接贴回解析，Prime 用自己账号',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'mewatch',
  ),
  RegionalPreset(
    region: '新加坡',
    name: 'CNA 公开直播指南',
    url: 'https://www.channelnewsasia.com/',
    note: '新闻公开直播；官网观看或复制官方直播链接贴回解析',
    homepageGuide: true,
  ),
  RegionalPreset(
    region: '新加坡',
    name: 'iQIYI 国际版免费集',
    url: 'https://www.iq.com/',
    note: '免费集解析；VIP 用自己账号官方观看，部分内容限地区',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'iqiyi-intl',
  ),
  RegionalPreset(
    region: '新加坡',
    name: 'Viu 免费集',
    url: 'https://www.viu.com/',
    note: '免费集解析；Premium 用自己账号',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'viu',
  ),
  RegionalPreset(
    region: '新加坡',
    name: 'WeTV 免费集',
    url: 'https://wetv.vip/',
    note: '免费集解析；VIP 用自己账号，部分内容限地区',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'wetv',
  ),
  // —— 马来西亚 ——
  RegionalPreset(
    region: '马来西亚',
    name: 'RTM Klik 指南',
    url: 'https://rtmklik.rtm.gov.my/',
    note: '公共台免费直播限马来西亚；公开流待实测，先指南+抓大屏',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
  RegionalPreset(
    region: '马来西亚',
    name: 'Tonton 指南',
    url: 'https://www.tonton.com.my/',
    note: 'TV3 等免费直播限马来西亚；待实测，先指南+抓大屏',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
  RegionalPreset(
    region: '马来西亚',
    name: 'iQIYI 国际版免费集',
    url: 'https://www.iq.com/',
    note: '免费集解析；VIP 用自己账号，部分内容限地区',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'iqiyi-intl',
  ),
  RegionalPreset(
    region: '马来西亚',
    name: 'Viu 免费集',
    url: 'https://www.viu.com/',
    note: '免费集解析；Premium 用自己账号',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'viu',
  ),
  // —— 泰国 ——
  RegionalPreset(
    region: '泰国',
    name: 'WeTV 泰国免费集',
    url: 'https://wetv.vip/',
    note: '泰/华语剧免费集；在站内复制链接贴回解析，VIP 用自己账号，部分内容限地区',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'wetv',
  ),
  RegionalPreset(
    region: '泰国',
    name: 'TrueID 免费内容',
    url: 'https://trueid.net/',
    note: '免费公开内容待泰国实测；复制链接贴回解析，Plus 用自己账号',
    needsRegionNetwork: true,
    homepageGuide: true,
    loginPlatformId: 'trueid',
  ),
  RegionalPreset(
    region: '泰国',
    name: 'VIPA（Thai PBS）指南',
    url: 'https://vipa.me/',
    note: '公共台免费直播/点播；官网观看，官方 YouTube 链接可贴回解析',
    needsRegionNetwork: true,
    captureGuide: true,
  ),
];

/// 按地区分组（保持清单顺序，纯函数可单测）。
Map<String, List<RegionalPreset>> regionalPresetsByRegion() {
  final out = <String, List<RegionalPreset>>{};
  for (final p in regionalPresets) {
    out.putIfAbsent(p.region, () => []).add(p);
  }
  return out;
}
