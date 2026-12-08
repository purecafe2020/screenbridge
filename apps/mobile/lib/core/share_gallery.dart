import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

/// 作品墙：记录每次"分享过什么"。只存极小缩略图 + 时间 + 来源，
/// 不存原图/原视频（那是分享后按设置项决定删或留的，见 keepLocal）。
///
/// 理念：分享出去即存到平台，本地只留索引，不占空间。
class ShareGallery {
  ShareGallery._();

  static const String _indexFile = '.sb_share_index.json';
  static const String _thumbDir = 'sb_share_thumbs';
  static const int _max = 100;
  static const String keepLocalKey = '.sb_keep_after_share';

  /// 分享后是否保留本地原文件：默认 false（删除），用户可在设置里开启。
  static bool _keepLocal = false;
  static bool get keepLocal => _keepLocal;

  static List<Map<String, dynamic>> _items = const [];
  static List<Map<String, dynamic>> get items => List.unmodifiable(_items);

  static Future<void> load() async {
    await _ensureDir();
    try {
      final f = File('${await _dir()}${Platform.pathSeparator}$_indexFile');
      if (f.existsSync()) {
        final list = jsonDecode(f.readAsStringSync()) as List<dynamic>;
        _items = list.cast<Map<String, dynamic>>();
      }
    } catch (_) {}
    try {
      final f = File('${await _dir()}${Platform.pathSeparator}$keepLocalKey');
      if (f.existsSync()) _keepLocal = f.readAsStringSync().trim() == '1';
    } catch (_) {}
  }

  static Future<void> setKeepLocal(bool value) async {
    _keepLocal = value;
    try {
      final f = File('${await _dir()}${Platform.pathSeparator}$keepLocalKey');
      await f.writeAsString(value ? '1' : '0');
    } catch (_) {}
  }

  /// 记录一次分享：生成极小缩略图（宽 200）存本地，写索引。
  /// [source] 如 '直连截图' / '源流录像'；[isVideo] 决定是否从首帧生成。
  static Future<void> add({
    required Uint8List thumbSource,
    required String source,
    required bool isVideo,
    String channel = '',
  }) async {
    try {
      final thumb = await _tinyThumb(thumbSource);
      final name = 'thumb_${DateTime.now().millisecondsSinceEpoch}.png';
      final file = File('${await _thumbDirPath()}${Platform.pathSeparator}$name');
      await file.writeAsBytes(thumb);
      final entry = <String, dynamic>{
        'thumb': name,
        'source': source,
        'channel': channel,
        'video': isVideo,
        'time': DateTime.now().millisecondsSinceEpoch,
      };
      _items = [entry, ..._items];
      if (_items.length > _max) {
        // 删掉超出部分的缩略图文件
        for (final old in _items.skip(_max)) {
          _safeDelete('${await _thumbDirPath()}${Platform.pathSeparator}${old['thumb']}');
        }
        _items = _items.take(_max).toList();
      }
      await _saveIndex();
    } catch (_) {}
  }

  static Future<void> removeAt(int index) async {
    if (index < 0 || index >= _items.length) return;
    final entry = _items[index];
    _safeDelete('${await _thumbDirPath()}${Platform.pathSeparator}${entry['thumb']}');
    _items = List<Map<String, dynamic>>.from(_items)..removeAt(index);
    await _saveIndex();
  }

  static Future<void> clear() async {
    for (final e in _items) {
      _safeDelete('${await _thumbDirPath()}${Platform.pathSeparator}${e['thumb']}');
    }
    _items = const [];
    await _saveIndex();
  }

  /// 取某条缩略图文件（供 UI 显示）。
  static Future<File?> thumbFile(int index) async {
    if (index < 0 || index >= _items.length) return null;
    final f = File('${await _thumbDirPath()}${Platform.pathSeparator}${_items[index]['thumb']}');
    return f.existsSync() ? f : null;
  }

  // —— 内部 ——

  static Future<Directory> _dir() async {
    final d = await getApplicationDocumentsDirectory();
    return d;
  }

  static Future<String> _thumbDirPath() async =>
      '${(await _dir()).path}${Platform.pathSeparator}$_thumbDir';

  static Future<void> _ensureDir() async {
    final dir = Directory(await _thumbDirPath());
    if (!dir.existsSync()) await dir.create(recursive: true);
  }

  static Future<void> _saveIndex() async {
    final f = File('${await _dir()}${Platform.pathSeparator}$_indexFile');
    await f.writeAsString(jsonEncode(_items));
  }

  static void _safeDelete(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// 生成宽 200 的极小 PNG 缩略图（几十 KB，不占空间）。
  static Future<Uint8List> _tinyThumb(Uint8List src) async {
    final codec = await ui.instantiateImageCodec(src);
    final frame = await codec.getNextFrame();
    final img = frame.image;
    const w = 200.0;
    final h = img.height * (w / img.width);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      img,
      Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
      Rect.fromLTWH(0, 0, w, h),
      Paint()..filterQuality = FilterQuality.medium,
    );
    final pic = recorder.endRecording();
    final out = await pic.toImage(w.toInt(), h.toInt());
    final bd = await out.toByteData(format: ui.ImageByteFormat.png);
    return bd!.buffer.asUint8List();
  }
}
