import 'package:flutter/material.dart';

/// 话题在文案里的写法，按平台惯例分三种。
enum CaptionStyle {
  /// 纯文本：话题直接跟在正文后（微信/QQ/X/YouTube 等）。
  plain,

  /// #话题（抖音/小红书/Instagram 等）。
  hashTag,

  /// #话题#（微博）。
  hashPair,
}

/// 分发渠道定义。
///
/// 诚实边界（写进界面）：国内平台与多数海外平台都不向第三方开放"直接发布"接口，
/// 我们能做的是把成品通过系统分享拉起目标 App（或打开网页版发布页），
/// 由用户在目标里完成最后一步发布。是否"已发布"由用户回来后自行确认。
class ShareChannel {
  const ShareChannel({
    required this.id,
    required this.nameZh,
    required this.nameEn,
    this.nameJa = '',
    this.nameKo = '',
    required this.initial,
    required this.color,
    this.onColor = const Color(0xFFFFFFFF),
    required this.domestic,
    this.androidPackage,
    this.webUrl,
    this.noteZh = '',
    this.noteEn = '',
    this.hintZh = '',
    this.hintEn = '',
    this.captionStyle = CaptionStyle.plain,
    this.imageAspect,
    this.videoAspect,
  });

  final String id;
  final String nameZh;
  final String nameEn;

  /// 日/韩名（ja/ko 界面未上线，先备好）；为空时回退英文名——
  /// 多数平台名本身就是拉丁品牌名，不需要本地化。
  final String nameJa;
  final String nameKo;
  final String initial; // 圆形头像里的字母/字
  final Color color;

  /// 头像字母色（KakaoTalk 黄底需深字，其余白字）。
  final Color onColor;
  final bool domestic; // true=国内平台，false=海外平台
  final String? androidPackage; // 有则优先拉起该 App
  final String? webUrl; // PC 端 / App 未装时打开网页版发布页
  final String noteZh;
  final String noteEn;

  /// 格式小提示，显示在平台名下方（如微信「单图卡片」/ 朋友圈「九宫格」）。
  /// 只是给用户的选图引导，不代表我们能直达对应入口。
  final String hintZh;
  final String hintEn;

  /// 文案里话题的写法（按平台惯例）。
  final CaptionStyle captionStyle;

  /// 该平台推荐的图片比例（宽/高），null = 不挑比例、用原图。
  /// 是「推荐」而非平台硬性限制，界面上要如实标注；一键分发据此生成变体。
  final double? imageAspect;

  /// 该平台推荐的视频比例（宽/高），null = 不挑比例。
  final double? videoAspect;

  String name(String lang) => switch (lang) {
        'zh' => nameZh,
        'ja' => nameJa.isNotEmpty ? nameJa : nameEn,
        'ko' => nameKo.isNotEmpty ? nameKo : nameEn,
        _ => nameEn,
      };

  String note(String lang) => lang == 'zh' ? noteZh : noteEn;

  String hint(String lang) => lang == 'zh' ? hintZh : hintEn;

  /// 「保存图片」是动作入口而非分发渠道：不参与多选、不进发布队列，
  /// 点按即把成品存入相册（见 share_flow 的保存动作）。
  bool get isSave => id == 'save';
}

