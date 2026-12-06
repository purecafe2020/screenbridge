import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'l10n.dart';

/// 授权码：个人版（默认，功能全开） vs 商用版（需授权码）。
///
/// 设计取舍（诚实说明）：
/// - App 本体不锁功能，个人可免费用全部能力——符合"GitHub 个人免费"。
/// - 商用授权码用于"标识与凭证"，离线验签，不联网、不绑设备。
/// - 验签是"防君子"级别：离线客户端无法做到密码学级防伪（公钥和逻辑
///   都能被逆向）。真正要严格，需服务端签发+联网校验。这里以"清楚边界、
///   给付费用户可见凭证"为目标，不做虚假的安全承诺。
class License {
  License._();

  static const String free = 'free';
  static const String pro = 'pro';

  /// 当前授权类型（启动加载）。
  static String current = free;

  /// 是否注册版。
  static bool get isPro => current == pro;

  /// 功能闸门：只有这两项需要注册版，其余（直连截图/录屏、M3U 解析、
  /// 默认水印、预览、分享）个人免费版全部可用。
  ///
  /// 免费版能"看到"高级入口，点了弹升级引导（不是硬隐藏），
  /// 这样用户知道有这个能力、也知道怎么解锁。
  static bool get canAdvancedSource => isPro; // 流媒体平台 / 网盘解析
  static bool get canRemoveWatermark => isPro; // 去水印 / 自定义水印

  /// 某个来源索引是否需要注册版（0=M3U 免费，1=平台 2=网盘需注册）。
  static bool sourceNeedsPro(int sourceIndex) => sourceIndex >= 1;

  /// 授权码里的签名段（demo 用固定校验；真实发布换成非对称签名）。
  /// 授权码格式：SBPRO-<payloadBase64>.<sig>
  static const String _prefix = 'SBPRO-';
  static const String _secret = 'screenbridge-commercial-2026';

  static Future<void> load() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}.sb_license');
      if (!f.existsSync()) return;
      final raw = f.readAsStringSync().trim();
      if (verify(raw)) current = pro;
    } catch (_) {}
  }

  /// 校验并保存授权码。返回是否成功。
  static Future<bool> activate(String code) async {
    final cleaned = code.trim();
    if (!verify(cleaned)) return false;
    try {
      final dir = await getApplicationDocumentsDirectory();
      await File('${dir.path}${Platform.pathSeparator}.sb_license')
          .writeAsString(cleaned);
      current = pro;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 公开验证：供单测与生成工具对照（生成工具必须和这里算法一致）。
  static bool verify(String code) {
    if (!code.startsWith(_prefix)) return false;
    final body = code.substring(_prefix.length);
    final dot = body.lastIndexOf('.');
    if (dot <= 0) return false;
    final payload = body.substring(0, dot);
    final sig = body.substring(dot + 1);
    final expect = _sign(payload);
    if (sig != expect) return false;
    // payload 里约定含到期时间戳（秒），过期则失效
    try {
      // 生成工具去掉了 base64 padding；Dart 解码需要补齐到 4 的倍数。
      var padded = payload;
      while (padded.length % 4 != 0) { padded += '='; }
      final json = jsonDecode(utf8.decode(base64Url.decode(padded)));
      final exp = json['exp'];
      if (exp is int && exp > 0 && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp) {
        return false;
      }
    } catch (_) {
      return false;
    }
    return true;
  }

  /// 供发授权码时生成签名用的同一套算法（离线工具）。
  static String signForGenerate(String payloadBase64) => _sign(payloadBase64);

  static String _sign(String input) {
    // 简单可复现的哈希（非密码学安全，见类注释）。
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
