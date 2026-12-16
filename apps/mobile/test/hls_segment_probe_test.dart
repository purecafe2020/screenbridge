import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';

void main() {
  test('parseHlsVariants + firstHlsSegmentUrl', () {
    const master = '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\n'
        'low/index.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\n'
        'https://rr1---sn.googlevideo.com/high/index.m3u8\n';
    final v = parseHlsVariants(master, 'https://manifest.googlevideo.com/a.m3u8');
    expect(v.length, 2);
    expect(v.first.url, 'https://manifest.googlevideo.com/low/index.m3u8');
    expect(v.last.bandwidth, 5000000);
    expect(
        firstHlsSegmentUrl('#EXTM3U\n#EXTINF:5,\nseg1.ts\n',
            'https://h/x/index.m3u8'),
        'https://h/x/seg1.ts');
    expect(firstHlsSegmentUrl('#EXTM3U\n', 'https://h/x.m3u8'), isNull);
  });

  test('probeHlsSegments walks master->top variant->segment', () async {
    final seen = <String>[];
    http.Client factory(String? proxyUrl) => MockClient((req) async {
          seen.add('${req.url} range=${req.headers['Range']} '
              'ua=${req.headers['User-Agent']}');
          final u = req.url.toString();
          if (u.endsWith('master.m3u8')) {
            return http.Response(
                '#EXTM3U\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\nlow.m3u8\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\nhigh.m3u8\n',
                200);
          }
          if (u.endsWith('high.m3u8')) {
            return http.Response('#EXTM3U\n#EXTINF:5,\nseg.ts\n', 200);
          }
          return http.Response.bytes(List.filled(1024, 0x47), 206);
        });
    final desc = await probeHlsSegments(
        'https://manifest.googlevideo.com/master.m3u8',
        headers: const {'User-Agent': 'VISIONOS-UA'},
        proxyDetector: () async => null,
        clientFactory: factory);
    expect(desc, contains('variants=2'));
    expect(desc, contains('top=1920x1080@5000000'));
    expect(desc, contains('segment HTTP 206 bytes=1024'));
    expect(seen.last, contains('range=bytes=0-1023'));
    expect(seen.every((s) => s.contains('ua=VISIONOS-UA')), isTrue);
  });

  test('probeHlsSegments reports segment refusal honestly', () async {
    http.Client factory(String? proxyUrl) => MockClient((req) async {
          final u = req.url.toString();
          if (u.endsWith('.m3u8')) {
            return http.Response('#EXTM3U\n#EXTINF:5,\nseg.ts\n', 200);
          }
          return http.Response('forbidden', 403);
        });
    final desc = await probeHlsSegments('https://h/live.m3u8',
        proxyDetector: () async => null, clientFactory: factory);
    expect(desc, contains('segment HTTP 403'));
  });
}
