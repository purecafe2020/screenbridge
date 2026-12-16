/// 推流地址获取辅助（纯数据 + 纯函数，可单测）。
///
/// 用户最常卡在「我自己的推流地址在哪」：各平台开播后台入口
/// 不同，给出的形态也不同（服务器+推流码分开、拼好的完整
/// 地址、只有密钥服务器固定等）。这里给每个常用平台一份获取
/// 步骤 + 地址长相示例，并提供粘贴检测：整段复制回来自动
/// 拆成服务器地址与推流码两栏。
///
/// 合规：只引导用户去自己账号的开播后台取自己的推流地址，
/// 不内置任何平台账号、不提供他人推流码；推流码等同密码，
/// 界面只脱敏展示。
library;

/// 一个平台的推流地址指南。文案中文原文作 key，UI 层过 S.tr。
class RtmpPushGuideEntry {
  const RtmpPushGuideEntry({
    required this.id,
    required this.name,
    required this.example,
    required this.steps,
    this.note,
  });

  /// 平台 id：bilibili / douyin / kuaishou / youtube / twitch / wechat
  final String id;

  /// 平台名（中文原文 key）。
  final String name;

  /// 推流服务器地址长相示例（示意，非真实地址）。
  final String example;

  /// 获取步骤（中文原文 key，逐条编号展示）。
  final List<String> steps;

  /// 额外提醒（中文原文 key），可空。
  final String? note;
}

const rtmpPushGuideEntries = <RtmpPushGuideEntry>[
  RtmpPushGuideEntry(
    id: 'bilibili',
    name: '哔哩哔哩推流',
    example: 'rtmp://live-push.bilivideo.com/live-bvc/',
    steps: [
      '电脑浏览器打开哔哩哔哩直播中心，进入「我的直播间」',
      '点「开播设置」，开播方式选「第三方推流」',
      '页面会给出服务器地址和串流密钥（推流码），分别复制到这里两栏',
      '也可以把拼好的完整地址整段粘贴检测，会自动拆开',
    ],
    note: '串流密钥每次开播可能刷新，推流失败先回后台重新复制；需要先开通直播权限。',
  ),
  RtmpPushGuideEntry(
    id: 'douyin',
    name: '抖音推流',
    example: 'rtmp://…（以开播后台显示为准）',
    steps: [
      '电脑浏览器打开抖音创作者服务中心，登录自己的账号',
      '进入「开播设置」，查看是否有第三方推流/网页开播入口',
      '有入口时页面会给出推流服务器地址和推流码，分别复制到这里两栏',
    ],
    note: '抖音默认用直播伴侣开播，第三方推流需要账号开通相应权限；后台没有入口就是还没开通，本工具无法代开。',
  ),
  RtmpPushGuideEntry(
    id: 'kuaishou',
    name: '快手推流',
    example: 'rtmp://…（以开播后台显示为准）',
    steps: [
      '电脑浏览器打开快手创作者中心，登录自己的账号',
      '进入直播开播设置，查看第三方推流入口',
      '页面会给出推流服务器地址和推流码，分别复制到这里两栏',
    ],
    note: '没有第三方推流入口时只能用快手直播伴侣开播；权限以平台后台为准。',
  ),
  RtmpPushGuideEntry(
    id: 'youtube',
    name: 'YouTube 推流',
    example: 'rtmp://a.rtmp.youtube.com/live2',
    steps: [
      '电脑浏览器打开 YouTube Studio，点右上角「创建」→「直播」',
      '在直播控制面板的「直播设置」里找到流网址和流密钥',
      '流网址填服务器栏，流密钥填推流码栏',
    ],
    note: '流密钥不要公开，泄露后在同一页面重置；频道需要先开通直播功能。',
  ),
  RtmpPushGuideEntry(
    id: 'twitch',
    name: 'Twitch 推流',
    example: 'rtmp://live.twitch.tv/app',
    steps: [
      '电脑浏览器打开 Twitch 创作者仪表板，进入「设置」→「直播」',
      '复制「主直播密钥」，填到推流码栏',
      '服务器栏填 rtmp://live.twitch.tv/app',
    ],
    note: '直播密钥等同密码，不要截图分享；泄露后在同一页面重置。',
  ),
  RtmpPushGuideEntry(
    id: 'wechat',
    name: '微信视频号推流',
    example: 'rtmp://…（以视频号助手显示为准）',
    steps: [
      '电脑浏览器打开微信视频号助手，扫码登录自己的视频号',
      '进入「直播」，选择推流开播（第三方推流）',
      '页面会给出推流地址和推流码，分别复制到这里两栏',
    ],
    note: '需要先开通视频号直播权限；没有推流开播入口时先在助手里确认权限状态。',
  ),
];

/// 粘贴检测结果分类。
enum RtmpPasteKind {
  /// 服务器 + 推流码都拆出来了，可直接填入两栏。
  full,

  /// 只有服务器地址，还缺推流码。
  serverOnly,

  /// 只有推流码，还缺服务器地址。
  keyOnly,

  /// 没认出来。
  unknown,
}

class RtmpPasteResult {
  const RtmpPasteResult({
    required this.kind,
    this.server = '',
    this.key = '',
    this.entry,
  });