const List<ShareChannel> shareChannels = [
  // —— 国内 ——
  ShareChannel(
    id: 'wechat',
    nameZh: '微信',
    nameEn: 'WeChat',
    initial: '微',
    color: Color(0xFF07C160),
    domestic: true,
    androidPackage: 'com.tencent.mm',
    noteZh: '打开微信后选“发送给朋友”',
    noteEn: 'In WeChat, choose a chat to send to',
    hintZh: '单图卡片',
    hintEn: 'Single card',
  ),
  ShareChannel(
    id: 'moments',
    nameZh: '朋友圈',
    nameEn: 'Moments',
    initial: '圈',
    color: Color(0xFF1AAD19),
    domestic: true,
    androidPackage: 'com.tencent.mm',
    noteZh: '打开微信后选“分享到朋友圈”（素材已在相册，可选九宫格）',
    noteEn: 'In WeChat, pick "Share to Moments" (media is in your album)',
    hintZh: '九宫格',
    hintEn: 'Grid',
  ),
  ShareChannel(
    id: 'qq',
    nameZh: 'QQ',
    nameEn: 'QQ',
    initial: 'Q',
    color: Color(0xFF12B7F5),
    domestic: true,
    androidPackage: 'com.tencent.mobileqq',
  ),
  ShareChannel(
    id: 'weibo',
    nameZh: '微博',
    nameEn: 'Weibo',
    initial: '博',
    color: Color(0xFFE6162D),
    domestic: true,
    androidPackage: 'com.sina.weibo',
    webUrl: 'https://weibo.com',
    captionStyle: CaptionStyle.hashPair,
  ),
  ShareChannel(
    id: 'xhs',
    nameZh: '小红书',
    nameEn: 'RedNote',
    initial: '书',
    color: Color(0xFFFF2442),
    domestic: true,
    androidPackage: 'com.xingin.xhs',
    webUrl: 'https://creator.xiaohongshu.com',
    captionStyle: CaptionStyle.hashTag,
    imageAspect: 3 / 4,
  ),
  ShareChannel(
    id: 'douyin',
    nameZh: '抖音',
    nameEn: 'Douyin',
    initial: '抖',
    color: Color(0xFF000000),
    domestic: true,
    androidPackage: 'com.ss.android.ugc.aweme',
    webUrl: 'https://creator.douyin.com',
    captionStyle: CaptionStyle.hashTag,
    videoAspect: 9 / 16,
  ),
  ShareChannel(
    id: 'bilibili',
    nameZh: 'B站',
    nameEn: 'Bilibili',
    initial: 'B',
    color: Color(0xFFFB7299),
    domestic: true,
    androidPackage: 'tv.danmaku.bili',
    webUrl: 'https://member.bilibili.com/platform/upload',
    videoAspect: 16 / 9,
  ),
  // —— 海外 ——
  ShareChannel(
    id: 'x',
    nameZh: 'X (推特)',
    nameEn: 'X (Twitter)',
    initial: 'X',
    color: Color(0xFF000000),
    domestic: false,
    androidPackage: 'com.twitter.android',
    webUrl: 'https://x.com/compose/post',
  ),
  ShareChannel(
    id: 'facebook',
    nameZh: 'Facebook',
    nameEn: 'Facebook',
    initial: 'f',
    color: Color(0xFF1877F2),
    domestic: false,
    androidPackage: 'com.facebook.katana',
    webUrl: 'https://www.facebook.com',
  ),
  ShareChannel(
    id: 'instagram',
    nameZh: 'Instagram',
    nameEn: 'Instagram',
    initial: 'IG',
    color: Color(0xFFE4405F),
    domestic: false,
    androidPackage: 'com.instagram.android',
    webUrl: 'https://www.instagram.com',
    captionStyle: CaptionStyle.hashTag,
    imageAspect: 4 / 5,
  ),
  ShareChannel(
    id: 'threads',
    nameZh: 'Threads',
    nameEn: 'Threads',
    initial: '@',
    color: Color(0xFF333333),
    domestic: false,
    androidPackage: 'com.instagram.threadsapp',
    webUrl: 'https://www.threads.net',
  ),
  ShareChannel(
    id: 'youtube',
    nameZh: 'YouTube',
    nameEn: 'YouTube',
    initial: '▶',
    color: Color(0xFFFF0000),
    domestic: false,
    androidPackage: 'com.google.android.youtube',
    webUrl: 'https://studio.youtube.com',
    videoAspect: 16 / 9,
    noteZh: '视频更适合 YouTube',
    noteEn: 'Video fits YouTube better',
  ),
  ShareChannel(
    id: 'telegram',
    nameZh: 'Telegram',
    nameEn: 'Telegram',
    initial: 'T',
    color: Color(0xFF2AABEE),
    domestic: false,
    androidPackage: 'org.telegram.messenger',
    webUrl: 'https://web.telegram.org',
  ),
  ShareChannel(
    id: 'whatsapp',
    nameZh: 'WhatsApp',
    nameEn: 'WhatsApp',
    initial: 'W',
    color: Color(0xFF25D366),
    domestic: false,
    androidPackage: 'com.whatsapp',
    webUrl: 'https://web.whatsapp.com',
  ),
  ShareChannel(
    id: 'reddit',
    nameZh: 'Reddit',
    nameEn: 'Reddit',
    initial: 'r',
    color: Color(0xFFFF4500),
    domestic: false,
    androidPackage: 'com.reddit.frontpage',
    webUrl: 'https://www.reddit.com/submit',
  ),
  ShareChannel(
    id: 'line',
    nameZh: 'LINE',
    nameEn: 'LINE',
    initial: 'L',
    color: Color(0xFF06C755),
    domestic: false,
    androidPackage: 'jp.naver.line.android',
    webUrl: 'https://line.me',
  ),
  ShareChannel(
    id: 'kakaotalk',
    nameZh: 'KakaoTalk',
    nameEn: 'KakaoTalk',
    initial: 'K',
    color: Color(0xFFFEE500),
    onColor: Color(0xFF3C1E1E),
    domestic: false,
    androidPackage: 'com.kakao.talk',
    webUrl: 'https://www.kakaocorp.com',
  ),
  ShareChannel(
    id: 'naver',
    nameZh: 'Naver',
    nameEn: 'Naver',
    nameKo: '네이버',
    initial: 'N',
    color: Color(0xFF03C75A),
    domestic: false,
    androidPackage: 'com.nhn.android.search',
    webUrl: 'https://www.naver.com',
    // Naver 主 App 未必接受图片分享意图；拉不起时原生层回退系统分享面板，
    // 素材也已在相册/剪贴板，不假装能直达发布。
    noteZh: '若未能直达，可从相册选图在 Naver 里发布',
    noteEn:
        'If it does not open directly, pick the media from your album in Naver',
  ),
  // —— 动作入口（非渠道）——
  ShareChannel(
    id: 'save',
    nameZh: '保存图片',
    nameEn: 'Save',
    nameJa: '保存',
    nameKo: '저장',
    initial: '↓',
    color: Color(0xFF55565B),
    domestic: false,
    noteZh: '把成品存入相册',
    noteEn: 'Save the finished media to your album',
  ),
  ShareChannel(
    id: 'linkedin',
    nameZh: '领英',
    nameEn: 'LinkedIn',
    initial: 'in',
    color: Color(0xFF0A66C2),
    domestic: false,
    androidPackage: 'com.linkedin.android',
    webUrl: 'https://www.linkedin.com/feed',
  ),
];

