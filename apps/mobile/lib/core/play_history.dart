import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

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
  final rest = list.where((e) => e.url != entry.url).toList();
  return [entry, ...rest].take(cap).toList();
}

class PlayHistory {
  static List<PlayHistoryEntry> items = const [];

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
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
