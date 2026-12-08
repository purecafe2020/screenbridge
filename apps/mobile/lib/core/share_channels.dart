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
    required this.initial,
    required this.color,
    required this.domestic,
    this.androidPackage,
    this.webUrl,
    this.noteZh = '',
    this.noteEn = '',
    this.captionStyle = CaptionStyle.plain,
    this.imageAspect,
    this.videoAspect,
  });

  final String id;
  final String nameZh;
  final String nameEn;
  final String initial; // 圆形头像里的字母/字
  final Color color;
  final bool domestic; // true=国内平台，false=海外平台
  final String? androidPackage; // 有则优先拉起该 App
  final String? webUrl; // PC 端 / App 未装时打开网页版发布页
  final String noteZh;
  final String noteEn;

  /// 文案里话题的写法（按平台惯例）。
  final CaptionStyle captionStyle;

  /// 该平台推荐的图片比例（宽/高），null = 不挑比例、用原图。
  /// 是「推荐」而非平台硬性限制，界面上要如实标注；一键分发据此生成变体。
  final double? imageAspect;

  /// 该平台推荐的视频比例（宽/高），null = 不挑比例。
  final double? videoAspect;

  String name(String lang) => lang == 'zh' ? nameZh : nameEn;
  String note(String lang) => lang == 'zh' ? noteZh : noteEn;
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
    noteZh: '在微信里选“发送给朋友”',
    noteEn: 'Choose a chat in WeChat',
  ),
  ShareChannel(
    id: 'moments',
    nameZh: '朋友圈',
    nameEn: 'Moments',
    initial: '圈',
    color: Color(0xFF1AAD19),
    domestic: true,
    androidPackage: 'com.tencent.mm',
    noteZh: '微信内选“分享到朋友圈”',
    noteEn: 'Pick "Share to Moments" in WeChat',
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

/// 按语言给渠道分组排序：中文=国内在前，英文=海外在前。
/// 两组都保留（用户原话"不影响全能用，只是优先级不同"）。
List<ShareChannel> channelsFirst(String lang) {
  final domestic = shareChannels.where((c) => c.domestic).toList();
  final overseas = shareChannels.where((c) => !c.domestic).toList();
  return lang == 'zh' ? [...domestic, ...overseas] : [...overseas, ...domestic];
}

List<ShareChannel> domesticChannels() =>
    shareChannels.where((c) => c.domestic).toList();

List<ShareChannel> overseasChannels() =>
    shareChannels.where((c) => !c.domestic).toList();
