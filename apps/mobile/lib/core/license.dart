import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'app_data.dart';

import 'l10n.dart';

/// 激活结果：区分"码无效""网络不通""设备数已满"，避免断网或超限时误判。
enum LicenseResult { ok, invalid, offline, limit, offlineActivated }

/// 授权码：2026-12-29 起完全免费化——全部功能解锁、无需授权码
/// （allFree 恒真门控）；授权/激活代码完整保留，改回收费只需把
/// allFree 置 false（原模式：个人免费 + 注册版，国内码 + Gumroad 码并存）。
///
/// - `SBPRO2-...`：现行国内码（tools/gen_license.py 生成，Ed25519 签名）。
///   私钥只存在于发卡机本地，App 与服务端只内嵌公钥验签，无法伪造。
///   首次激活联网走服务端绑定设备（一码限 2 台）；验签是真密码学验证，
///   因此断网时允许离线激活兜底。
/// - `SBPRO-...`：v1 旧码（过渡期）。其共享密钥曾随源码公开，已视为泄露：
///   App 不再内置密钥、不做本地验签、更不允许离线激活，只能联网由服务端
///   验签 + 设备计数放行；2027-06-01 起全面停用（_legacySunsetUtc）。
/// - Gumroad 码：国外全自动，联网调 Gumroad 验证接口，成功后本地缓存。
///
/// - 设备标识存本地（卸载重装会变，算新设备）；如需释放名额，服务端 KV 可清。
class License {
  License._();

  static const String free = 'free';
  static const String pro = 'pro';

  static String current = free;

  /// 完全免费开关（2026-12-29 决策）：true 时全部 Pro 门控恒真，
  /// 无需购买/授权；授权代码保留不删，恢复收费改回 false 即可。
  static const bool allFree = true;

  static bool get isPro => allFree || current == pro;

  static bool get canAdvancedSource => isPro; // 平台/网盘解析
  static bool get canRemoveWatermark => isPro; // 去水印 / 自定义水印
  static bool get canScheduleRecord => isPro; // 定时录制（注册版）
  static bool get canBackgroundPlay => isPro; // 熄屏/后台播放 + 睡眠定时
  static bool get canRelayStream => isPro; // 解析流转推（注册版，另需合规确认）
  static bool get canMagnet => isPro; // 磁力任务创建（注册版，防滥用；查看已有任务免费）
  static bool get canMergedDownload => isPro; // 合流双轨下载合并（注册版）
  static bool sourceNeedsPro(int sourceIndex) => sourceIndex >= 1;

  // —— 国内码 ——
  static const String _prefixV2 = 'SBPRO2-';
  static const String _prefixV1 = 'SBPRO-';
  // Ed25519 正式公钥（raw 32 字节，base64）。只能验签、不能签发，公开无妨。
  // 2026-12-09 由发卡人在本地用 tools/gen_license.py --gen-keypair 生成；
  // 对应私钥只存在于发卡人的机器上（tools/.sb_license_privkey.pem）。
  static const String _publicKeyB64 =
      '1aFhWvLT+JzOB3ngxAVHN4aUKeuBn4QSRALFn6pSG2U=';

