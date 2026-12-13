import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';
import 'magnet_client.dart' show MagnetFile, MagnetTask, isMagnetMediaFile;
import 'torrent_engine.dart';

/// 本机磁力服务：内置 libtorrent 引擎的任务持久化、边下边播流
/// 服务器、做种上限、存储占用与前台服务保活。
///
/// 零配置是默认路线；网关+qBittorrent（magnet_client.dart）只在
/// 用户已配置解析网关且网关磁力可用时作为「服务器下载（高级）」
/// 出现。文件只落本机应用目录，只处理用户自己粘贴的链接。
class MagnetLocal {
  MagnetLocal._();

  static TorrentEngine engine = FfiTorrentEngine();

  static Directory? _downloadDir;
  static Directory? _resumeDir;
  static bool _started = false;

  /// 已登记任务：磁力链接原文（重启后按原顺序重加，引擎 id 序列
  /// 与断点文件对齐）+ 完成时间（做种 24h 上限计时）。
  static final List<_Record> _records = [];

  static bool get available => engine.available;
  static String get unavailableReason => engine.unavailableReason;
  static String get downloadDirPath => _downloadDir?.path ?? '';

  static Future<File> _recordsFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}.sb_magnet_tasks.json');
  }

  /// 启动引擎并恢复任务（幂等）。引擎缺失时静默降级，UI 读
  /// [available]/[unavailableReason] 如实提示。
  static Future<void> ensureStarted() async {
    if (_started) return;
    _started = true;
    try {
      final docs = await getApplicationDocumentsDirectory();
      _downloadDir = Directory(
          '${docs.path}${Platform.pathSeparator}magnet_downloads');
      _resumeDir =
          Directory('${docs.path}${Platform.pathSeparator}magnet_resume');
      await _downloadDir!.create(recursive: true);
      await _resumeDir!.create(recursive: true);
      await engine.init(_downloadDir!.path, _resumeDir!.path);
      if (!engine.available) return;
      await _loadRecords();
      for (final r in _records) {
        try {
          r.id = engine.addMagnet(r.magnet);
          if (!r.paused) engine.resume(r.id);
        } catch (_) {
          // 单条坏链接不拖垮其余任务
        }
      }
      _syncForegroundService();
    } catch (_) {
      // 启动失败不崩 App；available/unavailableReason 给 UI
    }
  }

  static Future<void> _loadRecords() async {
    _records.clear();
    try {
      final f = await _recordsFile();
      if (!await f.exists()) return;
      final obj = jsonDecode(await f.readAsString());
      if (obj is List) {
        for (final e in obj.whereType<Map<String, dynamic>>()) {
          _records.add(_Record.fromJson(e));
        }
      }
    } catch (_) {}
  }

  static Future<void> _saveRecords() async {
    try {
      final f = await _recordsFile();
      await f.writeAsString(
          jsonEncode(_records.map((r) => r.toJson()).toList()));
    } catch (_) {}
  }

  /// 添加任务（调用方先做 Pro 门控与合规确认）。返回引擎 id。
  static Future<int> add(String magnet) async {
    await ensureStarted();
    if (!engine.available) throw StateError(engine.unavailableReason);
    final id = engine.addMagnet(magnet);
    if (!_records.any((r) => r.magnet == magnet)) {
      _records.add(_Record(magnet: magnet, id: id, paused: true));
      await _saveRecords();
    }
    return id;
  }

  static List<MagnetTask> list() {
    if (!engine.available) return const [];
    final tasks = engine.list();
    _enforceSeedingLimits(tasks);
    return tasks;
  }

  /// 做种上限：分享率 1.0 或完成後 24 小时先到为准，达到自动暂停。
  static void _enforceSeedingLimits(List<MagnetTask> tasks) {
    var dirty = false;
    for (final t in tasks) {
      final r = _records.where((e) => '${e.id}' == t.hash).firstOrNull;
      if (r == null) continue;
      if (t.isComplete && r.completedAt == null) {
        r.completedAt = DateTime.now();
        dirty = true;
      }
      if (t.isComplete &&
          !r.paused &&
          seedingLimitReached(
            ratio: t.ratio,
            seedingTime: r.completedAt == null
                ? Duration.zero
                : DateTime.now().difference(r.completedAt!),
          )) {
        r.paused = true;
        engine.pause(r.id);
        dirty = true;
      }
    }
    if (dirty) _saveRecords();
    _syncForegroundService(tasks: tasks);
  }

  static ({bool ready, List<MagnetFile> files}) files(int id) =>
      engine.files(id);

  static Future<void> applySelection(int id, List<bool> selected) async {
    engine.setFilePriorities(id, selected);
    engine.resume(id);
    final r = _records.where((e) => e.id == id).firstOrNull;
    if (r != null) {
      r.paused = false;
      await _saveRecords();
    }
    _syncForegroundService();
  }

  static Future<void> pause(int id) async {
    engine.pause(id);
    final r = _records.where((e) => e.id == id).firstOrNull;
    if (r != null) {
      r.paused = true;
      await _saveRecords();
    }
    _syncForegroundService();
  }

  static Future<void> resume(int id) async {
    engine.resume(id);
    final r = _records.where((e) => e.id == id).firstOrNull;
    if (r != null) {
      r.paused = false;
      await _saveRecords();
    }
    _syncForegroundService();
  }

  static Future<void> remove(int id, {required bool deleteFiles}) async {
    engine.remove(id, deleteFiles: deleteFiles);
    _records.removeWhere((r) => r.id == id);
    await _saveRecords();
    _syncForegroundService();
  }

  /// 已完成媒体文件（媒体库）：扫下载目录，只列媒体/字幕。
  static Future<List<LocalLibraryFile>> library() async {
    final dir = _downloadDir;
    if (dir == null || !await dir.exists()) return const [];
    final out = <LocalLibraryFile>[];
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final name = e.path.split(Platform.pathSeparator).last;
      if (!isMagnetMediaFile(name)) continue;
      final stat = await e.stat();
      out.add(LocalLibraryFile(
          name: name, path: e.path, size: stat.size, mtime: stat.modified));
    }
    out.sort((a, b) => b.mtime.compareTo(a.mtime));
    return out;
  }

  /// 下载目录占用（配额展示；清理靠删任务/删文件，不设假上限）。
  static Future<int> usedBytes() async {
    final dir = _downloadDir;
    if (dir == null || !await dir.exists()) return 0;
    var total = 0;
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is File) total += await e.length();
    }
    return total;
  }

  // —— 边下边播流服务器（127.0.0.1，Range，piece 等待）——

  static HttpServer? _server;

  /// 为任务文件生成本机流地址：播放器 seek 到哪，引擎优先下哪；
  /// 未到齐的区间请求会等 piece 到齐再放行（上限 120 秒，超时
  /// 如实 503，播放器可重试），绝不喂未下载的零填充数据。
  static Future<String> streamUrl(int id, MagnetFile file) async {
    await ensureStarted();
    _server ??= await _startServer();
    final port = _server!.port;
    final name = Uri.encodeComponent(file.name.split('/').last);
    return 'http://127.0.0.1:$port/stream/$id/${file.index}/$name';
  }

  static Future<HttpServer> _startServer() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      try {
        await _serve(req);
      } catch (_) {
        try {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        } catch (_) {}
      }
    });
    return server;
  }

  static Future<void> _serve(HttpRequest req) async {
    final parts = req.uri.pathSegments;
    if (parts.length < 3 || parts[0] != 'stream') {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final id = int.tryParse(parts[1]) ?? -1;
    final fileIndex = int.tryParse(parts[2]) ?? -1;
    final files = engine.files(id);
    final file = files.files.where((f) => f.index == fileIndex).firstOrNull;
    final path = engine.filePath(id, fileIndex);
    if (file == null || path.isEmpty) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final range = parseHttpRange(req.headers.value('range'), file.size);
    final start = range.start;
    final end = range.end; // 含
    final length = end - start + 1;

    // 优先下载请求区间（再多带一段预读），等到齐再放行。
    engine.prioritizeRange(id, fileIndex, start, length + 4 * 1024 * 1024);
    final deadline = DateTime.now().add(const Duration(seconds: 120));
    while (!engine.rangeComplete(id, fileIndex, start, length)) {
      if (DateTime.now().isAfter(deadline)) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        req.response.headers.set('Retry-After', '5');
        await req.response.close();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    final raf = await File(path).open();
    try {
      await raf.setPosition(start);
      req.response.statusCode =
          range.isPartial ? HttpStatus.partialContent : HttpStatus.ok;
      req.response.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..set(HttpHeaders.contentTypeHeader, _mimeFor(file.name))
        ..contentLength = length;
      if (range.isPartial) {
        req.response.headers.set(HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${file.size}');
      }
      if (req.method == 'HEAD') {
        await req.response.close();
        return;
      }
      var remaining = length;
      while (remaining > 0) {
        final chunk = await raf.read(remaining > 262144 ? 262144 : remaining);
        if (chunk.isEmpty) break;
        req.response.add(chunk);
        remaining -= chunk.length;
      }
      await req.response.close();
    } finally {
      await raf.close();
    }
  }

  static String _mimeFor(String name) {
    final ext = name.split('.').last.toLowerCase();
    return switch (ext) {
      'mp4' || 'm4v' => 'video/mp4',
      'mkv' => 'video/x-matroska',
      'webm' => 'video/webm',
      'mov' => 'video/quicktime',
      'ts' => 'video/mp2t',
      'mp3' => 'audio/mpeg',
      'flac' => 'audio/flac',
      'm4a' || 'aac' => 'audio/mp4',
      'ogg' || 'opus' => 'audio/ogg',
      _ => 'application/octet-stream',
    };
  }

  // —— Android 前台服务保活（下载/做种中）——

  static const MethodChannel _fgsChannel =
      MethodChannel('io.screenbridge/magnet_fgs');
  static bool _fgsOn = false;

  static void _syncForegroundService({List<MagnetTask>? tasks}) {
    if (!Platform.isAndroid) return;
    final active = (tasks ?? engine.list()).any(
        (t) => !t.isPaused && t.state != 'error');
    if (active == _fgsOn) return;
    _fgsOn = active;
    _fgsChannel
        .invokeMethod(active ? 'start' : 'stop', {
          'title': S.tr('磁力下载中'),
          'text': S.tr('ScreenBridge 正在下载你添加的磁力任务'),
        })
        .catchError((_) => null);
  }
}

class _Record {
  _Record({required this.magnet, required this.id, required this.paused});
  final String magnet;
  int id;
  bool paused;
  DateTime? completedAt;

  Map<String, dynamic> toJson() => {
        'magnet': magnet,
        'paused': paused,
        if (completedAt != null)
          'completedAt': completedAt!.toIso8601String(),
      };

  factory _Record.fromJson(Map<String, dynamic> j) => _Record(
        magnet: j['magnet'] as String? ?? '',
        id: 0,
        paused: j['paused'] == true,
      )..completedAt = DateTime.tryParse(j['completedAt'] as String? ?? '');
}

class LocalLibraryFile {
  const LocalLibraryFile({
    required this.name,
    required this.path,
    required this.size,
    required this.mtime,
  });
  final String name;
  final String path;
  final int size;
  final DateTime mtime;
}

/// HTTP Range 解析（纯函数可单测）：无/非法 Range 返回全量；
/// 后缀区间 bytes=-N、开放区间 bytes=N- 均支持，越界钳制。
({int start, int end, bool isPartial}) parseHttpRange(
    String? header, int size) {
  if (size <= 0) return (start: 0, end: -1, isPartial: false);
  if (header == null) return (start: 0, end: size - 1, isPartial: false);
  final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
  if (m == null) return (start: 0, end: size - 1, isPartial: false);
  final a = m.group(1)!;
  final b = m.group(2)!;
  if (a.isEmpty && b.isEmpty) {
    return (start: 0, end: size - 1, isPartial: false);
  }
  if (a.isEmpty) {
    final n = int.parse(b);
    if (n <= 0) return (start: 0, end: size - 1, isPartial: false);
    return (
      start: n >= size ? 0 : size - n,
      end: size - 1,
      isPartial: true
    );
  }
  final start = int.parse(a);
  if (start >= size) return (start: size - 1, end: size - 1, isPartial: true);
  var end = b.isEmpty ? size - 1 : int.parse(b);
  if (end >= size) end = size - 1;
  if (end < start) end = start;
  return (start: start, end: end, isPartial: true);
}
