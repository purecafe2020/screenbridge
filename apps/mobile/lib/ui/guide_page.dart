import 'package:flutter/material.dart';

/// 按设备类型给出的 ADB 无线调试开启指南（面向新手）。
class GuidePage extends StatelessWidget {
  const GuidePage({super.key});

  @override
  Widget build(BuildContext context) {
    final sections = <_Section>[
      const _Section(
        title: '安卓电视 / 电视盒子（通用）',
        icon: Icons.tv,
        steps: [
          '用遥控器打开「设置」→「关于本机 / 关于电视」',
          '连续点击「版本号」7 次，直到提示"开发者选项已开启"',
          '返回设置，找到「开发者选项」',
          '打开「USB 调试」和「无线调试」',
          '进入「无线调试」，记下屏幕上的 IP 和端口',
          '首次连接点「使用配对码配对设备」，把 6 位码填进本 App',
        ],
      ),
      const _Section(
        title: '小米 / 红米电视',
        icon: Icons.tv,
        steps: [
          '设置 → 关于本机 → 连点「版本号」7 次',
          '部分机型还需要连点「 build 号」或「MIUI 版本」',
          '设置 → 更多设置 → 开发者选项',
          '打开「USB 调试」和「无线调试」',
          '若找不到无线调试，可先用 USB 线连电脑执行一次 adb tcpip 5555',
        ],
      ),
      const _Section(
        title: '华为智慧屏 / HarmonyOS 3、4',
        icon: Icons.tv,
        steps: [
          '设置 → 关于 → 连点「版本号」7 次开启开发者模式',
          '开发者选项里打开「USB 调试」',
          '这类设备能直接运行本 App 的安卓安装包',
          '纯血鸿蒙 NEXT（5.0+）不支持 APK，本工具暂不可用',
        ],
      ),
      const _Section(
        title: '智能投影（极米 / 当贝 / 坚果等）',
        icon: Icons.camera_alt,
        steps: [
          '设置 → 关于 → 连点「版本号」7 次',
          '打开开发者选项里的「USB 调试」与「无线调试」',
          '记下无线调试页面的 IP 和端口',
          '投影端 App 操作较慢，配对码输入后稍等几秒',
        ],
      ),
      const _Section(
        title: 'Windows 电脑作为控制端',
        icon: Icons.computer,
        steps: [
          '被控的电视/盒子仍按上面「安卓电视通用」的步骤开启无线调试',
          '电脑先安装 JDK 21（Kadb 需要），再解压 Windows 安装包',
          '运行 screenbridge_mobile.exe；首次会弹 SmartScreen，点「更多信息 → 仍要运行」',
          '首页点「配对连接」（链子图标），填电视显示的 IP、配对端口和 6 位码',
          '配对成功后点「手动连接」，填电视无线调试主页显示的连接端口',
          '电视重置或重新开启无线调试后，通常需要重新配对',
        ],
      ),
    ];

    return Scaffold(
      appBar: AppBar(title: const Text('设备连接指南')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
        children: [
          Card(
            color: Theme.of(context).colorScheme.primaryContainer,
            child: const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '大前提：控制端和被控端必须在同一个 Wi-Fi，路由器不能开「AP 隔离」。'
                '找不到设备时，用首页的「手动连接」直接填 IP 和端口。',
              ),
            ),
          ),
          const SizedBox(height: 8),
          for (final s in sections)
            Card(
              child: ExpansionTile(
                leading: Icon(s.icon),
                title: Text(s.title),
                initiallyExpanded: s == sections.first,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (var i = 0; i < s.steps.length; i++)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('${i + 1}.  '),
                                Expanded(child: Text(s.steps[i])),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _Section {
  const _Section({required this.title, required this.icon, required this.steps});

  final String title;
  final IconData icon;
  final List<String> steps;
}
