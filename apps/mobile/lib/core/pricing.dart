import 'l10n.dart';

/// Pro 买断价：与两个销售链接保持一致（2026-12-10 逐一核对过）——
/// 国内小豆集市 ¥99.99（Karan 定价）、海外 Gumroad $19.99。
/// App 内所有价格文案都从这里取；以后改价只改这一处 + 两个链接的后台，
/// 避免 App、帖子、链接三处对不上。
class Pricing {
  Pricing._();

  static const String domesticCny = '99.99';
  static const String overseasUsd = '19.99';

  /// 按界面语言显示对应市场的价格：中文界面 → 国内价 ¥99.99，
  /// 其余语言（en，以及未来的 ja/ko 等）→ 海外价 $19.99
  /// （与双轨销售链接一一对应；日/韩暂无本地定价，统一走 Gumroad 美元价）。
  static String get buyoutShort =>
      S.lang == 'zh' ? '¥$domesticCny' : '\$$overseasUsd';
}
