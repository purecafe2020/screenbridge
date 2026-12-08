import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';

/// 激活结果：区分"码无效""网络不通""设备数已满"，避免断网或超限时误判。
enum LicenseResult { ok, invalid, offline, limit, offlineActivated }

/// 授权码：个人免费 + 注册版（国内码 + Gumroad 码并存）。
///
/// - `SBPRO-...`：国内码（tools/gen_license.py 生成）。首次激活必须联网，
///   走服务端绑定设备（一码限 2 台）；验证通过后本地存凭证，断网也能用。
/// - Gumroad 码：国外全自动，联网调 Gumroad 验证接口，成功后本地缓存。
///
/// 诚实说明：
/// - 国内码的签名算法内置在 App，可被逆向——它是"划清边界 + 设备计数"的
///   诚实系统，不是密码学防伪。真正防转发靠服务端计数 + 发卡平台一码一卖。
/// - 设备标识存本地（卸载重装会变，算新设备）；如需释放名额，服务端 KV 可清。
class License {
  License._();

  static const String free = 'free';
  static const String pro = 'pro';

  static String current = free;
  static bool get isPro => current == pro;

  static bool get canAdvancedSource => isPro; // 平台/网盘解析
  static bool get canRemoveWatermark => isPro; // 去水印 / 自定义水印
  static bool get canScheduleRecord => isPro; // 定时录制（注册版）
  static bool sourceNeedsPro(int sourceIndex) => sourceIndex >= 1;

  // —— 国内码 ——
  static const String _prefix = 'SBPRO-';
  static const String _secret = 'screenbridge-commercial-2026';
  static const String _activationUrl =
      'https://screenbridge-license.weidongpei.workers.dev/activate';
  static const String _serverMark = 'SBSRV|'; // 服务端验证通过的本地凭证
  static const String _offlineMark = 'OFFLINE|'; // 离线激活凭证（国内网络不通时的兜底）
  static const String _deviceFile = '.sb_device';
  // —— 国外 Gumroad 码 ——
  static const String _gumroadProductId = 'cg_BBI7Hud0TXDLjurz2wg==';
  static const String _gumroadVerifyUrl =
      'https://api.gumroad.com/v2/licenses/verify';
  static const String _gumroadMark = 'GUMROAD_OK|';

  static Future<void> load() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final raw = File('${dir.path}${Platform.pathSeparator}.sb_license')
          .readAsStringSync()
          .trim();
      if (raw.startsWith(_gumroadMark)) {
        current = pro; // Gumroad 已联网验证过的缓存
      } else if (raw.startsWith(_serverMark)) {
        // 服务端验证过的凭证：本地再验签一次（防凭证被改/过期），断网也放行
        if (verify(raw.substring(_serverMark.length))) current = pro;
      } else if (raw.startsWith(_offlineMark)) {
        // 离线激活凭证：本地验签通过即放行（国内连不上服务器时的兜底）
        if (verify(raw.substring(_offlineMark.length))) current = pro;
      }
    } catch (_) {}
  }

  /// 激活：按码类型分流。
  static Future<LicenseResult> activate(String code) async {
    final cleaned = code.trim();
    if (cleaned.isEmpty) return LicenseResult.invalid;

    if (cleaned.startsWith(_prefix)) {
      // 国内码：先本地验签（快速拒绝伪造/过期，省一次联网），再服务端绑定设备
      if (!verify(cleaned)) return LicenseResult.invalid;
      final devId = await _deviceId();
      try {
        final res = await http
            .post(
              Uri.parse(_activationUrl),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'code': cleaned, 'deviceId': devId}),
            )
            .timeout(const Duration(seconds: 8));
        if (res.statusCode >= 500) {
          await _save('$_offlineMark$cleaned');
          current = pro;
          return LicenseResult.offlineActivated;
        }
        final body = jsonDecode(res.body);
        if (body['ok'] == true) {
          await _save('$_serverMark$cleaned');
          current = pro;
          return LicenseResult.ok;
        }
        if (body['reason'] == 'limit') return LicenseResult.limit;
        return LicenseResult.invalid;
      } on TimeoutException {
        // 国内网络连不上服务器：本地验签已通过，降级为离线激活，不挡用户
        await _save('$_offlineMark$cleaned');
        current = pro;
        return LicenseResult.offlineActivated;
      } on SocketException {
        await _save('$_offlineMark$cleaned');
        current = pro;
        return LicenseResult.offlineActivated;
      } catch (_) {
        await _save('$_offlineMark$cleaned');
        current = pro;
        return LicenseResult.offlineActivated;
      }
    }

    // Gumroad 码
    final result = await _verifyGumroad(cleaned);
    if (result == LicenseResult.ok) {
      await _save('$_gumroadMark$cleaned');
      current = pro;
    }
    return result;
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
      return LicenseResult.offline;
    }
  }

  /// 本地验签（供单测与生成工具对照；服务端用同一算法）。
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

  /// 设备标识：优先用原生 ANDROID_ID（卸载重装不变，正好绑定手机+平板两台）；
  /// 桌面版或原生取不到时退回本地持久化随机 ID。
  static Future<String> _deviceId() async {
    // 1) 原生 ANDROID_ID（Android 稳定；Windows 端 MethodChannel 无此方法会抛错）
    try {
      const channel = MethodChannel('io.screenbridge/adb');
      final native = await channel.invokeMethod<String>('deviceId');
      if (native != null && native.isNotEmpty) return 'AID-$native';
    } catch (_) {}
    // 2) 退回本地持久化随机 ID
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}$_deviceFile');
      if (f.existsSync()) {
        final v = f.readAsStringSync().trim();
        if (v.isNotEmpty) return v;
      }
      final id =
          '${DateTime.now().microsecondsSinceEpoch}-${Random().nextInt(1 << 30)}';
      await f.writeAsString(id);
      return id;
    } catch (_) {
      return 'fallback-${DateTime.now().microsecondsSinceEpoch}';
    }
  }

  static Future<void> _save(String value) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      await File('${dir.path}${Platform.pathSeparator}.sb_license')
          .writeAsString(value);
    } catch (_) {}
  }

  static String statusText() =>
      current == pro ? S.tr('商用许可已激活') : S.tr('个人免费版');
}
