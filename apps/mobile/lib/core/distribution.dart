import 'dart:typed_data';
import 'dart:ui' as ui;

import 'image_edit.dart';
import 'share_channels.dart';

/// 一键分发（多平台同步）的核心逻辑：文案适配 + 图片变体生成。
/// 全部纯函数/纯管线，可单测；队列式 UI 见 docs/one-click-distribution.md。
///
/// 分工：这里只负责「为每个平台准备好对的素材和文案」，
/// 真正的发布动作仍由用户在目标 App 内完成（平台不开放发布 API）。

/// 把用户写的一句文案 + 话题列表，适配成某个平台的文案：
/// - plain：话题原样跟在正文后
/// - hashTag：每个话题写成 #话题
/// - hashPair：每个话题写成 #话题#（微博惯例）
/// 话题里自带的 # 会先剥掉，避免出现 ##。
String adaptCaption({
  required String base,
  required List<String> topics,
  required ShareChannel channel,
}) {
  final clean = topics
      .map((t) => t.trim().replaceAll('#', '').trim())
      .where((t) => t.isNotEmpty)
      .toList();
  final text = base.trim();
  if (clean.isEmpty) return text;
  final formatted = switch (channel.captionStyle) {
    CaptionStyle.plain => clean.join(' '),
    CaptionStyle.hashTag => clean.map((t) => '#$t').join(' '),
    CaptionStyle.hashPair => clean.map((t) => '#$t#').join(' '),
  };
  return text.isEmpty ? formatted : '$text $formatted';
}

/// 从文案文本里拆出话题：用户在输入框里写 #话题 时自动识别，
/// 返回 (正文, 话题列表)。识别规则：以 # 开头、到空白或下一个 # 为止。
(String, List<String>) splitTopics(String caption) {
  final topics = <String>[];
  final body = caption.replaceAllMapped(
    RegExp(r'#([^#\s]+)'),
    (m) {
      topics.add(m.group(1)!);
      return '';
    },
  );
  return (body.trim().replaceAll(RegExp(r'\s+'), ' '), topics);
}

/// 为某个平台生成图片变体：按推荐比例居中裁剪。
/// 比例与原图一致（差 <1%）或平台不挑比例时返回 null，表示直接用原图，
/// 不做无谓的重复编码。水印不在这一层加——分享流程的卡片/水印环节照旧。
Future<Uint8List?> buildImageVariant(Uint8List png, ShareChannel channel) async {
  final aspect = channel.imageAspect;
  if (aspect == null) return null;
  final codec = await ui.instantiateImageCodec(png);
  final frame = await codec.getNextFrame();
  final img = frame.image;
  final srcAspect = img.width / img.height;
  if ((srcAspect - aspect).abs() / aspect < 0.01) return null;
  final crop = aspectCrop(
    ui.Size(img.width.toDouble(), img.height.toDouble()),
    aspect,
  );
  return renderBaseImage(png, crop: crop);
}

/// 一次分发的准备计划：每个被选平台对应一份素材 + 一份文案。
class DistributionItem {
  const DistributionItem({
    required this.channel,
    required this.caption,
    required this.variantPng,
  });

  final ShareChannel channel;
  final String caption;

  /// 该平台的图片变体；null = 用原图（视频恒为 null，视频不做比例变体，
  /// 因为改比例要重编码，与轻量原则冲突，界面上会如实说明）。
  final Uint8List? variantPng;
}

/// 生成整份分发计划（图片）：逐个平台适配文案 + 按需生成变体。
Future<List<DistributionItem>> planImageDistribution({
  required Uint8List png,
  required String caption,
  required List<ShareChannel> channels,
}) async {
  final (body, topics) = splitTopics(caption);
  final items = <DistributionItem>[];
  for (final ch in channels) {
    items.add(DistributionItem(
      channel: ch,
      caption: adaptCaption(base: body, topics: topics, channel: ch),
      variantPng: await buildImageVariant(png, ch),
    ));
  }
  return items;
}
