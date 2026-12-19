import 'dart:convert';
import 'dart:io';

import 'app_data.dart';

/// 离线缓存：用户指定文件夹（默认应用文档 cache/），缓存解析到的
/// 媒体文件 + 索引，断网也能从「离线缓存」列表直接播放本地文件。
/// 索引存缓存文件夹内 .sb_cache_index.json，文件夹整体拷走索引跟随；
/// 指定路径存应用文档 .sb_cache_dir。缓存写入复用整文件下载管线
/// （合规确认/每日上限/合流合并都在 UI 下载入口统一把关）。
class CacheEntry {
  const CacheEntry({
    required this.key,
    required this.name,
    required this.fileName,
    this.sourceUrl = '',
    this.sizeBytes = 0,
    this.cachedAt = 0,
  });

  /// 身份键：sourceUrl|name（重解析直链会变，原始链接+集名才稳定），
  /// 无原始链接时用直链本身。
  final String key;
  final String name;

  /// 缓存文件夹内的文件名（相对名，文件夹可整体移动）。
  final String fileName;
  final String sourceUrl;
  final int sizeBytes;
  final int cachedAt; // epoch ms

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'file': fileName,
        if (sourceUrl.isNotEmpty) 'sourceUrl': sourceUrl,
        'size': sizeBytes,
        'at': cachedAt,
      };

  factory CacheEntry.fromJson(Map<String, dynamic> j) => CacheEntry(
        key: j['key'] as String? ?? '',
        name: j['name'] as String? ?? '',
        fileName: j['file'] as String? ?? '',
        sourceUrl: j['sourceUrl'] as String? ?? '',
        sizeBytes: (j['size'] as num?)?.toInt() ?? 0,
        cachedAt: (j['at'] as num?)?.toInt() ?? 0,
      );
}

/// 缓存身份键（纯函数）。
String cacheKeyFor({required String sourceUrl, required String name, required String url}) =>
    sourceUrl.isNotEmpty ? '$sourceUrl|$name' : url;

/// 插入/更新索引：同 key 去重、新条目置顶（纯函数）。
List<CacheEntry> upsertCacheEntry(List<CacheEntry> list, CacheEntry e) =>
    [e, ...list.where((x) => x.key != e.key)];

/// 按 key 查缓存（纯函数）。
CacheEntry? findCacheEntry(List<CacheEntry> list, String key) {
  for (final e in list) {
    if (e.key == key) return e;
  }
  return null;
}

class MediaCache {
  MediaCache._();

  static const String _dirFile = '.sb_cache_dir';
  static const String _indexFile = '.sb_cache_index.json';

  static String _customDir = '';
  static List<CacheEntry> items = const [];

  /// 是否已指定自定义缓存文件夹。
  static bool get isCustomDir => _customDir.isNotEmpty;

  static Future<Directory> cacheDir() async {
    if (_customDir.isNotEmpty) {
      final dir = Directory(_customDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    }
    final docs = await AppData.documents();
    final dir = Directory('${docs.path}${Platform.pathSeparator}cache');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  static Future<String> cacheDirPath() async => (await cacheDir()).path;

  static Future<void> load() async {
    try {
      final docs = await AppData.documents();
      final f = File('${docs.path}${Platform.pathSeparator}$_dirFile');
      if (f.existsSync()) _customDir = f.readAsStringSync().trim();
    } catch (_) {}
    await _loadIndex();
  }

  /// 指定缓存文件夹（用户自选）；索引随新文件夹重新加载，
  /// 旧文件夹文件不动。
  static Future<void> setCustomDir(String path) async {
    _customDir = path.trim();
    try {
      final docs = await AppData.documents();
      await File('${docs.path}${Platform.pathSeparator}$_dirFile')
          .writeAsString(_customDir);
    } catch (_) {}
    await _loadIndex();
  }

  static Future<void> useDefaultDir() => setCustomDir('');

  static Future<File> _index() async {
    final dir = await cacheDir();
    return File('${dir.path}${Platform.pathSeparator}$_indexFile');
  }

  static Future<void> _loadIndex() async {
    try {
      final f = await _index();
      if (!await f.exists()) {
        items = const [];
        return;
      }
      final raw = jsonDecode(await f.readAsString());
      if (raw is List) {
        final dir = await cacheDir();
        items = raw
            .whereType<Map<String, dynamic>>()
            .map(CacheEntry.fromJson)
            .where((e) =>
                e.key.isNotEmpty &&
                e.fileName.isNotEmpty &&
                File('${dir.path}${Platform.pathSeparator}${e.fileName}')
                    .existsSync())
            .toList();
      }
    } catch (_) {
      items = const [];
    }
  }

  static Future<void> _saveIndex() async {
    try {
      await (await _index())
          .writeAsString(jsonEncode(items.map((e) => e.toJson()).toList()));
    } catch (_) {}
  }

  /// 查某频道是否已缓存且文件还在；返回本地文件路径或 null。
  static Future<String?> localPathFor(String key) async {
    final e = findCacheEntry(items, key);
    if (e == null) return null;
    final dir = await cacheDir();
    final path = '${dir.path}${Platform.pathSeparator}${e.fileName}';
    return File(path).existsSync() ? path : null;
  }

  static bool isCached(String key) => findCacheEntry(items, key) != null;

  /// 下载完成登记入索引。
  static Future<void> register({
    required String key,
    required String name,
    required File file,
    String sourceUrl = '',
  }) async {
    items = upsertCacheEntry(
      items,
      CacheEntry(
        key: key,
        name: name,
        fileName: file.path.split(Platform.pathSeparator).last,
        sourceUrl: sourceUrl,
        sizeBytes: await file.length().catchError((_) => 0),
        cachedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await _saveIndex();
  }

  /// 删除一条缓存（文件+索引）。
  static Future<void> remove(String key) async {
    final e = findCacheEntry(items, key);
    if (e != null) {
      try {
        final dir = await cacheDir();
        final f = File('${dir.path}${Platform.pathSeparator}${e.fileName}');
        if (f.existsSync()) await f.delete();
      } catch (_) {}
    }
    items = items.where((x) => x.key != key).toList();
    await _saveIndex();
  }

  static int get totalBytes => items.fold(0, (a, e) => a + e.sizeBytes);
}
