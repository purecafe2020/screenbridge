import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';

List<int> hex(String s) {
  final out = <int>[];
  for (var i = 0; i < s.length; i += 2) {
    out.add(int.parse(s.substring(i, i + 2), radix: 16));
  }
  return out;
}

void main() {
  group('parseM3u', () {
    test('EXTINF 频道列表：名称、分组、相对地址', () {
      const body = '#EXTM3U\n'
          '#EXTINF:-1 tvg-name="CCTV1" group-title="央视",CCTV-1 综合\n'
          'cctv1.m3u8\n'
          '#EXTINF:-1 group-title="卫视",湖南卫视\n'
          'http://example.com/hunan.m3u8\n';
      final channels = parseM3u(body, 'http://iptv.example.com/list.m3u');
      expect(channels.length, 2);
      expect(channels[0].name, 'CCTV-1 综合');
      expect(channels[0].group, '央视');
      expect(channels[0].url, 'http://iptv.example.com/cctv1.m3u8');
      expect(channels[1].group, '卫视');
    });

    test('master playlist：返回占位频道', () {
      const body = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000\n'
          'low.m3u8\n';
      final channels = parseM3u(body, 'http://x.example.com/master.m3u8');
      expect(channels.length, 1);
      expect(channels.single.url, '');
    });
  });

  group('pickBestVariant', () {
    test('选带宽最高的变体并拼绝对地址', () {
      const body = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\n'
          'low/index.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\n'
          'hi/index.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=2000000\n'
          'mid/index.m3u8\n';
      expect(pickBestVariant(body, 'http://cdn.example.com/master.m3u8'),
          'http://cdn.example.com/hi/index.m3u8');
    });

    test('没有变体时抛错', () {
      expect(() => pickBestVariant('#EXTM3U\n', 'http://x/y.m3u8'),
          throwsA(isA<StreamSourceException>()));
    });
  });

  group('parseMediaPlaylist', () {
    test('序号从 MEDIA-SEQUENCE 起算', () {
      const body = '#EXTM3U\n'
          '#EXT-X-MEDIA-SEQUENCE:100\n'
          '#EXTINF:6,\n'
          'seg100.ts\n'
          '#EXTINF:6,\n'
          'seg101.ts\n'
          '#EXT-X-ENDLIST\n';
      final p = parseMediaPlaylist(body, 'http://cdn.example.com/live.m3u8');
      expect(p.mediaSequence, 100);
      expect(p.endList, isTrue);
      expect(p.segments.map((s) => s.sequence), [100, 101]);
      expect(p.segments.first.url, 'http://cdn.example.com/seg100.ts');
    });

    test('KEY 轮换与 METHOD=NONE 解除', () {
      const body = '#EXTM3U\n'
          '#EXT-X-KEY:METHOD=AES-128,URI="key1.bin"\n'
          '#EXTINF:6,\n'
          'a.ts\n'
          '#EXT-X-KEY:METHOD=NONE\n'
          '#EXTINF:6,\n'
          'b.ts\n';
      final p = parseMediaPlaylist(body, 'http://cdn.example.com/v.m3u8');
      expect(p.segments[0].key?.uri, 'http://cdn.example.com/key1.bin');
      expect(p.segments[1].key, isNull);
    });

    test('EXT-X-MAP 初始化段（fMP4）与 BYTERANGE', () {
      const body = '#EXTM3U\n'
          '#EXT-X-MAP:URI="init.mp4",BYTERANGE="720@0"\n'
          '#EXT-X-BYTERANGE:1000@720\n'
          '#EXTINF:6,\n'
          'movie.m4s\n'
          '#EXT-X-BYTERANGE:1000\n'
          '#EXTINF:6,\n'
          'movie.m4s\n';
      final p = parseMediaPlaylist(body, 'http://cdn.example.com/f.m3u8');
      expect(p.isFmp4, isTrue);
      expect(p.initSegment?.byteRangeLength, 720);
      expect(p.segments[0].byteRangeOffset, 720);
      // 第二段 BYTERANGE 无 offset：接续上一段末尾
      expect(p.segments[1].byteRangeOffset, 1720);
    });
  });

  group('AES-128 解密', () {
    // 固定向量：Python cryptography 生成（AES-128-CBC + PKCS7）。
    // key=00112233445566778899aabbccddeeff, 明文见下。
    const keyHex = '00112233445566778899aabbccddeeff';
    const cipherHex =
        'fa79e77ad295d8e46bc5a473561df52f1a6d991589f627f7dbc12710d04388fb'
        '8e6af32d3b2be75de4c64913ca84cfad';
    const plain = 'hello screenbridge hls aes-128 test vector';

    test('显式 IV 解密', () async {
      final key = HlsKey(
        method: 'AES-128',
        uri: 'https://example.com/k',
        iv: hex('0000000000000000000000000000002a'),
      );
      final out = await decryptAes128Segment(hex(cipherHex), hex(keyHex), key, 0);
      expect(utf8.decode(out), plain);
    });

    test('无显式 IV 时用分段序号推导（序号 42 = 上面的 IV）', () async {
      const key = HlsKey(method: 'AES-128', uri: 'https://example.com/k');
      final out = await decryptAes128Segment(hex(cipherHex), hex(keyHex), key, 42);
      expect(utf8.decode(out), plain);
    });

    test('序号不对解不出原文', () async {
      const key = HlsKey(method: 'AES-128', uri: 'https://example.com/k');
      try {
        final out =
            await decryptAes128Segment(hex(cipherHex), hex(keyHex), key, 41);
        expect(utf8.decode(out, allowMalformed: true), isNot(plain));
      } catch (_) {
        // PKCS7 填充校验失败抛错，同样算拒绝
      }
    });

    test('ivForSegment：序号大端编码', () {
      const key = HlsKey(method: 'AES-128');
      final iv = ivForSegment(key, 0x0102);
      expect(iv.length, 16);
      expect(iv[14], 0x01);
      expect(iv[15], 0x02);
      expect(iv, isA<Uint8List>());
    });
  });
}
