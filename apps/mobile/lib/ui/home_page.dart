import 'package:flutter/material.dart';
import 'package:screenbridge_protocol/screenbridge_protocol.dart';

import '../core/discovery.dart';
import 'device_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final DiscoveryService _discovery = DiscoveryService();
  final List<DeviceAnnounce> _devices = [];
  bool _scanning = false;
  String? _hint;

  @override
  void dispose() {
    _discovery.stop();
    super.dispose();
  }

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _devices.clear();
      _hint = '正在扫描局域网…';
    });

    final found = await _discovery.scan(onFound: (d) {
      if (!mounted) return;
      setState(() {
        final exists = _devices.any((e) => e.id == d.id);
        if (!exists) _devices.add(d);
      });
    });

    if (!mounted) return;
    setState(() {
      _scanning = false;
      if (found.isEmpty) {
        _hint = '没有发现设备。\n\n'
            '请确认：\n'
            '1. 电视上的 ScreenBridge 服务已开启\n'
            '2. 手机与电视连在同一个 Wi-Fi\n'
            '3. 路由器未开启「AP 隔离」\n\n'
            '若仍搜不到，可点右下角手动输入电视 IP。';
      } else {
        _hint = null;
      }
    });
  }

  Future<void> _manualConnect() async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('手动连接'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('输入电视上显示的 IP 地址，端口留空则用默认 8710。'),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'IP[:端口]',
                hintText: '192.168.1.23',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('连接'),
          ),
        ],
      ),
    );

    if (result == null || result.isEmpty) return;
    final parts = result.split(':');
    final host = parts.first;
    final port = parts.length > 1 ? int.tryParse(parts[1]) ?? kHttpDefaultPort : kHttpDefaultPort;

    final device = DeviceAnnounce(
      id: 'manual:$host:$port',
      name: host,
      host: host,
      port: port,
    );
    if (!mounted) return;
    _open(device);
  }

  void _open(DeviceAnnounce device) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => DevicePage(device: device),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('ScreenBridge'),
        actions: [
          IconButton(
            tooltip: '重新扫描',
            onPressed: _scanning ? null : _scan,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: _scanning
          ? null
          : FloatingActionButton.extended(
              onPressed: _manualConnect,
              icon: const Icon(Icons.edit_location_alt_outlined),
              label: const Text('手动连接'),
            ),
      body: Column(
        children: [
          if (_scanning) const LinearProgressIndicator(),
          Expanded(
            child: _devices.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.tv_off_outlined,
                              size: 64, color: Theme.of(context).disabledColor),
                          const SizedBox(height: 16),
                          Text(
                            _hint ?? '点击下方按钮扫描局域网内的大屏设备',
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 24),
                          FilledButton.icon(
                            onPressed: _scanning ? null : _scan,
                            icon: const Icon(Icons.wifi_find),
                            label: Text(_scanning ? '扫描中…' : '开始扫描'),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: _devices.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final d = _devices[i];
                      return ListTile(
                        leading: const Icon(Icons.tv),
                        title: Text(d.name),
                        subtitle: Text(
                          '${d.host}:${d.port} · ${d.caps.join(', ')}'
                          '${d.isCompatible ? '' : ' · 协议版本不匹配(v${d.v})'}',
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        enabled: d.isCompatible,
                        onTap: () => _open(d),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
