import 'package:flutter/material.dart';

import '../core/l10n.dart';

/// Windows 登录页「登录完成」弱校验（2026-12-23 全平台
/// 登录审计）：误点不直接落登录标记——假标记会让解析
/// 跳过后端优先、误报「已登录」，反而更难成功（地区
/// 平台页 2026-12-22 已有此校验，现统一到 YouTube /
/// 腾讯元宝 / 地区平台三处 Windows 登录页；Android
/// 原生登录页在 WebLoginActivity 里做同样的确认）。
/// 返回 true 表示用户确认已登录成功。
Future<bool> confirmLoginDone(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(S.tr('确认登录成功？')),
      content: Text(S.tr('请确认已在官方页面用自己的账号登录成功（页面能看到你的账号/头像）。还没登录就取消，继续登录。')),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(S.tr('还没登录')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(S.tr('已登录成功')),
        ),
      ],
    ),
  );
  return ok == true;
}
