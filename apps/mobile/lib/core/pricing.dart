import 'l10n.dart';
import 'license.dart';

/// 历史定价（2026-12-29 完全免费化后停用，仅保留以便恢复收费）：
/// 原 Pro 买断价国内小豆集市 ¥99.99、海外 Gumroad $19.99，
/// 与两个销售链接保持一致（2026-12-10 逐一核对过）。
/// 免费期间 buyoutShort 显示「免费」；恢复收费时把 License.allFree
/// 置 false，价格文案自动回到下面的历史价（改价只改这一处 +
/// 两个链接的后台）。
class Pricing {
  Pricing._();

  static const String domesticCny = '99.99';
  static const String overseasUsd = '19.99';

  /// 价格短文案：完全免费期间恒为「免费」；恢复收费后按界面语言
  /// 显示对应市场价（中文 ¥99.99，其余 $19.99）。
  static String get buyoutShort => License.allFree
      ? S.tr('免费')
      : (S.lang == 'zh' ? '¥$domesticCny' : '\$$overseasUsd');
}
