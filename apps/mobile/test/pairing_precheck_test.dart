import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/pairing_precheck.dart';

void main() {
  test('配对四步齐全', () => expect(pairingSteps.length, 4));
  test('失败提示分层', () {
    expect(pairingFailureHint('认证失败'), contains('配对码'));
    expect(pairingFailureHint('Connection refused'), contains('连接端口'));
    expect(pairingFailureHint('timeout'), contains('同一 Wi-Fi'));
  });
  test('架构预检', () {
    expect(archPrecheck(abi: 'arm64-v8a', sdk: '33').ok, isTrue);
    expect(archPrecheck(abi: 'armeabi-v7a', sdk: '25').ok, isFalse);
    expect(archPrecheck(abi: '', sdk: '').notes, isNotEmpty);
  });
}
