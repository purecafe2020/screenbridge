import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:screenbridge_protocol/screenbridge_protocol.dart';

/// 局域网发现：UDP 广播探测 + 收集 announce。
///
/// 与 Host 侧协议见 docs/protocol.md 第 2 节。
class DiscoveryService {
  RawDatagramSocket? _socket;
  final Map<String, DeviceAnnounce> _found = {};

  /// 扫描一段窗口期，返回发现的设备。
  ///
  /// 不用「收到一条就返回」：Host 广播间隔是 2s，单条容易漏；窗口期内持续收集
  /// 才能同时发现多台设备。
  Future<List<DeviceAnnounce>> scan({
    Duration window = const Duration(seconds: 4),
    void Function(DeviceAnnounce device)? onFound,
  }) async {
    _found.clear();
    await stop();

    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kDiscoveryPort);
      _socket = socket;
      socket.broadcastEnabled = true;

      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = socket.receive();
        if (dg == null) return;
        try {
          final decoded = jsonDecode(utf8.decode(dg.data));
          if (decoded is! Map) return;
          final map = Map<String, dynamic>.from(decoded);

          // 过滤掉别人发出的 probe 包
          if (map['q'] != null) return;
          if (map['sb'] != 1) return;

          final device = DeviceAnnounce.fromJson(map);
          if (device.id.isEmpty) return;

          final isNew = !_found.containsKey(device.id);
          _found[device.id] = device;
          if (isNew) onFound?.call(device);
        } catch (_) {
          // 非本协议报文
        }
      });

      final probe = utf8.encode(jsonEncode(DeviceAnnounce.probe));
      final deadline = DateTime.now().add(window);
      while (DateTime.now().isBefore(deadline)) {
        try {
          socket.send(probe, InternetAddress('255.255.255.255'), kDiscoveryPort);
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 700));
      }
    } on SocketException {
      // 端口被占用或网络不可用，直接返回已收集结果
    }

    await stop();
    return _found.values.toList(growable: false);
  }

  Future<void> stop() async {
    _socket?.close();
    _socket = null;
  }
}
