import 'dart:convert';
import 'dart:io';

import 'app_data.dart';

import 'hls_recorder.dart' show StreamChannel;

/// 断点续播 + 最近播放（v0.17）。
///
/// 只记点播的位置（直播没有断点概念）；位置太靠前（<10 秒）或太靠后
/// （距结尾 <15 秒）不记，免得续播到片头/片尾。条目按地址去重、
/// 最近优先、上限 30 条，存应用文档目录 JSON。
class PlayHistoryEntry {
  const PlayHistoryEntry({
    required this.url,
    required this.name,
    this.logo = '',
    this.headers = const {},
    this.audioUrl = '',
    this.audioHeaders = const {},
    this.fallbackUrl = '',
    this.positionSec = 0,
    this.durationSec = 0,
    this.updatedAt = 0,
    this.sourceUrl = '',
    this.channels = const [],
  });

  final String url;
  final String name;
  final String logo;
  final Map<String, String> headers;

  /// 合流频道的独立声音轨（真合流）；为空表示音画合一。
  /// 旧版本记录没有这两个字段，加载时按空处理，向后兼容。
  final String audioUrl;
  final Map<String, String> audioHeaders;

  /// 播放失败备选地址（如抖音带水印原地址）；旧记录无此字段按空处理。
  final String fallbackUrl;
  final int positionSec;
  final int durationSec;
  final int updatedAt; // epoch ms

  /// 原始分享/播放列表链接（用户贴的那条）：直链过期
  /// （YouTube googlevideo 403）时靠它自动重新解析，
  /// 旧记录没有此字段按空处理（只能播缓存直链）。
  final String sourceUrl;

  /// 当时频道列表快照（集数/档位）：点最近播放恢复整个
  /// 列表，不只播单条。超大列表不存快照、靠 sourceUrl
  /// 重解析恢复。旧记录按空处理。
  final List<StreamChannel> channels;

  Map<String, dynamic> toJson() => {
        'url': url,
        'name': name,
        'logo': logo,
        'headers': headers,
        if (audioUrl.isNotEmpty) 'audioUrl': audioUrl,
        if (audioHeaders.isNotEmpty) 'audioHeaders': audioHeaders,
        if (fallbackUrl.isNotEmpty) 'fallbackUrl': fallbackUrl,
        'pos': positionSec,
        'dur': durationSec,
        'at': updatedAt,
        if (sourceUrl.isNotEmpty) 'sourceUrl': sourceUrl,
        if (channels.isNotEmpty)
          'channels': channels.map((c) => c.toJson()).toList(),
      };

  factory PlayHistoryEntry.fromJson(Map<String, dynamic> j) =>
      PlayHistoryEntry(
        url: j['url'] as String? ?? '',
        name: j['name'] as String? ?? '',
        logo: j['logo'] as String? ?? '',
        headers: ((j['headers'] as Map?) ?? const {})
            .map((k, v) => MapEntry('$k', '$v')),
        audioUrl: j['audioUrl'] as String? ?? '',
        audioHeaders: ((j['audioHeaders'] as Map?) ?? const {})
            .map((k, v) => MapEntry('$k', '$v')),
        fallbackUrl: j['fallbackUrl'] as String? ?? '',
        positionSec: (j['pos'] as num?)?.toInt() ?? 0,
        durationSec: (j['dur'] as num?)?.toInt() ?? 0,
        updatedAt: (j['at'] as num?)?.toInt() ?? 0,
        sourceUrl: j['sourceUrl'] as String? ?? '',
        channels: ((j['channels'] as List?) ?? const [])
            .map(StreamChannel.fromJson)
            .whereType<StreamChannel>()
            .toList(),
      );
}

/// 是否值得记断点：点播且位置在 (10s, 结尾-15s) 之间。
bool shouldSavePosition(int positionSec, int durationSec) {
  if (durationSec <= 0) return false; // 直播/未知时长
  if (positionSec < 10) return false;
  if (positionSec > durationSec - 15) return false;
  return true;
}

/// 插入/更新一条记录：同地址去重、新记录置顶、上限 [cap] 条。
List<PlayHistoryEntry> upsertHistory(
  List<PlayHistoryEntry> list,
  PlayHistoryEntry entry, {
  int cap = 30,
}) {
  // 去重：同直链，或同原始链接+同名（重解析后直链变了
  // 仍是同一集，不在最近播放里堆两条）。
  final rest = list
      .where((e) =>
          e.url != entry.url &&
          !(entry.sourceUrl.isNotEmpty &&
              e.sourceUrl == entry.sourceUrl &&
              e.name == entry.name))
      .toList();
  return [entry, ...rest].take(cap).toList();
}

class PlayHistory {
  static List<PlayHistoryEntry> items = const [];

