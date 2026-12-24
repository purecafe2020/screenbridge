import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';

void main() {
  test('ProxyEnable DWORD 解析 0x1 与 0x00000001', () {
    expect(parseWindowsProxyEnable('ProxyEnable    REG_DWORD    0x1'), isTrue);
    expect(parseWindowsProxyEnable('ProxyEnable    REG_DWORD    0x00000001'), isTrue);
    expect(parseWindowsProxyEnable('ProxyEnable    REG_DWORD    0x0'), isFalse);
    expect(parseWindowsProxyEnable(''), isFalse);
  });
  test('PAC 首个 PROXY 指令提取', () {
    expect(parsePacProxy('return "PROXY 127.0.0.1:7890; DIRECT";'),
        'http://127.0.0.1:7890');
    expect(parsePacProxy('return "DIRECT";'), isNull);
  });
  test('LAN/私网永不走系统代理，海外走', () {
    const proxy = ProxyInfo('http://127.0.0.1:7890', 'registry');
    for (final u in [
      'http://192.168.0.1:8090/health',
      'http://10.0.0.5/x',
      'http://172.16.1.1/x',
      'http://nas.local/x',
    ]) {
      expect(playbackProxyUrl(url: u, variant: PlaybackVariant.normal, proxy: proxy),
          isNull, reason: u);
    }
    expect(
        playbackProxyUrl(
            url: 'https://www.youtube.com/youtubei/v1/player',
            variant: PlaybackVariant.normal,
            proxy: proxy),
        'http://127.0.0.1:7890');
    expect(isPrivateOrLocalHost('8.8.8.8'), isFalse);
  });
  test('出口诊断描述不含凭据', () {
    expect(describeEgressFor('https://www.youtube.com/'), 'none');
  });

}
