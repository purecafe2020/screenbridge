import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

void main() {
  group('IPTV header directives (audit #2)', () {
    test('EXTVLCOPT user-agent/referrer', () {
      final r = parseM3uFull(
          '#EXTM3U\n#EXTINF:-1,Chan\n#EXTVLCOPT:http-user-agent=MyUA/1.0\n'
          '#EXTVLCOPT:http-referrer=https://ref.example/\nhttp://cdn.example/live.m3u8\n',
          'http://list.example/pl.m3u');
      expect(r.channels.single.headers['User-Agent'], 'MyUA/1.0');
      expect(r.channels.single.headers['Referer'], 'https://ref.example/');
    });
    test('EXTHTTP json + pipe headers', () {
      final r = parseM3uFull(
          '#EXTM3U\n#EXTINF:-1,A\n#EXTHTTP:{"User-Agent":"UA2"}\nhttp://c.example/a.m3u8\n'
          '#EXTINF:-1,B\nhttp://c.example/b.m3u8|User-Agent=UA3&Referer=https://r.example/\n',
          '');
      expect(r.channels[0].headers['User-Agent'], 'UA2');
      expect(r.channels[1].url, 'http://c.example/b.m3u8');
      expect(r.channels[1].headers['User-Agent'], 'UA3');
      expect(r.channels[1].headers['Referer'], 'https://r.example/');
    });
  });

  test('media playlist is single placeholder, not segment channels (#12)', () {
    final r = parseM3uFull(
        '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:100\n'
        '#EXTINF:6,\nseg100.ts\n#EXTINF:6,\nseg101.ts\n',
        'http://cdn.example/live.m3u8');
    expect(r.channels.length, 1);
    expect(r.channels.single.url, 'http://cdn.example/live.m3u8');
  });

  test('BOM playlist parses with EPG (#11)', () {
    final r = parseM3uFull(
        '\uFEFF#EXTM3U x-tvg-url="http://epg.example/x.xml"\n#EXTINF:-1,A\nhttp://c.example/a.m3u8\n',
        '');
    expect(r.epgUrl, 'http://epg.example/x.xml');
    expect(r.channels.length, 1);
  });

  test('pickBestVariant ignores AVERAGE-BANDWIDTH trap (#7)', () {
    const body = '#EXTM3U\n'
        '#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=9000000,BANDWIDTH=1000000\nlow.m3u8\n'
        '#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=2000000,BANDWIDTH=5000000\nhigh.m3u8\n';
    expect(pickBestVariant(body, 'http://cdn.example/master.m3u8'),
        'http://cdn.example/high.m3u8');
  });

  test('AUDIO rendition without URI is muxed, not missing (#8)', () {
    const body = '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="main",DEFAULT=YES\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=5000000,AUDIO="aud"\nv.m3u8\n';
    final sel = selectHlsSource(body, 'http://cdn.example/master.m3u8')!;
    expect(sel.declaredAudioGroupMissing, isFalse);
    expect(sel.hasSeparateAudio, isFalse);
  });

  test('AC-3 variant deprioritized vs AAC (#6)', () {
    const body = '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=8220000,CODECS="avc1.640028,ac-3"\nac3.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=8000000,CODECS="avc1.640028,mp4a.40.2"\naac.m3u8\n';
    final sel = selectHlsSource(body, 'http://cdn.example/master.m3u8')!;
    expect(sel.videoUrl, endsWith('aac.m3u8'));
  });

  test('lowercase method=aes-128 recognized (#16)', () {
    final pl = parseMediaPlaylist(
        '#EXTM3U\n#ext-x-key:method=aes-128,uri="k.bin"\n#EXTINF:6,\nseg.ts\n'
            .replaceAll('#ext-x-key', '#EXT-X-KEY'),
        'http://cdn.example/live.m3u8');
    expect(pl.segments.single.key?.isAes128, isTrue);
  });

  group('probe classification', () {
    test('status kinds distinguished', () {
      expect(classifyProbeContent(statusCode: 403, contentType: '', head: []),
          ProbeContentKind.forbidden);
      expect(classifyProbeContent(statusCode: 404, contentType: '', head: []),
          ProbeContentKind.notFound);
      expect(classifyProbeContent(statusCode: 503, contentType: '', head: []),
          ProbeContentKind.serverError);
    });
    test('GIF is not TS, FLV detected, JSON error detected', () {
      expect(
          classifyProbeContent(
              statusCode: 200, contentType: '', head: 'GIF89a'.codeUnits),
          isNot(ProbeContentKind.ts));
      expect(
          classifyProbeContent(
              statusCode: 200, contentType: '', head: [0x46, 0x4C, 0x56, 1]),
          ProbeContentKind.flv);
      expect(
          classifyProbeContent(
              statusCode: 200, contentType: 'video/mp4', head: '{"error":1}'.codeUnits),
          ProbeContentKind.htmlError);
    });
    test('mpv 403 not shadowed by avformat wrapper', () {
      expect(
          classifyMpvFailure(
              'HTTP error 403 Forbidden\navformat_open_input() failed'),
          MpvFailureKind.http403);
    });
  });

  test('parser error body detected', () {
    expect(parserBodyIndicatesError('{"code":500,"message":"see https://x"}'),
        isTrue);
    expect(parserBodyIndicatesError('{"code":200,"data":{"url":"u"}}'),
        isFalse);
  });

  test('social hints cover fb.com/gifshow/threads.com/iesdouyin', () {
    for (final u in [
      'https://fb.com/watch/1',
      'https://www.gifshow.com/s/1',
      'https://www.threads.com/@a/post/1',
      'https://www.iesdouyin.com/share/video/1',
    ]) {
      expect(looksLikeSocialShare(u), isTrue, reason: u);
    }
  });

  test('YouTube HLS does not mask muxed (H2)', () {
    const hls = YoutubeStream(
        title: 't',
        url: 'https://manifest.googlevideo.com/api/manifest/hls/x',
        qualityLabel: '720p',
        height: 720,
        userAgent: 'UA-V',
        clientName: 'VISIONOS');
    const muxed = YoutubeStream(
        title: 't',
        url: 'https://rr.googlevideo.com/videoplayback?itag=22',
        qualityLabel: '720p',
        height: 720,
        userAgent: 'UA-A',
        clientName: 'ANDROID');
    final sel = selectYoutubePlaybackCandidates([hls, muxed])!;
    expect(sel.primary.url, muxed.url);
  });
}
