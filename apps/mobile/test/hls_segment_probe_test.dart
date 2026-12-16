import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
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

  // YouTube 直播 master 形态：变体纯画面 + EXT-X-MEDIA 独立音频。
  const liveMaster = '#EXTM3U\n'
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="en",DEFAULT=YES,URI="audio/index.m3u8"\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,CODECS="avc1.4d401e",AUDIO="aud"\n'
      'v360/index.m3u8\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,CODECS="avc1.64001f",AUDIO="aud"\n'
      'v720/index.m3u8\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=5420722,RESOLUTION=1920x1080,CODECS="avc1.640028",AUDIO="aud"\n'
      'v1080/index.m3u8\n';

  test('selectHlsSource maxHeight caps at 720 with separate audio', () {
    final sel = selectHlsSource(
        liveMaster, 'https://manifest.googlevideo.com/api/manifest/hls/x',
        maxHeight: 720)!;
    expect(sel.videoUrl, contains('v720/index.m3u8'));
    expect(sel.height, 720);
    expect(sel.audioUrl, contains('audio/index.m3u8'));
    expect(sel.hasSeparateAudio, isTrue);
    // 无上限仍选最高档（录制/转推既有行为不变）。
    final top = selectHlsSource(
        liveMaster, 'https://manifest.googlevideo.com/api/manifest/hls/x')!;
    expect(top.height, 1080);
  });

  test('selectHlsSource maxHeight all above cap picks lowest', () {
    const master = '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=2560x1440\nv1440.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\nv1080.m3u8\n';
    final sel =
        selectHlsSource(master, 'https://h/master.m3u8', maxHeight: 720)!;
    expect(sel.height, 1080);
    expect(sel.hasSeparateAudio, isFalse);
  });

  test('resolveLiveHlsVariant gives mpv variant + audio rendition',
      () async {
    final seen = <String>[];
    http.Client factory(String? proxyUrl) => MockClient((req) async {
          seen.add(req.url.toString());
          return http.Response(liveMaster, 200);
        });
    // 默认 ≤480p 快速起播：选中 360p，且只拉 master 一跳
    // （选档成功跳过分段探针，不再串行拉变体清单+分片）。
    final r = await resolveLiveHlsVariant(
        'https://manifest.googlevideo.com/api/manifest/hls/live',
        headers: const {'User-Agent': 'VISIONOS-UA'},
        proxyDetector: () async => null,
        clientFactory: factory);
    expect(r.selection, isNotNull);
    expect(r.selection!.videoUrl, contains('v360'));
    expect(r.selection!.audioUrl, contains('audio/index.m3u8'));
    expect(r.diagnostic, contains('variants=3'));
    expect(r.diagnostic, contains('selected=640x360@900000'));
    expect(r.diagnostic, contains('audio=separate'));
    expect(r.diagnostic, isNot(contains('segment HTTP')));
    expect(seen.length, 1);
    // 清晰度菜单切高：maxHeight=720 选 720p 变体。
    final hi = await resolveLiveHlsVariant(
        'https://manifest.googlevideo.com/api/manifest/hls/live',
        maxHeight: 720,
        proxyDetector: () async => null,
        clientFactory: factory);
    expect(hi.selection!.videoUrl, contains('v720'));
    expect(hi.diagnostic, contains('selected=1280x720@2500000'));
  });

  test('preferMuxedAudio picks muxed variant over separate-audio', () {
    const master = '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="en",DEFAULT=YES,URI="audio/index.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1600000,RESOLUTION=854x480,CODECS="avc1.4d401f",AUDIO="aud"\n'
        'v480-sep/index.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480,CODECS="avc1.4d401f,mp4a.40.2",AUDIO="aud"\n'
        'v480-mux/index.m3u8\n';
    // 默认（录制/点播）仍选高码率独立音轨变体，行为不变。
    final def = selectHlsSource(master, 'https://h/master.m3u8',
        maxHeight: 480)!;
    expect(def.videoUrl, contains('v480-sep'));
    expect(def.hasSeparateAudio, isTrue);
    // 直播单变量：同档优先合一，单路无外挂、不报缺组。
    final live = selectHlsSource(master, 'https://h/master.m3u8',
        maxHeight: 480, preferMuxedAudio: true)!;
    expect(live.videoUrl, contains('v480-mux'));
    expect(live.audioUrl, isEmpty);
    expect(live.hasSeparateAudio, isFalse);
    expect(live.declaredAudioGroupMissing, isFalse);
  });

  test('resolveLiveHlsVariant missing audio group falls back to master',
      () async {
    const master = '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,AUDIO="aud"\n'
        'v720.m3u8\n';
    http.Client factory(String? proxyUrl) =>
        MockClient((req) async => http.Response(master, 200));
    final r = await resolveLiveHlsVariant('https://h/master.m3u8',
        proxyDetector: () async => null, clientFactory: factory);
    expect(r.selection, isNull);
    expect(r.diagnostic, contains('audio=missing-group=aud'));
  });

  test('resolveLiveHlsVariant muxed variant plays single path', () async {
    const master = '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720\nv720.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\nv1080.m3u8\n';
    http.Client factory(String? proxyUrl) => MockClient((req) async {
          final u = req.url.toString();
          if (u.endsWith('master.m3u8')) return http.Response(master, 200);
          if (u.endsWith('v720.m3u8')) {
            return http.Response('#EXTM3U\n#EXTINF:5,\nseg.ts\n', 200);
          }
          return http.Response.bytes(List.filled(1024, 0x47), 206);
        });
    final r = await resolveLiveHlsVariant('https://h/master.m3u8',
        proxyDetector: () async => null, clientFactory: factory);
    expect(r.selection!.videoUrl, contains('v720'));
    expect(r.selection!.audioUrl, isEmpty);
    expect(r.diagnostic, contains('audio=muxed'));
  });
}
