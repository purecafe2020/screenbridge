import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';

/// 激活结果：区分"码无效"和"网络不通"，避免断网时误告诉用户码错了。
enum LicenseResult { ok, invalid, offline }

/// 授权码：个人免费 + 注册版（两种码并存）。
///
/// - `SBPRO-...`：国内半自动码，离线验签（tools/gen_license.py 生成）。
/// - Gumroad 码：国外全自动，付款后平台发码，联网调 Gumroad 验证接口。
///
/// 诚实说明：
/// - 离线码是"防君子"级别，密钥内置、可被逆向；作用是划清边界+给凭证。
/// - Gumroad 码以平台为准（能查退款），但验证成功后本地缓存，
///   断网时用缓存激活——因此退款检测只在联网那次生效。
class License {
  License._();

  static const String free = 'free';
  static const String pro = 'pro';

  static String current = free;
  static bool get isPro => current == pro;

  static bool get canAdvancedSource => isPro; // 平台/网盘解析
  static bool get canRemoveWatermark => isPro; // 去水印 / 自定义水印
  static bool sourceNeedsPro(int sourceIndex) => sourceIndex >= 1;

  // —— 国内离线码 ——
  static const String _prefix = 'SBPRO-';
  static const String _secret = 'screenbridge-commercial-2026';
  // —— 国外 Gumroad 码 ——
  static const String _gumroadProductId = 'kyG79_1ZFfEbowWfGg==';
  static const String _gumroadVerifyUrl =
      'https://api.gumroad.com/v2/licenses/verify';
  // 本地缓存标记：Gumroad 码联网验证通过后存这个前缀 + 原码
  static const String _gumroadMark = 'GUMROAD_OK|';

  static Future<void> load() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final raw = File('${dir.path}${Platform.pathSeparator}.sb_license')
          .readAsStringSync()
          .trim();
      if (raw.startsWith(_gumroadMark)) {
        current = pro; // 已联网验证过的缓存
      } else if (verify(raw)) {
        current = pro;
      }
    } catch (_) {}
  }

  /// 激活：按码类型分流。返回 ok / invalid / offline。
  static Future<LicenseResult> activate(String code) async {
    final cleaned = code.trim();
    if (cleaned.isEmpty) return LicenseResult.invalid;

    late final String toStore;
    bool valid;
    if (cleaned.startsWith(_prefix)) {
      valid = verify(cleaned);
      toStore = cleaned;
    } else {
      final result = await _verifyGumroad(cleaned);
      if (result == LicenseResult.offline) return LicenseResult.offline;
      if (result == LicenseResult.invalid) return LicenseResult.invalid;
      valid = true;
      toStore = '$_gumroadMark$cleaned';
    }
    if (!valid) return LicenseResult.invalid;

    try {
      final dir = await getApplicationDocumentsDirectory();
      await File('${dir.path}${Platform.pathSeparator}.sb_license')
          .writeAsString(toStore);
      current = pro;
      return LicenseResult.ok;
    } catch (_) {
      return LicenseResult.invalid;
    }
  }

  /// 调 Gumroad 验证接口。网络错误 → offline；码无效/退款 → invalid。
  static Future<LicenseResult> _verifyGumroad(String key) async {
    try {
      final res = await http
          .post(
            Uri.parse(_gumroadVerifyUrl),
            headers: {'Content-Type': 'application/x-www-form-urlencoded'},
            body: {
              'product_id': _gumroadProductId,
              'license_key': key,
              'increment_uses_count': 'false',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode >= 500) return LicenseResult.offline;
      final body = jsonDecode(res.body);
      if (body['success'] != true) return LicenseResult.invalid;
      final purchase = body['purchase'];
      if (purchase is Map && purchase['refunded'] == true) {
        return LicenseResult.invalid; // 已退款
      }
      return LicenseResult.ok;
    } on TimeoutException {
      return LicenseResult.offline;
    } on SocketException {
      return LicenseResult.offline;
    } catch (_) {
      return LicenseResult.offline; // 解析失败等一律不冤枉用户说码错
    }
  }

  /// 国内离线码验证（供单测与生成工具对照）。
  static bool verify(String code) {
    if (!code.startsWith(_prefix)) return false;
    final body = code.substring(_prefix.length);
    final dot = body.lastIndexOf('.');
    if (dot <= 0) return false;
    final payload = body.substring(0, dot);
    final sig = body.substring(dot + 1);
    if (sig != _sign(payload)) return false;
    try {
      var padded = payload;
      while (padded.length % 4 != 0) {
        padded += '=';
      }
      final json = jsonDecode(utf8.decode(base64Url.decode(padded)));
      final exp = json['exp'];
      if (exp is int &&
          exp > 0 &&
          DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp) {
        return false;
      }
    } catch (_) {
      return false;
    }
    return true;
  }

  static String signForGenerate(String payloadBase64) => _sign(payloadBase64);

  static String _sign(String input) {
    var h = 5381;
    final s = '$input$_secret';
    for (final c in s.codeUnits) {
      h = ((h << 5) + h + c) & 0x7fffffff;
    }
    return h.toRadixString(36);
  }

  static String statusText() =>
      current == pro ? S.tr('商用许可已激活') : S.tr('个人免费版');
}