  final RtmpPasteKind kind;

  /// 拆出的服务器地址（rtmp://…/应用名，不含推流码）。
  final String server;

  /// 拆出的推流码（只进输入框，界面脱敏展示）。
  final String key;

  /// 按服务器域名认出的平台指南条目，认不出为 null。
  final RtmpPushGuideEntry? entry;

  /// 脱敏展示：推流码永不明文出现在界面上。
  String get masked => key.isEmpty ? server : '$server/••••••';
}

RtmpPushGuideEntry? _entryById(String id) {
  for (final e in rtmpPushGuideEntries) {
    if (e.id == id) return e;
  }
  return null;
}

/// 按推流服务器域名认平台。认不出返回 null。
String? rtmpPushPlatformIdOf(String serverUrl) {
  final uri = Uri.tryParse(serverUrl.trim());
  if (uri == null) return null;
  final host = uri.host.toLowerCase();
  bool has(String s) => host.contains(s);
  if (has('bilivideo') || has('bilibili')) return 'bilibili';
  if (has('douyin') || has('iesdouyin')) return 'douyin';
  if (has('kuaishou') || has('gifshow')) return 'kuaishou';
  if (has('youtube')) return 'youtube';
  if (has('twitch')) return 'twitch';
  if (has('weixin') || has('wechat') || has('qq.com')) return 'wechat';
  return null;
}

final _rtmpUrlRe = RegExp(r'rtmps?://[^\s，。；、"<>]+', caseSensitive: false);
final _labeledKeyRe = RegExp(
  r'(?:推流码|串流密钥|直播密钥|流密钥|stream\s*key)\s*[:：]?\s*([^\s，。；、"<>]+)',
  caseSensitive: false,
);

String _trimTail(String s) =>
    s.replaceAll(RegExp(r'[)\]】」』.,;:]+$'), '');

/// 粘贴检测（纯函数）：整段复制回来的推流信息自动拆两栏。
///
/// 认的形态：
/// 1. 拼好的完整地址 `rtmp://host/app/推流码` → 拆末段为码
///    （带 ?token= 查询串时查询串并入码，与 parseRtmpTarget 一致）；
/// 2. B 站形态 `rtmp://host/app/?streamname=…&key=…` →
///    查询串整体是串流密钥；
/// 3. 服务器地址 + 带标签的推流码（「推流码：xxx」）分行粘贴；
/// 4. 只有服务器地址 / 只有推流码 → 如实报缺哪一半。
RtmpPasteResult detectRtmpPaste(String text) {
  final raw = text.trim();
  if (raw.isEmpty) return const RtmpPasteResult(kind: RtmpPasteKind.unknown);

  final urlMatch = _rtmpUrlRe.firstMatch(raw);
  final labeledKey = _labeledKeyRe.firstMatch(raw)?.group(1);

  if (urlMatch == null) {
    // 没有 rtmp 地址：带标签的码、或单独一串像码的文本。
    final key = labeledKey ??
        (!raw.contains(RegExp(r'\s')) &&
                !raw.contains('://') &&
                raw.length >= 8
            ? raw
            : null);
    if (key != null && key.isNotEmpty) {
      return RtmpPasteResult(kind: RtmpPasteKind.keyOnly, key: key);
    }
    return const RtmpPasteResult(kind: RtmpPasteKind.unknown);
  }

  final url = _trimTail(urlMatch.group(0)!);
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) {
    return const RtmpPasteResult(kind: RtmpPasteKind.unknown);
  }
  final entry = _entryById(rtmpPushPlatformIdOf(url) ?? '');
  final segments =
      uri.pathSegments.where((s) => s.isNotEmpty).toList(growable: false);
  final origin =
      '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}';

  if (segments.isEmpty) {
    return RtmpPasteResult(
        kind: RtmpPasteKind.serverOnly, server: origin, entry: entry);
  }

  // B 站形态：应用名后直接挂 ?streamname=… 查询串即串流密钥。
  if (segments.length == 1 && uri.hasQuery && labeledKey == null) {
    return RtmpPasteResult(
      kind: RtmpPasteKind.full,
      server: '$origin/${segments.single}',
      key: '?${uri.query}',
      entry: entry,
    );
  }

  // 服务器 + 带标签推流码：地址本体就是服务器（去掉尾斜杠）。
  if (labeledKey != null && labeledKey.isNotEmpty) {
    final server = url.endsWith('/') ? url.substring(0, url.length - 1) : url;
    return RtmpPasteResult(
      kind: RtmpPasteKind.full,
      server: server,
      key: labeledKey,
      entry: entry,
    );
  }

  if (segments.length >= 2) {
    final server =
        '$origin/${segments.sublist(0, segments.length - 1).join('/')}';
    var key = segments.last;
    if (uri.hasQuery) key = '$key?${uri.query}';
    return RtmpPasteResult(
        kind: RtmpPasteKind.full, server: server, key: key, entry: entry);
  }

  return RtmpPasteResult(
    kind: RtmpPasteKind.serverOnly,
    server: '$origin/${segments.single}',
    entry: entry,
  );
}