  static Future<File> _file() async {
    final dir = await AppData.documents();
    return File('${dir.path}${Platform.pathSeparator}.sb_play_history');
  }

  static Future<void> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return;
      final raw = jsonDecode(await f.readAsString());
      if (raw is List) {
        items = raw
            .whereType<Map<String, dynamic>>()
            .map(PlayHistoryEntry.fromJson)
            .where((e) => e.url.isNotEmpty)
            .toList();
      }
    } catch (_) {
      items = const [];
    }
  }

  static Future<void> _save() async {
    try {
      await (await _file())
          .writeAsString(jsonEncode(items.map((e) => e.toJson()).toList()));
    } catch (_) {}
  }

  /// 记录一次播放（切频道/暂停/离开时调用）。位置不值得记时只更新
  /// 「最近播放」顺序、位置清零。
  static Future<void> record({
    required String url,
    required String name,
    String logo = '',
    Map<String, String> headers = const {},
    String audioUrl = '',
    Map<String, String> audioHeaders = const {},
    String fallbackUrl = '',
    required int positionSec,
    required int durationSec,
    String sourceUrl = '',
    List<StreamChannel> channels = const [],
  }) async {
    if (url.isEmpty) return;
    final keep = shouldSavePosition(positionSec, durationSec);
    items = upsertHistory(
      items,
      PlayHistoryEntry(
        url: url,
        name: name,
        logo: logo,
        headers: headers,
        audioUrl: audioUrl,
        audioHeaders: audioHeaders,
        fallbackUrl: fallbackUrl,
        positionSec: keep ? positionSec : 0,
        durationSec: durationSec,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        sourceUrl: sourceUrl,
        // 快照封顶：IPTV 超大列表不落盘，靠 sourceUrl 重解析。
        channels: channels.length <= 300 ? channels : const [],
      ),
    );
    await _save();
  }

  /// 查某地址的断点（秒）；无记录或位置为 0 返回 0。
  static int resumePosition(String url) {
    for (final e in items) {
      if (e.url == url) return e.positionSec;
    }
    return 0;
  }

  static Future<void> remove(String url) async {
    items = items.where((e) => e.url != url).toList();
    await _save();
  }

  static Future<void> clear() async {
    items = const [];
    await _save();
  }
}

/// 在恢复/重解析出的频道列表里找原来那一集/那一档（纯函数）：
/// 先按直链，再按名字+清晰度，最后按名字；都找不到返回
/// 第一条（列表为空返回 null）。重解析后直链必变，靠名字
/// 匹配才能不跳回第一集/默认档。
StreamChannel? matchRestoredChannel(
    List<StreamChannel> channels, String url, String name,
    {String qualityLabel = ''}) {
  if (channels.isEmpty) return null;
  for (final c in channels) {
    if (url.isNotEmpty && c.url == url) return c;
  }
  if (qualityLabel.isNotEmpty) {
    for (final c in channels) {
      if (c.name == name && c.qualityLabel == qualityLabel) return c;
    }
  }
  for (final c in channels) {
    if (c.name == name) return c;
  }
  return channels.first;
}

/// 历史条目是否应先按原始链接重解析（纯函数）：签名直链
/// （B站 bilivideo / YouTube googlevideo 等）数十分钟即
/// 过期，播快照直链必失败或播错；条目超过 30 分钟且有
/// 原始链接时重解析拿新直链。无原始链接只能播快照。
bool shouldReResolveRecent(PlayHistoryEntry e, int nowMs) {
  if (e.sourceUrl.isEmpty) return false;
  final host = Uri.tryParse(e.url)?.host.toLowerCase() ?? '';
  final signed = host.contains('bilivideo') ||
      host.contains('googlevideo') ||
      host.startsWith('upos-');
  if (!signed) return false;
  if (e.updatedAt <= 0) return true;
  return nowMs - e.updatedAt > 30 * 60 * 1000;
}

/// 重解析后定位原来那一集（纯函数）：先按快照下标
/// （同名多集时名字匹配会跳回第一集，下标才准），
/// 下标处名字对不上再退回名字匹配。名字也对不上返回
/// null——绝不退回第一条：条目的 sourceUrl 若与内容
/// 对不上（如旧记录串了），播第一条就是点 A 出 B 的
/// 串台；返回 null 让上层退回快照直链如实尝试。
StreamChannel? matchReResolvedChannel(
    List<StreamChannel> fresh, PlayHistoryEntry e) {
  if (fresh.isEmpty) return null;
  final snapIdx = e.channels.indexWhere((c) => c.url == e.url);
  if (snapIdx >= 0 && snapIdx < fresh.length) {
    if (fresh[snapIdx].name == e.name ||
        e.channels[snapIdx].name == fresh[snapIdx].name) {
      return fresh[snapIdx];
    }
  }
  for (final c in fresh) {
    if (c.name == e.name) return c;
  }
  return null;
}
