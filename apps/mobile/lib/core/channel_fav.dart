import 'dart:convert';
import 'dart:io';

import 'app_data.dart';

import 'hls_recorder.dart';

/// 频道收藏：本地存「年级|题干」式的唯一键（这里用 name|url），
/// 避免同名频道冲突。免费版可用。
class ChannelFav {
  ChannelFav._();

  static const String _file = '.sb_channel_fav.json';
  static Set<String> _keys = const {};
  static Set<String> get keys => Set.unmodifiable(_keys);

  static String keyOf(StreamChannel c) =>
      '${c.name}|${c.isPending ? c.pendingSourceUrl : c.url}';

  static Future<void> load() async {
    try {
      final d = await AppData.documents();
      final f = File('${d.path}${Platform.pathSeparator}$_file');
      if (f.existsSync()) {
        final list = jsonDecode(f.readAsStringSync()) as List<dynamic>;
        _keys = list.cast<String>().toSet();
      }
    } catch (_) {}
  }

  static bool has(StreamChannel c) => _keys.contains(keyOf(c));

  static Future<void> toggle(StreamChannel c) async {
    final k = keyOf(c);
    _keys = Set<String>.from(_keys);
    if (_keys.contains(k)) {
      _keys.remove(k);
    } else {
      _keys.add(k);
    }
    await _save();
  }

  static Future<void> removeKey(String k) async {
    _keys = Set<String>.from(_keys)..remove(k);
    await _save();
  }

  static Future<void> clear() async {
    _keys = const {};
    await _save();
  }

  static Future<void> _save() async {
    try {
      final d = await AppData.documents();
      final f = File('${d.path}${Platform.pathSeparator}$_file');
      await f.writeAsString(jsonEncode(_keys.toList()));
    } catch (_) {}
  }
}
