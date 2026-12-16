import 'hls_recorder.dart' show isLiveSourceUrl;
import 'stream_resolver.dart' show extractFirstUrl;

/// 直播间地址获取辅助（纯数据 + 纯函数，可单测）。
///
/// 用户最常卡在「直播间地址在哪复制」：各平台分享入口位置不同，
/// 复制出来的还常是整段分享文案或频道主页而非直播间本身。
/// 这里给每个常用平台一份复制步骤 + 地址长相示例，并提供
/// 粘贴检测：贴进来的到底是不是直播间、是哪个平台的。

/// 一个平台的直播间地址指南。文案中文原文作 key，UI 层过 S.tr。
class LiveRoomGuideEntry {
  const LiveRoomGuideEntry({
    required this.id,
    required this.name,
    required this.example,
    required this.steps,
    this.note,
  });

  /// 平台 id：youtube / bilibili / douyin / kuaishou / twitch / tiktok / x
  final String id;

  /// 平台名（中文原文 key）。
  final String name;

  /// 直播间地址长相示例（示意，非真实房间）。
  final String example;

  /// 复制步骤（中文原文 key，逐条编号展示）。
  final List<String> steps;

  /// 额外提醒（中文原文 key），可空。
  final String? note;
}

const liveRoomGuideEntries = <LiveRoomGuideEntry>[
  LiveRoomGuideEntry(
    id: 'youtube',
    name: 'YouTube 直播',
    example: 'youtube.com/live/视频ID',
    steps: [
      '打开正在直播的视频，点播放器下方的「分享」',
      '点「复制链接」，粘贴到这里即可',
      '电脑浏览器也可以直接复制地址栏里的 youtube.com/live/… 地址',
    ],
    note: '别复制频道主页地址，那不是直播间；直播结束后链接会变成回放。',
  ),
  LiveRoomGuideEntry(
    id: 'bilibili',
    name: '哔哩哔哩直播',
    example: 'live.bilibili.com/房间号',
    steps: [
      '进入直播间，点右上角「分享」',
      '选「复制链接」，粘贴到这里即可',
      '电脑浏览器也可以直接复制地址栏里的 live.bilibili.com/房间号',
    ],
    note: '复制到的是 b23.tv 短链也可以，解析时会自动跳转到直播间。',
  ),
  LiveRoomGuideEntry(
    id: 'douyin',
    name: '抖音直播',
    example: 'live.douyin.com/房间号',
    steps: [
      '进入直播间，点右下角「分享」箭头',
      '选「复制链接」，整段分享文案直接粘贴即可，会自动截出网址',
      '电脑浏览器打开 live.douyin.com 后复制地址栏地址也可以',
    ],
  ),
  LiveRoomGuideEntry(
    id: 'kuaishou',
    name: '快手直播',
    example: 'live.kuaishou.com/u/主播ID',
    steps: [
      '进入直播间，点「分享」',
      '选「复制链接」，整段分享文案直接粘贴即可，会自动截出网址',
      '电脑浏览器也可以复制 live.kuaishou.com/u/… 地址',
    ],
  ),
  LiveRoomGuideEntry(
    id: 'twitch',
    name: 'Twitch 直播',
    example: 'twitch.tv/频道名',
    steps: [
      '打开主播频道页，复制浏览器地址栏的 twitch.tv/频道名',
      '手机 App 里点频道页「分享」→「复制链接」也可以',
    ],
    note: 'Twitch 直播页不向访客暴露播放地址，App 内多半解不出；配置自建解析服务后可自动转交处理。',
  ),
  LiveRoomGuideEntry(
    id: 'tiktok',
    name: 'TikTok 直播',
    example: 'tiktok.com/@用户名/live',
    steps: [
      '进入直播间，点「分享」→「复制链接」',
      '电脑浏览器也可以复制 tiktok.com/@用户名/live 地址',
    ],
  ),
  LiveRoomGuideEntry(
    id: 'x',
    name: 'X 直播',
    example: 'x.com/i/broadcasts/直播ID',
    steps: [
      '打开正在直播的帖子，点「分享」→「复制链接」',
      '电脑浏览器也可以复制 x.com/i/broadcasts/… 地址',
    ],
    note: '普通帖子链接不是直播间，地址里要带 /broadcasts/。',
  ),
];

/// 粘贴检测结果分类。
enum LiveRoomDetectKind {
  /// 是某平台直播间地址，可直接解析播放。
  liveRoom,

  /// 是已知平台的链接，但不是直播间（点播/主页/短链等）。
  platformOther,

  /// 没认出来（可能是直链、播单或其它站点）。
  unknown,
}

class LiveRoomDetectResult {
  const LiveRoomDetectResult({
    required this.kind,
    required this.url,
    this.entry,
  });

  final LiveRoomDetectKind kind;

  /// 从粘贴文本里截出的网址本体。
  final String url;

  /// 认出的平台指南条目（unknown 时为 null）。
  final LiveRoomGuideEntry? entry;
}

LiveRoomGuideEntry? _entryById(String id) {
  for (final e in liveRoomGuideEntries) {
    if (e.id == id) return e;
  }
  return null;
}

/// 按域名认平台（不分直播/点播）。认不出返回 null。
String? liveRoomPlatformIdOf(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  final host = uri.host.toLowerCase();
  bool hostIs(String d) => host == d || host.endsWith('.$d');
  if (hostIs('youtube.com') || hostIs('youtu.be')) return 'youtube';
  if (hostIs('bilibili.com') || hostIs('b23.tv')) return 'bilibili';
  if (hostIs('douyin.com') || hostIs('iesdouyin.com')) return 'douyin';
  if (hostIs('kuaishou.com') || hostIs('gifshow.com')) return 'kuaishou';
  if (hostIs('twitch.tv')) return 'twitch';
  if (hostIs('tiktok.com')) return 'tiktok';
  if (hostIs('x.com') || hostIs('twitter.com')) return 'x';
  return null;
}

/// 粘贴检测（纯函数）：整段分享文案先截网址，再判平台与是否直播间。
/// 直播判定复用播放层的 isLiveSourceUrl，保证「检测说直播」与
/// 「播放层按直播处理」永远一致，不各说各话。
LiveRoomDetectResult detectLiveRoomPaste(String text) {
  final url = extractFirstUrl(text);
  final id = liveRoomPlatformIdOf(url);
  if (id == null) {
    return LiveRoomDetectResult(kind: LiveRoomDetectKind.unknown, url: url);
  }
  final entry = _entryById(id);
  if (isLiveSourceUrl(url)) {
    return LiveRoomDetectResult(
        kind: LiveRoomDetectKind.liveRoom, url: url, entry: entry);
  }
  return LiveRoomDetectResult(
      kind: LiveRoomDetectKind.platformOther, url: url, entry: entry);
}
