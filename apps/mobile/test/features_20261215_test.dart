import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/parse_diagnostics.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

void main() {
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
          title: 'x',
          url: 'https://e/v',
          audioUrl: 'https://e/a',
          qualityLabel: '720p',
          height: 720);
      const sd = YoutubeStream(
          title: 'x',
          url: 'https://e/v',
          audioUrl: 'https://e/a',
          qualityLabel: '360p',
          height: 360);
      expect(dualTrackViable(hd), isTrue);
      expect(dualTrackViable(sd), isFalse);
    });
  });
}
