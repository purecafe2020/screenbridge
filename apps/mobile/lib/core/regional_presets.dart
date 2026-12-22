/// 地区预设（热门国家清单第一批，2026-12-22）：
/// 拼小众变现——港台新闻 YouTube 直播群 + 日韩平台入口。
///
/// 只放官方公开入口：新闻台官方 YouTube 频道直播页、
/// 平台官网。点选后填入地址栏走既有解析链（YouTube
/// 专用解析 / 平台分享页解析 / 自建解析服务），不新增
/// 抓取逻辑。需对应地区网络时如实标注；DRM/付费墙
/// 平台不进预设。频道 handle 经 2026-12-22 实测可达
/// 才收录，未核实的（Now 新闻/HK01 等）不放假入口。
class RegionalPreset {
  const RegionalPreset({
    required this.region,
    required this.name,
    required this.url,
    required this.note,
    this.needsRegionNetwork = false,
  });

  /// 地区分组名（香港/台湾/日本/韩国）。
  final String region;

  /// 显示名。
  final String name;

  /// 官方公开入口地址（填入地址栏解析）。
  final String url;

  /// 一句说明（直播/点播/需什么）。
  final String note;

  /// 是否需要对应地区网络（用户自备，不绕地区限制）。
  final bool needsRegionNetwork;
}

const regionalPresets = <RegionalPreset>[
  // —— 香港：新闻 YouTube 直播群 ——
  RegionalPreset(
    region: '香港',
    name: '無綫新聞 TVB News 直播',
    url: 'https://www.youtube.com/@tvbnewsofficial/live',
    note: '官方频道 24 小时新闻直播',
  ),
  RegionalPreset(
    region: '香港',
    name: '香港電台 RTHK 直播',
    url: 'https://www.youtube.com/@RTHK/live',
    note: '官方频道直播',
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
    url: 'https://www.youtube.com/@cti52/live',
    note: '官方频道 24 小时新闻直播',
  ),
  RegionalPreset(
    region: '台湾',
    name: '東森新聞直播',
    url: 'https://www.youtube.com/@newsebc/live',
    note: '官方频道 24 小时新闻直播',
  ),
  // —— 日本 ——
  RegionalPreset(
    region: '日本',
    name: 'TVer',
    url: 'https://tver.jp/',
    note: '民放见逃し免费点播；在站内复制节目链接贴回解析',
    needsRegionNetwork: true,
  ),
  RegionalPreset(
    region: '日本',
    name: 'ABEMA',
    url: 'https://abema.tv/',
    note: '免费直播/点播；Premium 用自己账号，PPV 不碰',
    needsRegionNetwork: true,
  ),
  RegionalPreset(
    region: '日本',
    name: 'ニコニコ生放送',
    url: 'https://live.nicovideo.jp/',
    note: '直播/点播；在站内复制链接贴回解析',
  ),
  // —— 韩国 ——
  RegionalPreset(
    region: '韩国',
    name: 'CHZZK',
    url: 'https://chzzk.naver.com/',
    note: 'Naver 直播；在站内复制直播间链接贴回解析',
  ),
  RegionalPreset(
    region: '韩国',
    name: 'SOOP',
    url: 'https://www.sooplive.co.kr/',
    note: '直播+VOD；在站内复制链接贴回解析',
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
