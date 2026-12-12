import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/parse_backend.dart';

void main() {
  group('ParseBackend.healthUrl', () {
    test('appends /health to bare base', () {
      expect(ParseBackend.healthUrl('http://10.6.188.104:8080'),
          'http://10.6.188.104:8080/health');
    });

    test('strips trailing slashes to avoid double slash', () {
      expect(ParseBackend.healthUrl('http://192.168.1.2:8080/'),
          'http://192.168.1.2:8080/health');
      expect(ParseBackend.healthUrl('http://192.168.1.2:8080///'),
          'http://192.168.1.2:8080/health');
    });

    test('trims whitespace and keeps path prefix', () {
      expect(ParseBackend.healthUrl('  https://example.com/sb/ '),
          'https://example.com/sb/health');
    });
  });

  test('checkHealth returns false when unconfigured', () async {
    expect(await ParseBackend.checkHealth(), isFalse);
  });
}
