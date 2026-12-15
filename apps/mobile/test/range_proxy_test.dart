import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/range_proxy.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

void main() {
  group('bounded range proxy helpers', () {
    test('googlevideo hosts only', () {
      expect(needsBoundedRangeProxy('https://rr1---sn-x.googlevideo.com/v'),
          isTrue);
      expect(needsBoundedRangeProxy('https://www.youtube.com/watch'), isFalse);
      expect(needsBoundedRangeProxy('https://example.com/a.mp4'), isFalse);
    });
    test('parseRangeHeader', () {
      expect(parseRangeHeader('bytes=0-'), (0, null));
      expect(parseRangeHeader('bytes=100-199'), (100, 199));
      expect(parseRangeHeader(null), isNull);
      expect(parseRangeHeader('garbage'), isNull);
    });
    test('boundedChunkPlan caps chunk size', () {
      expect(boundedChunkPlan(0, null, chunk: 10), [(0, 9)]);
      expect(boundedChunkPlan(0, 25, chunk: 10),
          [(0, 9), (10, 19), (20, 25)]);
      expect(boundedChunkPlan(10, 5), isEmpty);
    });
  });
  group('visitorData', () {
    test('extracts from homepage html', () {
      expect(extractVisitorData('{"visitorData":"Cgtabc123"}'), 'Cgtabc123');
      expect(extractVisitorData('<html>none</html>'), isNull);
    });
    test('extra clients present, android rank below tv/mweb', () {
      final names = youtubeClientProfiles.map((c) => c.clientName).toList();
      expect(names, containsAll(['VISIONOS', 'TVHTML5', 'MWEB', 'ANDROID']));
      expect(youtubeClientDownloadRank('TVHTML5'),
          lessThan(youtubeClientDownloadRank('ANDROID')));
    });
  });
}
