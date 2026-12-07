import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 源流地址历史：解析成功的地址自动留存，下次点一下就填回，不用每次粘贴。
/// 免费版与注册版都可用（基础体验，不收费）。
/// 本地存储、不联网、不上传。
class UrlHistory {
  UrlHistory._();

  static const String _file = '.sb_url_history.json';
  static const int _max = 50;
  static List<String> _items = const [];

  static List<String> get items => List.unmodifiable(_items);

  static Future<void> load() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}$_file');
      if (!f.existsSync()) return;
      final data = jsonDecode(f.readAsStringSync());
      if (data is List) {
        _items = data.whereType<String>().where((s) => s.trim().isNotEmpty).toList();
        if (_items.length > _max) _items = _items.sublist(0, _max);
      }
    } catch (_) {}
  }

  /// 解析成功时调用：新地址置顶，去重，最多 50 条。
  static Future<void> add(String url) async {
    final u = url.trim();
    if (u.isEmpty) return;
    _items = [u, ..._items.where((e) => e != u)].take(_max).toList();
    await _persist();
  }

  static Future<void> remove(String url) async {
    _items = _items.where((e) => e != url).toList();
    await _persist();
  }

  static Future<void> clear() async {
    _items = const [];
    await _persist();
  }

  static Future<void> _persist() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}$_file');
      await f.writeAsString(jsonEncode(_items));
    } catch (_) {}
  }
}
