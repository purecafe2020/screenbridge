import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/parse_diagnostics.dart';
import 'package:screenbridge_mobile/core/self_host.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

void main() {
  group('配对载荷解析', () {
    test('URI 形态', () {
      final p = PairingPayload.parse(
          'screenbridge://pair?url=http%3A%2F%2F192.168.0.1%3A8090&token=abc');
      expect(p!.gatewayUrl, 'http://192.168.0.1:8090');
      expect(p.token, 'abc');
    });
    test('JSON 形态 + 无协议补 http', () {
      final p = PairingPayload.parse('{"url":"192.168.0.1:8090","token":"t"}');
      expect(p!.gatewayUrl, 'http://192.168.0.1:8090');
    });
    test('缺 token 拒绝', () {
      expect(PairingPayload.parse('screenbridge://pair?url=x'), isNull);
      expect(PairingPayload.parse('hello'), isNull);
    });
  });

  group('Cookie Netscape 导出', () {
    test('转换与计数，碎片丢弃', () {
      final n = cookiesToNetscape('a=1; b=2; junk; =x; c=', '.douyin.com',
          now: DateTime(2026, 12, 15));
      expect(countNetscapeCookies(n), 2);
      expect(n, contains('.douyin.com\tTRUE\t/\tFALSE\t'));
      expect(n, contains('\ta\t1'));
    });
    test('无同意拒绝上传', () async {
      expect(
        () => SelfHostClient().uploadCookies(
            gatewayUrl: 'http://127.0.0.1:9',
            uploadToken: 't',
            netscape: '.x\tTRUE\t/\tFALSE\t1\ta\tb',
            consent: false),
        throwsStateError,
      );
    });
  });

  group('诊断脱敏', () {
    test('地址去查询串', () {
      expect(
          redactUrlForDiagnostics(
              'https://rr1.googlevideo.com/videoplayback?sig=SECRET&itag=137'),
          'https://rr1.googlevideo.com/videoplayback');
    });
    test('cookie/token 值抹掉', () {
      final out = redactSecrets('Cookie: abc123 token=xyz');
      expect(out, isNot(contains('abc123')));
      expect(out, isNot(contains('xyz')));
    });
    test('format 含版本平台不含签名', () {
      final d = ParseDiagnostics(now: () => DateTime(2026, 12, 15));
      d.logUrl('parse', 'https://e.com/v?sig=SECRET');
      final text = d.format(platform: 'android', status: 'failed');
      expect(text, contains('version:'));
      expect(text, isNot(contains('SECRET')));
    });
  });

  group('双轨流式候选', () {
    test('720 配对 viable，360 配对不首选', () {
      const hd = YoutubeStream(
          title: 'x', url: 'https://e/v', audioUrl: 'https://e/a',
          qualityLabel: '720p', height: 720);
      const sd = YoutubeStream(
          title: 'x', url: 'https://e/v', audioUrl: 'https://e/a',
          qualityLabel: '360p', height: 360);
      expect(dualTrackViable(hd), isTrue);
      expect(dualTrackViable(sd), isFalse);
    });
  });
}