/// 平台顺序按界面语言（原型定稿）：每种语言先给最常用的几个，
/// 「保存图片」恒在该组末尾。ja/ko 界面未上线，顺序先备好，
/// 语言表上线即生效，不用再改这里。
const Map<String, List<String>> channelOrderByLang = {
  'zh': ['wechat', 'moments', 'qq', 'weibo', 'bilibili', 'douyin', 'save'],
  'en': ['x', 'facebook', 'youtube', 'reddit', 'whatsapp', 'telegram', 'save'],
  'ja': ['line', 'x', 'youtube', 'instagram', 'facebook', 'save'],
  'ko': ['kakaotalk', 'youtube', 'instagram', 'naver', 'x', 'save'],
};

ShareChannel _byId(String id) => shareChannels.firstWhere((c) => c.id == id);

/// 该语言的常用平台（分享面板默认露出的那一组，含末尾的保存入口）。
/// 未知语言回退英文组。
List<ShareChannel> primaryChannels(String lang) => [
      for (final id in channelOrderByLang[lang] ?? channelOrderByLang['en']!)
        _byId(id)
    ];

/// 全部渠道按语言排序：常用组在前（保存入口除外），其余渠道按
/// [shareChannels] 原序跟上（不影响全能用，只是优先级不同），
/// 保存入口恒在最后。分享面板「更多」展开时即此顺序。
List<ShareChannel> channelsFirst(String lang) {
  final primary = primaryChannels(lang).where((c) => !c.isSave).toList();
  final seen = {for (final c in primary) c.id, 'save'};
  final rest = shareChannels.where((c) => !seen.contains(c.id)).toList();
  return [...primary, ...rest, _byId('save')];
}

List<ShareChannel> domesticChannels() =>
    shareChannels.where((c) => c.domestic).toList();

List<ShareChannel> overseasChannels() =>
    shareChannels.where((c) => !c.domestic).toList();
