/// 配对分层引导 + 架构预检（借鉴盒子助手的分层引导/架构预检思路）。
/// 纯逻辑，可单测；UI 只负责展示。
library;

/// 首次配对四步（顺序即引导顺序）。
const List<String> pairingSteps = [
  '手机/电脑与电视连同一个 Wi-Fi（路由器别开 AP 隔离）',
  '电视：设置 → 关于 → 连点版本号 7 次，开启开发者选项',
  '开发者选项里打开「无线调试」，记下 IP 和连接端口',
  '首次点「使用配对码配对设备」，把 6 位码填进本 App',
];

/// 配对/连接失败时按错误特征给对应排查（分层，不一锅烩）。
String pairingFailureHint(String error) {
  final e = error.toLowerCase();
  if (e.contains('配对码') || e.contains('authenticate') || e.contains('认证')) {
    return '配对码可能已过期：在电视上重新打开「使用配对码配对设备」生成新码再填。';
  }
  if (e.contains('refused') || e.contains('被拒绝')) {
    return '电视拒绝连接：确认无线调试已开启，且填的是连接端口（不是配对端口）。';
  }
  if (e.contains('timeout') || e.contains('超时') || e.contains('unreachable')) {
    return '连不上电视：确认同一 Wi-Fi、IP 没填错、路由器未开 AP 隔离。';
  }
  return '先确认同一 Wi-Fi 与无线调试已开启，再重新扫描；仍不行看连接指南。';
}

/// 架构预检结论。
class ArchPrecheck {
  const ArchPrecheck({required this.ok, required this.notes});
  final bool ok;
  final List<String> notes;
}

/// 连接后预检：abi / SDK 决定截图录屏能力边界，提前说清。
ArchPrecheck archPrecheck({required String abi, required String sdk}) {
  final notes = <String>[];
  var ok = true;
  final a = abi.toLowerCase();
  if (a.isEmpty) {
    notes.add('未读到 CPU 架构，截图/录屏以实际测试为准');
  } else if (a.contains('arm64') || a.contains('aarch64')) {
    notes.add('64 位 ARM，截图/录屏兼容性最好');
  } else if (a.contains('armeabi') || a.contains('arm')) {
    notes.add('32 位 ARM 可用，录屏分辨率/帧率可能受限');
  } else if (a.contains('x86')) {
    notes.add('x86 架构可用，部分电视录屏服务可能不稳定');
  } else {
    notes.add('架构 $abi 未在已知列表，截图/录屏以实际测试为准');
  }
  final s = int.tryParse(sdk) ?? 0;
  if (s > 0 && s < 26) {
    ok = false;
    notes.add('安卓版本较旧（SDK $s），无线调试配对可能不支持，建议用 5555 手动连接');
  } else if (s >= 30) {
    notes.add('支持无线调试配对，重启电视后端口会变，重新扫描即可');
  }
  return ArchPrecheck(ok: ok, notes: notes);
}
