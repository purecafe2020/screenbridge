import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';
import 'parse_backend.dart';

/// 磁力任务客户端：只和用户自建解析网关的 /magnet/*、/library/*
/// 说话（与 /parser 同一个后端地址，ParseBackend 配置）。
///
/// 边界（与方案一致）：只处理用户自己粘贴的磁力链接；下载引擎是
/// 用户自己服务器上的 qBittorrent，凭据只存在网关配置里、永不
/// 下发 App；本工具不提供资源搜索/索引，不内置任何来源。
/// 网关未配置/连不上/登录失败时如实抛 [MagnetException]，
/// 带可行动的配置指引，不假装可用。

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

class MagnetException implements Exception {
  MagnetException(this.code, this.message, [this.guidance = '']);

  /// 网关错误码：not_configured / unreachable / auth_failed /
  /// invalid_magnet / not_found / qbit_error；本地：no_backend / network。
  final String code;
  final String message;
  final String guidance;

  @override
  String toString() => guidance.isEmpty ? message : '$message\n$guidance';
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

  /// qBittorrent 原始状态：downloading / pausedDL / stoppedDL /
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

class LibraryFile {
  const LibraryFile({
    required this.id,
    required this.name,
    required this.relPath,
    required this.size,
    required this.mtime,
    required this.ext,
    required this.kind,
  });

  final String id;
  final String name;
  final String relPath;
  final int size;
  final int mtime;
  final String ext;

  /// video / audio / subtitle。
  final String kind;

  bool get playable => kind == 'video' || kind == 'audio';

  factory LibraryFile.fromJson(Map<String, dynamic> j) => LibraryFile(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        relPath: j['relPath'] as String? ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        mtime: (j['mtime'] as num?)?.toInt() ?? 0,
        ext: j['ext'] as String? ?? '',
        kind: j['kind'] as String? ?? '',
      );
}

/// 网关 /health 里的磁力状态（只报连通性与磁盘剩余，不报内容）。
class MagnetHealth {
  const MagnetHealth({
    required this.configured,
    required this.qbitReachable,
    required this.qbitAuthOk,
    required this.diskFreeBytes,
  });

  final bool configured;
  final bool qbitReachable;
  final bool qbitAuthOk;
  final int? diskFreeBytes;
}

class MagnetClient {
  MagnetClient._();

  static String get _base {
    var b = ParseBackend.url.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  static bool get backendConfigured => ParseBackend.configured;

  /// 媒体库文件播放地址（网关 Range 文件服务，seek 天然支持）。
  static String libraryFileUrl(String id) => '$_base/library/file/$id';

  static Never _noBackend() => throw MagnetException(
        'no_backend',
        S.tr('尚未配置解析服务，磁力任务需要自建网关'),
        S.tr(
            '先在「设置 → 解析服务」填你的自建网关地址（如 http://192.168.0.1:8090），网关再连你自己的 qBittorrent。'),
      );

  static Future<dynamic> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!backendConfigured) _noBackend();
    final uri = Uri.parse('$_base$path');
    http.Response res;
    try {
      res = method == 'POST'
          ? await http
              .post(uri,
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(body ?? const {}))
              .timeout(timeout)
          : await http.get(uri).timeout(timeout);
    } on TimeoutException {
      throw MagnetException(
        'network',
        S.tr('连接解析网关超时'),
        S.tr('确认手机与网关在同一局域网（或已连 VPN/Tailscale），且网关正在运行。'),
      );
    } on SocketException catch (e) {
      throw MagnetException(
        'network',
        S.tr('连不上解析网关：{e}', {'e': e.message}),
        S.tr('确认「设置 → 解析服务」的地址正确，且手机与网关在同一局域网。'),
      );
    }
    dynamic obj;
    try {
      obj = jsonDecode(utf8.decode(res.bodyBytes));
    } catch (_) {
      throw MagnetException(
        'qbit_error',
        S.tr('网关返回了无法解析的数据（HTTP {c}）', {'c': '${res.statusCode}'}),
        S.tr('确认解析服务地址指向 ScreenBridge 网关，且网关已更新到支持磁力的版本。'),
      );
    }
    if (obj is Map && obj['code'] == 200) return obj['data'];
    if (obj is Map && obj['error'] is String) {
      throw MagnetException(
        obj['error'] as String,
        obj['msg'] as String? ?? S.tr('磁力任务请求失败'),
        obj['guidance'] as String? ?? '',
      );
    }
    throw MagnetException(
      'qbit_error',
      S.tr('磁力任务请求失败（HTTP {c}）', {'c': '${res.statusCode}'}),
    );
  }

  /// 添加任务（网关侧先暂停取元数据 + 顺序下载 + 做种上限）。
  /// 返回 info-hash。创建任务是注册版功能，调用方先查 License.canMagnet。
  static Future<String> add(String magnet) async {
    final data = await _request('POST', '/magnet/add',
        body: {'magnet': magnet, 'sequential': true});
    return (data as Map)['hash'] as String? ?? '';
  }

  static Future<List<MagnetTask>> list() async {
    final data = await _request('GET', '/magnet/list');
    return ((data as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(MagnetTask.fromJson)
        .toList();
  }

  /// 文件列表；元数据未到达时 ready=false，调用方轮询等待。
  static Future<({bool ready, List<MagnetFile> files})> files(
      String hash) async {
    final data = await _request('GET', '/magnet/files?hash=$hash');
    final map = data as Map<String, dynamic>;
    return (
      ready: map['ready'] == true,
      files: ((map['files'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(MagnetFile.fromJson)
          .toList(),
    );
  }

  /// action: pause / resume / delete / deleteFiles / filePrio。
  static Future<void> control(
    String hash,
    String action, {
    List<int>? fileIds,
    int? priority,
  }) async {
    await _request('POST', '/magnet/control', body: {
      'hash': hash,
      'action': action,
      if (fileIds != null) 'fileIds': fileIds,
      if (priority != null) 'priority': priority,
    });
  }

  static Future<List<LibraryFile>> library() async {
    final data = await _request('GET', '/library/list');
    return ((data as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(LibraryFile.fromJson)
        .toList();
  }

  /// 磁力健康状态；网关太旧（/health 无 magnet 字段）如实返回 null。
  static Future<MagnetHealth?> health() async {
    if (!backendConfigured) return null;
    try {
      final res = await http
          .get(Uri.parse(ParseBackend.healthUrl(_base)))
          .timeout(const Duration(seconds: 5));
      final obj = jsonDecode(utf8.decode(res.bodyBytes));
      final m = obj is Map ? obj['magnet'] : null;
      if (m is! Map) return null;
      return MagnetHealth(
        configured: m['configured'] == true,
        qbitReachable: m['qbitReachable'] == true,
        qbitAuthOk: m['qbitAuthOk'] == true,
        diskFreeBytes: (m['diskFreeBytes'] as num?)?.toInt(),
      );
    } catch (_) {
      return null;
    }
  }
}

/// 磁力合规确认（首次添加任务前）：只下载自己有权获取的内容、
/// 版权责任自负。确认结果存应用私有目录，只问一次（同转推确认模式）。
class MagnetConsent {
  MagnetConsent._();

  static const String _file = '.sb_magnet_consent';
  static bool _consented = false;
  static bool get consented => _consented;

  static Future<File> _f() async {
    final dir = await getApplicationDocumentsDirectory();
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
