import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 个人资料：昵称 + 签名。入口在主页右上角「我的」。
///
/// 用途：分享卡片的页脚署名用用户自己的名字，而不是默认打产品名——
/// 用户愿意分享的是自己的内容，不是替产品打广告。未设置时卡片页脚
/// 只显示日期，不硬塞任何名字。
class Profile {
  Profile._();

  static const String _file = '.sb_profile';
  static String displayName = '';
  static String signature = '';

  static bool get hasName => displayName.trim().isNotEmpty;

  /// 纯编解码（可测）。
  static String encode(String name, String sig) =>
      jsonEncode({'name': name, 'sig': sig});

  static (String, String) decode(String raw) {
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      return ((m['name'] as String?) ?? '', (m['sig'] as String?) ?? '');
    } catch (_) {
      return ('', '');
    }
  }

  static Future<File> _f() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}$_file');
  }

  static Future<void> load() async {
    try {
      final f = await _f();
      if (!f.existsSync()) return;
      final (n, s) = decode(await f.readAsString());
      displayName = n;
      signature = s;
    } catch (_) {}
  }

  static Future<void> save(String name, String sig) async {
    displayName = name.trim();
    signature = sig.trim();
    try {
      await (await _f()).writeAsString(encode(displayName, signature));
    } catch (_) {}
  }
}
