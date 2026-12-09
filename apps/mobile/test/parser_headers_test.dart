import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';

void main() {
  group('extractParserHeaders', () {
    test('reads headers nested under data (gateway response shape)', () {
      const body =
          '{"code":200,"data":{"url":"https://cdn.example.com/v.mp4","headers":{"Referer":"https://www.douyin.com"}}}';
      expect(extractParserHeaders(body), {'Referer': 'https://www.douyin.com'});
    });

    test('reads top-level headers', () {
      const body = '{"url":"https://x/v.mp4","headers":{"User-Agent":"UA"}}';
      expect(extractParserHeaders(body), {'User-Agent': 'UA'});
    });

    test('empty for plain text or headerless JSON', () {
      expect(extractParserHeaders('https://x/v.mp4'), isEmpty);
      expect(extractParserHeaders('{"url":"https://x/v.mp4"}'), isEmpty);
    });

    test('drops non-string values', () {
      const body = '{"headers":{"Referer":"https://a.b","n":42}}';
      expect(extractParserHeaders(body), {'Referer': 'https://a.b'});
    });
  });
}
