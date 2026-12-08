import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';

void main() {
  group('parseM3uFull', () {
    test('parses attrs, logo, tvg-id, epg and comma-in-name', () {
      const body = '''
#EXTM3U x-tvg-url="http://epg.example.com/guide.xml"
#EXTINF:-1 tvg-id="cctv1" tvg-logo="logos/cctv1.png" group-title="央视",CCTV-1 综合
http://cdn.example.com/cctv1.m3u8
#EXTINF:-1 group-title="卫视",湖南卫视,高清
http://cdn.example.com/hunan.m3u8
#EXTINF:-1,无分组频道
#EXTGRP:备用组
http://cdn.example.com/plain.m3u8
''';
      final r = parseM3uFull(body, 'http://example.com/list.m3u');
      expect(r.epgUrl, 'http://epg.example.com/guide.xml');
      expect(r.channels.length, 3);
      final c1 = r.channels[0];
      expect(c1.name, 'CCTV-1 综合');
      expect(c1.group, '央视');
      expect(c1.tvgId, 'cctv1');
      expect(c1.logo, 'http://example.com/logos/cctv1.png');
      // 名称里带逗号：旧实现会切错，新实现取第一个引号外逗号之后
      expect(r.channels[1].name, '湖南卫视,高清');
      expect(r.channels[1].group, '卫视');
      // EXTGRP 兜底分组
      expect(r.channels[2].group, '备用组');
    });

    test('master playlist still yields the placeholder channel', () {
      const body = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000
http://cdn.example.com/low.m3u8
''';
      final channels = parseM3u(body, 'http://example.com/master.m3u8');
      expect(channels.length, 1);
      expect(channels.single.url, '');
    });
  });

  group('parseTxtPlaylist', () {
    test('parses genre groups and name,url lines', () {
      const body = '''
央视,#genre#
CCTV-1,http://cdn.example.com/cctv1.m3u8
CCTV-2,http://cdn.example.com/cctv2.m3u8?a=1,b=2
卫视,#genre#
湖南卫视,http://cdn.example.com/hunan.m3u8
坏行没有逗号
空地址,
''';
      final channels = parseTxtPlaylist(body, 'http://example.com/list.txt');
      expect(channels.length, 3);
      expect(channels[0].group, '央视');
      // 地址里的逗号不能被切断
      expect(channels[1].url, 'http://cdn.example.com/cctv2.m3u8?a=1,b=2');
      expect(channels[2].group, '卫视');
    });

    test('parseAnyPlaylist sniffs txt content', () {
      final channels = parseAnyPlaylist(
        '新闻,#genre#\n联播,http://a.example.com/x.m3u8\n',
        'http://example.com/x.txt',
      );
      expect(channels.length, 1);
      expect(channels.single.name, '联播');
    });
  });

  group('parseMasterPlaylist', () {
    test('extracts variants, audio and subtitle renditions', () {
      const body = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="国语",LANGUAGE="zh",DEFAULT=YES,URI="audio/zh.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=NO,URI="audio/en.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="sub",NAME="中文",LANGUAGE="zh",URI="sub/zh.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,CODECS="avc1.64,mp4a.40",AUDIO="aud",SUBTITLES="sub"
video/1080.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360,AUDIO="aud",SUBTITLES="sub"
video/360.m3u8
''';
      final info = parseMasterPlaylist(body, 'http://cdn.example.com/master.m3u8');
      expect(info.isMaster, isTrue);
      expect(info.variants.length, 2);
      expect(info.variants.first.width, 1920);
      expect(info.variants.first.audioGroup, 'aud');
      expect(info.audio.length, 2);
      expect(info.audio.first.isDefault, isTrue);
      expect(info.audio.first.url, 'http://cdn.example.com/audio/zh.m3u8');
      expect(info.subtitles.single.language, 'zh');
    });
  });

  group('probeChannels', () {
    test('reports latency for ok, null for 404', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        if (req.uri.path == '/ok.m3u8') {
          req.response.statusCode = 200;
        } else {
          req.response.statusCode = 404;
        }
        req.response.close();
      });
      final base = 'http://${server.address.host}:${server.port}';
      try {
        final result = await probeChannels([
          StreamChannel(name: 'ok', url: '$base/ok.m3u8'),
          StreamChannel(name: 'bad', url: '$base/no.m3u8'),
        ]);
        expect(result['$base/ok.m3u8'], isNotNull);
        expect(result['$base/no.m3u8'], isNull);
      } finally {
        await server.close(force: true);
      }
    });
  });
}
