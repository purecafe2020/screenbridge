import 'dart:io';

import 'app_data.dart';

/// 磁力模型与合规确认（本机内置引擎用）。
///
/// 网关+qBittorrent 服务器下载已撤除（2026-12-25 做减法）：
/// 磁力只走本机零配置引擎，不需要用户自建任何服务。
/// 只处理用户自己粘贴的链接，不提供搜索/索引/内置来源。

/// 从粘贴文本里截出磁力链接本体（分享文案常带标题汉字）。
/// 不是合法 magnet:?xt=urn:btih:<hash> 形态返回 null。纯函数，可单测。
String? extractMagnetLink(String text) {
  final m = RegExp(
    r"magnet:\?xt=urn:btih:(?:[0-9a-fA-F]{40}|[2-7a-zA-Z]{32})(?:&[^\s<>']*)?",
    caseSensitive: false,
  ).firstMatch(text);
  return m?.group(0);
}

bool isMagnetLink(String text) => extractMagnetLink(text) != null;

/// 磁力链接是否带 https tracker（纯函数）：精简引擎
/// 未必支持 https tracker，添加时如实提醒用户可能
/// 找不到做种者（DHT/udp tracker 不受影响）。
bool magnetHasHttpsTracker(String magnet) {
  final uri = Uri.tryParse(magnet.trim());
  if (uri == null) return false;
  for (final tr in uri.queryParametersAll['tr'] ?? const <String>[]) {
    if (tr.trim().toLowerCase().startsWith('https://')) return true;
  }
  return false;
}

/// 媒体文件扩展名（文件选择默认勾选；样本/说明文件默认不勾）。
const Set<String> magnetMediaExts = {
  'mp4',
  'mkv',
  'mov',
  'webm',
  'ts',
  'flv',
  'avi',
  'wmv',
  'm4v',
  'mpg',
  'mpeg',
  'rmvb',
  'mp3',
  'flac',
  'aac',
  'm4a',
  'ogg',
  'opus',
  'wav',
  'ape',
  'srt',
  'ass',
  'ssa',
  'vtt',
};

bool isMagnetMediaFile(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return false;
  return magnetMediaExts.contains(name.substring(dot + 1).toLowerCase());
}

class MagnetTask {
  const MagnetTask({
    required this.hash,
    required this.name,
    required this.state,
    required this.progress,
    required this.size,
    required this.downloaded,
    required this.dlSpeed,
    required this.upSpeed,
    required this.etaSec,
    required this.ratio,
    required this.numSeeds,
    required this.numLeechs,
  });

  final String hash;
  final String name;

  /// 引擎状态词表：downloading / pausedDL / stoppedDL /
  /// uploading / stalledDL / metaDL / checkingDL / error 等。
  final String state;
  final double progress; // 0~1
  final int size;
  final int downloaded;
  final int dlSpeed; // B/s
  final int upSpeed;
  final int etaSec;
  final double ratio;
  final int numSeeds;
  final int numLeechs;

  bool get isPaused =>
      state == 'pausedDL' ||
      state == 'stoppedDL' ||
      state == 'pausedUP' ||
      state == 'stoppedUP';
  bool get isComplete => progress >= 1.0;
  bool get isMetaPending => state == 'metaDL';

  factory MagnetTask.fromJson(Map<String, dynamic> j) => MagnetTask(
        hash: j['hash'] as String? ?? '',
        name: j['name'] as String? ?? '',
        state: j['state'] as String? ?? '',
        progress: (j['progress'] as num?)?.toDouble() ?? 0,
        size: (j['size'] as num?)?.toInt() ?? 0,
        downloaded: (j['downloaded'] as num?)?.toInt() ?? 0,
        dlSpeed: (j['dlspeed'] as num?)?.toInt() ?? 0,
        upSpeed: (j['upspeed'] as num?)?.toInt() ?? 0,
        etaSec: (j['eta'] as num?)?.toInt() ?? 0,
        ratio: (j['ratio'] as num?)?.toDouble() ?? 0,
        numSeeds: (j['numSeeds'] as num?)?.toInt() ?? 0,
        numLeechs: (j['numLeechs'] as num?)?.toInt() ?? 0,
      );
}

class MagnetFile {
  const MagnetFile({
    required this.index,
    required this.name,
    required this.size,
    required this.progress,
    required this.priority,
  });

  final int index;
  final String name;
  final int size;
  final double progress;

  /// 0 = 跳过不下，1 = 正常下载。
  final int priority;

  bool get selected => priority > 0;
  bool get isMedia => isMagnetMediaFile(name);

  factory MagnetFile.fromJson(Map<String, dynamic> j) => MagnetFile(
        index: (j['index'] as num?)?.toInt() ?? 0,
        name: j['name'] as String? ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        progress: (j['progress'] as num?)?.toDouble() ?? 0,
        priority: (j['priority'] as num?)?.toInt() ?? 1,
      );
}

/// 磁力合规确认（首次添加任务前）：只下载自己有权获取的内容、
/// 版权责任自负。确认结果存应用私有目录，只问一次（同转推确认模式）。
class MagnetConsent {
  MagnetConsent._();

  static const String _file = '.sb_magnet_consent';
  static bool _consented = false;
  static bool get consented => _consented;

  static Future<File> _f() async {
    final dir = await AppData.documents();
    return File('${dir.path}${Platform.pathSeparator}$_file');
  }

  static Future<void> load() async {
    try {
      _consented = (await _f()).existsSync();
    } catch (_) {}
  }

  static Future<void> accept() async {
    _consented = true;
    try {
      await (await _f()).writeAsString('accepted');
    } catch (_) {}
  }
}
