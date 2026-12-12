import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/isaac64.dart';
import 'package:screenbridge_mobile/core/wechat_channels_resolver.dart';

void main() {
  group('ISAAC64 黄金向量（公开参考实现校验值）', () {
    test('key=12345 前 32 字节', () {
      expect(Isaac64(12345).keystream(32), [
        232, 114, 24, 33, 118, 133, 34, 233, 137, 159, 180, 165, 229, 83,
        155, 149, 166, 24, 74, 254, 198, 68, 191, 83, 129, 150, 163, 139,
        155, 166, 74, 231,
      ]);
    });
    test('key=0 前 16 字节', () {
      expect(Isaac64(0).keystream(16),
          [157, 57, 36, 126, 51, 119, 109, 65, 42, 247, 57, 128, 5, 170, 165, 199]);
    });
    test('key=uint64 max 前 24 字节', () {
      expect(Isaac64(-1).keystream(24), [
        124, 56, 253, 58, 46, 124, 216, 173, 100, 8, 24, 146, 200, 36, 48,
        243, 168, 236, 168, 18, 42, 111, 70, 7,
      ]);
    });
    test('key=1 前 40 字节', () {
      expect(Isaac64(1).keystream(40), [
        225, 158, 213, 210, 202, 152, 175, 45, 167, 161, 141, 7, 202, 179,
        155, 82, 160, 171, 2, 50, 209, 128, 175, 20, 114, 179, 109, 207, 26,
        245, 228, 111, 238, 193, 105, 56, 180, 249, 152, 191,
      ]);
    });
    test('decryptPrefix 只动前缀且自反', () {
      final original = Uint8List.fromList(List.generate(1000, (i) => i % 256));
      final buf = Uint8List.fromList(original);
      wxDecryptPrefix(buf, 0x1234, encLimit: 256);
      expect(buf.sublist(256), original.sublist(256));
      expect(buf.sublist(0, 256), isNot(original.sublist(0, 256)));
      wxDecryptPrefix(buf, 0x1234, encLimit: 256);
      expect(buf, original);
    });
    test('key=0 未加密 no-op；短 buffer 安全', () {
      final buf = Uint8List.fromList(List.filled(20, 0x11));
      wxDecryptPrefix(buf, 0);
      expect(buf, List.filled(20, 0x11));
      final short = Uint8List(10);
      wxDecryptPrefix(short, 1);
      expect(short, Isaac64(1).keystream(10));
    });
  });

  group('视频号链接识别与归一', () {
    test('sph 短链与预览页认领，其他不认领', () {
      expect(isWechatChannelsUrl('https://weixin.qq.com/sph/AY2J9RANu0'),
          isTrue);
      expect(
          isWechatChannelsUrl(
              'https://channels.weixin.qq.com/finder-preview/pages/sph?id=AY2J9RANu0'),
          isTrue);
      expect(isWechatChannelsUrl('https://weixin.qq.com/s/abc'), isFalse);
      expect(isWechatChannelsUrl('https://v.douyin.com/abc/'), isFalse);
      expect(isWechatChannelsUrl('not a url'), isFalse);
    });
    test('归一成 sph 形态', () {
      expect(
          normalizeWechatChannelsUrl(
              'https://channels.weixin.qq.com/finder-preview/pages/sph?id=AY2J9RANu0'),
          'https://weixin.qq.com/sph/AY2J9RANu0');
      expect(normalizeWechatChannelsUrl('https://weixin.qq.com/sph/AY2J9RANu0'),
          'https://weixin.qq.com/sph/AY2J9RANu0');
    });
  });

  group('元宝解析响应', () {
    String wrap(int status, Object body) =>
        jsonEncode({'status': status, 'body': jsonEncode(body)});

    test('成功：取 playable_url 的 token 与 eid（非 wx_export_id）', () {
      final cred = parseYuanbaoParseResult(wrap(200, {
        'code': 0,
        'data': {
          'wx_export_id': 'export_xxx',
          'playable_url':
              'https://channels.weixin.qq.com/finder-preview/pages/feed?token=tok123&eid=eid456',
        },
      }));
      expect(cred.token, 'tok123');
      expect(cred.exportId, 'eid456');
    });
    test('401 抛登录异常', () {
      expect(() => parseYuanbaoParseResult(wrap(401, {})),
          throwsA(isA<YuanbaoLoginRequiredException>()));
    });
    test('无 playable_url 且登录类错误抛登录异常', () {
      expect(
          () => parseYuanbaoParseResult(
              wrap(200, {'code': 10001, 'msg': '请先登录'})),
          throwsA(isA<YuanbaoLoginRequiredException>()));
    });
    test('无 playable_url 其他错误如实报错带 code', () {
      expect(
          () => parseYuanbaoParseResult(wrap(200, {'code': 500, 'msg': 'x'})),
          throwsA(isA<StreamSourceException>()
              .having((e) => e.message, 'message', contains('code=500'))));
    });
    test('非 JSON 响应按登录态失效处理', () {
      expect(
          () => parseYuanbaoParseResult(
              jsonEncode({'status': 200, 'body': '<html>login</html>'})),
          throwsA(isA<YuanbaoLoginRequiredException>()));
    });
  });

  group('feed 接口解析', () {
    test('h264 优先、decodeKey 字符串、标题作者', () {
      final v = parseWxFeedInfo(jsonEncode({
        'errCode': 0,
        'data': {
          'feedInfo': {
            'description': '标题第一行\n第二行',
            'coverUrl': 'https://example.com/c.jpg',
            'decodeKey': '12345',
            'h264VideoInfo': {'videoUrl': 'https://finder.video.qq.com/a.mp4'},
            'h265VideoInfo': {'videoUrl': 'https://finder.video.qq.com/b.mp4'},
          },
          'authorInfo': {'nickname': '作者甲'},
        },
      }));
      expect(v.videoUrl, 'https://finder.video.qq.com/a.mp4');
      expect(v.decodeKey, 12345);
      expect(v.title, '标题第一行');
      expect(v.author, '作者甲');
    });
    test('decodeKey 超有符号范围经 BigInt 转位模式', () {
      expect(parseWxDecodeKey('18446744073709551615'), -1);
      expect(parseWxDecodeKey(null), 0);
      expect(parseWxDecodeKey(''), 0);
      expect(parseWxDecodeKey('abc'), 0);
      expect(parseWxDecodeKey(42), 42);
    });
    test('付费/私密/删除/地区分类文案', () {
      expect(wxFeedErrorMessage('该内容为付费内容', 200), contains('付费'));
      expect(wxFeedErrorMessage('私密视频', 200), contains('私密'));
      expect(wxFeedErrorMessage('视频已删除', 200), contains('删除'));
      expect(wxFeedErrorMessage('地区限制', 200), contains('地区'));
      expect(wxFeedErrorMessage('此内容暂时无法播放', 200), contains('重新复制'));
    });
    test('无 feedInfo 如实报错', () {
      expect(
          () => parseWxFeedInfo(
              jsonEncode({'data': {'errMsg': '视频已删除'}})),
          throwsA(isA<StreamSourceException>()
              .having((e) => e.message, 'message', contains('删除'))));
    });
  });

  group('解密代理', () {
    test('Range 起始偏移解析', () {
      expect(parseRangeStart('bytes 100-199/1000'), 100);
      expect(parseRangeStart('bytes 0-99/*'), 0);
      expect(parseRangeStart(null), isNull);
      expect(parseRangeStart('garbage'), isNull);
    });
    test('分段解密与整段解密一致（跨加密区边界）', () {
      const key = 987654321;
      final plain = Uint8List.fromList(
          List.generate(wxChannelsEncLimit + 100, (i) => (i * 7) % 256));
      final encrypted = Uint8List.fromList(plain);
      wxDecryptPrefix(encrypted, key);
      // 模拟代理分两段（第二段跨 128KiB 边界）解密。
      final ks = Isaac64(key).keystream(wxChannelsEncLimit);
      final seg1 = Uint8List.fromList(encrypted.sublist(0, 100000));
      decryptRangeInPlace(seg1, 0, ks);
      final seg2 = Uint8List.fromList(encrypted.sublist(100000));
      decryptRangeInPlace(seg2, 100000, ks);
      expect([...seg1, ...seg2], plain);
    });
    test('代理 URL 识别', () {
      expect(WxDecryptProxy.isProxyUrl('http://127.0.0.1:1234/wx0.mp4'),
          isTrue);
      expect(WxDecryptProxy.isProxyUrl('https://example.com/wx0.mp4'), isFalse);
      expect(WxDecryptProxy.isProxyUrl('http://127.0.0.1:1234/other.mp4'),
          isFalse);
    });
    test('代理端到端：上游加密文件经代理 Range 拉取得到明文', () async {
      const key = 424242;
      final plain = Uint8List.fromList(
          List.generate(wxChannelsEncLimit + 5000, (i) => (i * 13) % 256));
      final encrypted = Uint8List.fromList(plain);
      wxDecryptPrefix(encrypted, key);
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        var start = 0;
        var end = encrypted.length - 1;
        if (range != null) {
          final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range)!;
          start = int.parse(m.group(1)!);
          if (m.group(2)!.isNotEmpty) end = int.parse(m.group(2)!);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${encrypted.length}');
        }
        final slice = encrypted.sublist(start, end + 1);
        req.response.contentLength = slice.length;
        req.response.add(slice);
        await req.response.close();
      });
      try {
        final proxyUrl = await WxDecryptProxy.instance.register(
          upstreamUrl: 'http://127.0.0.1:${upstream.port}/v.mp4',
          decodeKey: key,
        );
        final client = HttpClient();
        // 全量拉取
        var req = await client.getUrl(Uri.parse(proxyUrl));
        var res = await req.close();
        var bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
        expect(bytes, plain);
        // 跨加密区边界的 Range 拉取
        req = await client.getUrl(Uri.parse(proxyUrl));
        req.headers.set(HttpHeaders.rangeHeader,
            'bytes=${wxChannelsEncLimit - 10}-${wxChannelsEncLimit + 99}');
        res = await req.close();
        expect(res.statusCode, HttpStatus.partialContent);
        bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
        expect(bytes,
            plain.sublist(wxChannelsEncLimit - 10, wxChannelsEncLimit + 100));
        client.close(force: true);
      } finally {
        await upstream.close(force: true);
      }
    });
  });
}
