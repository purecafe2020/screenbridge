import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/adb_bridge.dart';

void main() {
  group('AdbDevice 解析', () {
    test('配对端点', () {
      final d = AdbDevice.fromMap({
        'name': 'adb-ABC123-XYZ',
        'host': '192.168.1.23',
        'port': 37755,
        'kind': 'pair',
        'service': '_adb-tls-pairing._tcp',
      });
      expect(d.isPairing, isTrue);
      expect(d.endpoint, '192.168.1.23:37755');
      expect(d.displayName, contains('配对'));
    });

    test('可连接端点不加后缀', () {
      final d = AdbDevice.fromMap({
        'name': '客厅电视',
        'host': '192.168.1.23',
        'port': 43211,
        'kind': 'connect',
        'service': '_adb-tls-connect._tcp',
      });
      expect(d.isPairing, isFalse);
      expect(d.displayName, '客厅电视');
    });

    test('缺少 name 时回退到 host:port', () {
      final d = AdbDevice.fromMap({'host': '10.0.0.5', 'port': 5555, 'kind': 'connect'});
      expect(d.displayName, '10.0.0.5:5555');
    });

    test('字段缺失时不抛异常', () {
      final d = AdbDevice.fromMap({});
      expect(d.port, 0);
      expect(d.kind, 'connect');
    });
  });

  group('AdbDiscovery 解析', () {
    test('区分配对与连接端点', () {
      final r = AdbDiscovery.fromMap({
        'status': 'RUNNING',
        'loading': false,
        'devices': [
          {'name': 'a', 'host': '1.1.1.1', 'port': 1, 'kind': 'pair', 'service': 's'},
          {'name': 'b', 'host': '1.1.1.2', 'port': 2, 'kind': 'connect', 'service': 's'},
        ],
      });
      expect(r.status, 'RUNNING');
      expect(r.devices.length, 2);
      expect(r.devices.where((d) => d.isPairing).length, 1);
    });

    test('空结果安全', () {
      final r = AdbDiscovery.fromMap({'status': 'STOPPED', 'loading': false, 'devices': []});
      expect(r.devices, isEmpty);
    });
  });
}
