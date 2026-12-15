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

  group('手动代理校验', () {
    test('接受 host:port / scheme / 凭据 / IPv6', () {
      expect(parseManualProxy('127.0.0.1:7890').url,
          'http://127.0.0.1:7890');
      expect(parseManualProxy('https://proxy.example.com:8443').url,
          'https://proxy.example.com:8443');
      expect(parseManualProxy('user:pass@127.0.0.1:7890').url,
          'http://user:pass@127.0.0.1:7890');
      expect(parseManualProxy('[::1]:7890').url, 'http://[::1]:7890');
      expect(parseManualProxy(' 127.0.0.1:7890/ ').url,
          'http://127.0.0.1:7890');
    });
    test('拒绝 socks/无端口/坏端口/路径/空', () {
      expect(parseManualProxy('socks5://127.0.0.1:1080').error, 'scheme');
      expect(parseManualProxy('127.0.0.1').error, 'port');
      expect(parseManualProxy('127.0.0.1:0').error, 'port');
      expect(parseManualProxy('127.0.0.1:70000').error, 'port');
      expect(parseManualProxy('127.0.0.1:7890/path').error, 'path');
      expect(parseManualProxy('').error, 'empty');
      expect(parseManualProxy('127.0.0.1: 7890').error, 'format');
    });
  });

  group('手动代理覆盖检测', () {
    tearDown(() => ManualProxy.setForTest(''));
    test('设置后出口与诊断为 manual，凭据脱敏', () async {
      ManualProxy.setForTest('http://user:secret@127.0.0.1:7890');
      expect(ManualProxy.configured, isTrue);
      expect(ManualProxy.maskedDisplay, '•••@127.0.0.1:7890');
      expect(ManualProxy.maskedDisplay.contains('secret'), isFalse);
      final info = await detectSystemProxyCached();
      expect(info?.source, 'manual');
      expect(describeEgressFor('https://www.youtube.com/'),
          'manual:127.0.0.1');
      // 海外走手动代理，国内/LAN 仍直连
      expect(
          playbackProxyUrl(
              url: 'https://www.youtube.com/x',
              variant: PlaybackVariant.normal,
              proxy: info),
          'http://user:secret@127.0.0.1:7890');
      expect(
          playbackProxyUrl(
              url: 'https://www.bilibili.com/x',
              variant: PlaybackVariant.normal,
              proxy: info),
          isNull);
      expect(
          playbackProxyUrl(
              url: 'http://192.168.0.1:8090/health',
              variant: PlaybackVariant.normal,
              proxy: info),
          isNull);
    });
    test('清除后回自动检测（诊断不再 manual）', () {
      ManualProxy.setForTest('http://127.0.0.1:7890');
      ManualProxy.setForTest('');
      expect(ManualProxy.configured, isFalse);
      expect(ManualProxy.info, isNull);
    });
  });
}