  /// 测试专用：临时替换验签公钥（让单测继续用测试密钥签的码），
  /// 生产代码不要赋值。
  @visibleForTesting
  static String? publicKeyOverride;
  // v1 旧码全面停用时间（UTC）。此前仅允许联网服务端激活。
  static final int _legacySunsetUtc =
      DateTime.utc(2027, 6, 1).millisecondsSinceEpoch ~/ 1000;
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
      final raw = await _readLicenseWithMigration();
      if (raw.startsWith(_gumroadMark)) {
        current = pro; // Gumroad 已联网验证过的缓存
      } else if (raw.startsWith(_serverMark)) {
        // 服务端验证过的凭证：v2 本地再验签一次（防凭证被改/过期），断网也放行；
        // v1 凭证的完整性在激活时已由服务端确立，本地只查格式与过期（且受日落约束）
        final code = raw.substring(_serverMark.length);
        if (await verify(code)) {
          current = pro;
        } else if (isLegacy(code) &&
            !_legacySunsetPassed() &&
            _payloadNotExpired(code)) {
          current = pro;
        }
      } else if (raw.startsWith(_offlineMark)) {
        // 离线激活凭证：只有 v2（真 Ed25519 验签）才放行；
        // v1 离线凭证曾可伪造，一律作废，需联网重新激活
        if (await verify(raw.substring(_offlineMark.length))) current = pro;
      }
    } catch (_) {}
  }

  /// 读授权凭证；主目录没有时去备选目录找回（普通包↔便携包
  /// 升级换形态时凭证留在另一处，v0.28 便携包首跑即此问题），
  /// 找到后连同设备标识拷回主目录，之后不再依赖备选位置。
  static Future<String> _readLicenseWithMigration() async {
    final candidates = await AppData.documentsCandidates();
    for (final dir in candidates) {
      final f = File('${dir.path}${Platform.pathSeparator}.sb_license');
      if (!f.existsSync()) continue;
      final raw = f.readAsStringSync().trim();
      if (raw.isEmpty) continue;
      if (dir.path != candidates.first.path) {
        try {
          await candidates.first.create(recursive: true);
          await f.copy(
              '${candidates.first.path}${Platform.pathSeparator}.sb_license');
          final dev =
              File('${dir.path}${Platform.pathSeparator}$_deviceFile');
          if (dev.existsSync()) {
            await dev.copy(
                '${candidates.first.path}${Platform.pathSeparator}$_deviceFile');
          }
          debugPrint('[License] migrated from ${dir.path}');
        } catch (_) {}
      }
      return raw;
    }
    return '';
  }

  /// 激活：按码类型分流。
  static Future<LicenseResult> activate(String code) async {
    final cleaned = code.trim();
    if (cleaned.isEmpty) return LicenseResult.invalid;

    if (cleaned.startsWith(_prefixV2) || cleaned.startsWith(_prefixV1)) {
      final legacy = isLegacy(cleaned);
      if (legacy && _legacySunsetPassed()) return LicenseResult.invalid;
      // v2：先本地验签（快速拒绝伪造/过期，省一次联网），再服务端绑定设备。
      // v1：本地无法可信验签（密钥已泄露），直接交服务端裁决。
      if (!legacy && !await verify(cleaned)) return LicenseResult.invalid;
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
          // 服务端故障：v2 已通过真验签，可降级离线激活；v1 不行
          if (legacy) return LicenseResult.offline;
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
        if (legacy) return LicenseResult.offline;
        // v2 本地验签已通过，降级为离线激活，不挡用户
        await _save('$_offlineMark$cleaned');
        current = pro;
        return LicenseResult.offlineActivated;
      } on SocketException {
        if (legacy) return LicenseResult.offline;
        await _save('$_offlineMark$cleaned');
        current = pro;
        return LicenseResult.offlineActivated;
      } catch (_) {
        if (legacy) return LicenseResult.offline;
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

  /// 是否是 v1 旧码（SBPRO- 前缀但不是 SBPRO2-）。
  static bool isLegacy(String code) =>
      code.startsWith(_prefixV1) && !code.startsWith(_prefixV2);

  static bool _legacySunsetPassed() =>
      DateTime.now().millisecondsSinceEpoch ~/ 1000 > _legacySunsetUtc;

  /// 解码任一版本码的 payload 并检查过期（不验签，供 v1 凭证本地完整性检查）。
  static bool _payloadNotExpired(String code) {
    try {
      final body = code.substring(
          code.startsWith(_prefixV2) ? _prefixV2.length : _prefixV1.length);
      final dot = body.lastIndexOf('.');
      if (dot <= 0) return false;
      var padded = body.substring(0, dot);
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
      return true;
    } catch (_) {
      return false;
    }
  }

  static List<int>? _b64UrlDecode(String s) {
    try {
      var padded = s;
      while (padded.length % 4 != 0) {
        padded += '=';
      }
      return base64Url.decode(padded);
    } catch (_) {
      return null;
    }
  }

  /// 本地验签：仅 v2（Ed25519）可在本地可信验证；v1 一律返回 false，
  /// 其裁决权在服务端（见 activate 的 legacy 分支）。
  static Future<bool> verify(String code) async {
    if (!code.startsWith(_prefixV2)) return false;
    final body = code.substring(_prefixV2.length);
    final dot = body.lastIndexOf('.');
    if (dot <= 0) return false;
    final payload = body.substring(0, dot);
    final sigBytes = _b64UrlDecode(body.substring(dot + 1));
    if (sigBytes == null || sigBytes.length != 64) return false;
    try {
      final algo = Ed25519();
      final publicKey = SimplePublicKey(
        base64.decode(publicKeyOverride ?? _publicKeyB64),
        type: KeyPairType.ed25519,
      );
      final ok = await algo.verify(
        utf8.encode(payload),
        signature: Signature(sigBytes, publicKey: publicKey),
      );
      if (!ok) return false;
    } catch (_) {
      return false;
    }
    return _payloadNotExpired(code);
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
      final dir = await AppData.documents();
      final f = File('${dir.path}${Platform.pathSeparator}$_deviceFile');
      // 备选目录（普通包↔便携包）里的旧设备标识优先找回，
      // 同机换包形态不算新设备、不多占激活名额。
      for (final cand in await AppData.documentsCandidates()) {
        final cf =
            File('${cand.path}${Platform.pathSeparator}$_deviceFile');
        if (!cf.existsSync()) continue;
        final v = cf.readAsStringSync().trim();
        if (v.isEmpty) continue;
        if (cand.path != dir.path) {
          try { await cf.copy(f.path); } catch (_) {}
        }
        return v;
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
      final dir = await AppData.documents();
      await File('${dir.path}${Platform.pathSeparator}.sb_license')
          .writeAsString(value);
    } catch (_) {}
  }

  static String statusText() => allFree
      ? S.tr('当前完全免费，无需授权')
      : (current == pro ? S.tr('商用许可已激活') : S.tr('个人免费版'));
}
