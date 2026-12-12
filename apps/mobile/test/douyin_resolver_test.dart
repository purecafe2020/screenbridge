import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/douyin_resolver.dart';

void main() {
  group('isDouyinShareUrl', () {
    test('matches douyin share forms', () {
      expect(isDouyinShareUrl('https://v.douyin.com/abc123/'), isTrue);
      expect(
          isDouyinShareUrl('https://www.douyin.com/video/7300000000000000000'),
          isTrue);
      expect(
          isDouyinShareUrl(
              'https://www.iesdouyin.com/share/video/7300000000000000000/'),
          isTrue);
    });

    test('does not claim tiktok or others', () {
      expect(isDouyinShareUrl('https://www.tiktok.com/@u/video/1'), isFalse);
      expect(isDouyinShareUrl('https://www.bilibili.com/video/BV1xx'),
          isFalse);
    });
  });

  group('platform support', () {
    test('claims Android and Windows only', () {
      expect(douyinResolverSupported(isAndroid: true, isWindows: false),
          isTrue);
      expect(douyinResolverSupported(isAndroid: false, isWindows: true),
          isTrue);
      expect(douyinResolverSupported(isAndroid: false, isWindows: false),
          isFalse);
    });

    test('webview2 missing code mapping', () {
      expect(isWebView2MissingCode('WEBVIEW2_MISSING'), isTrue);
      expect(isWebView2MissingCode('LOAD_FAILED'), isFalse);
      expect(isWebView2MissingCode(null), isFalse);
    });
  });

  group('extractDouyinVideo', () {
    test('extracts from _ROUTER_DATA with title', () {
      final data = {
        'loaderData': {
          'video_(id)/page': {
            'videoInfoRes': {
              'item_list': [
                {
                  'desc': '测试标题',
                  'video': {
                    'play_addr': {
                      'url_list': [
                        'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=abc&ratio=720p'
                      ]
                    }
                  }
                }
              ]
            }
          }
        }
      };
      final html =
          '<html><script>window._ROUTER_DATA = ${jsonEncode(data)};</script></html>';
      final v = extractDouyinVideo(html);
      expect(v, isNotNull);
      expect(v!.title, '测试标题');
      // 地址原样返回：不做 playwm→play 去水印手术
      expect(v.url, contains('/playwm/'));
    });

    test('prefers highest bit_rate tier', () {
      final data = {
        'item': {
          'desc': 't',
          'video': {
            'play_addr': {
              'url_list': ['https://cdn.example.com/540.mp4']
            },
            'bit_rate': [
              {
                'bit_rate': 800000,
                'play_addr': {
                  'url_list': ['https://cdn.example.com/720.mp4']
                }
              },
              {
                'bit_rate': 2000000,
                'play_addr': {
                  'url_list': ['https://cdn.example.com/1080.mp4']
                }
              },
            ],
          }
        }
      };
      final html = '<script>window._ROUTER_DATA = ${jsonEncode(data)}</script>';
      expect(extractDouyinVideo(html)!.url, 'https://cdn.example.com/1080.mp4');
    });

    test('extracts from URL-encoded RENDER_DATA', () {
      final data = {
        'app': {
          'videoDetail': {
            'desc': '桌面页标题',
            'video': {
              'play_addr': {
                'url_list': ['https://cdn.example.com/d.mp4']
              }
            }
          }
        }
      };
      final encoded = Uri.encodeComponent(jsonEncode(data));
      final html =
          '<script id="RENDER_DATA" type="application/json">$encoded</script>';
      final v = extractDouyinVideo(html);
      expect(v!.url, 'https://cdn.example.com/d.mp4');
      expect(v.title, '桌面页标题');
    });

    test('regex fallback with escaped slashes', () {
      const html =
          r'{"video":{"play_addr":{"url_list":["https:\/\/cdn.example.com\/x.mp4?a=1\u0026b=2"]}}}';
      final v = extractDouyinVideo(html);
      expect(v!.url, 'https://cdn.example.com/x.mp4?a=1&b=2');
    });

    test('returns null on missing or malformed data', () {
      expect(extractDouyinVideo(''), isNull);
      expect(extractDouyinVideo('<html>hello</html>'), isNull);
      expect(
          extractDouyinVideo(
              '<script>window._ROUTER_DATA = {broken json</script>'),
          isNull);
      expect(
          extractDouyinVideo(
              '<script>window._ROUTER_DATA = {"loaderData":{}}</script>'),
          isNull);
    });
  });

  group('classifyDouyinPage', () {
    test('login wall', () {
      expect(classifyDouyinPage('<html>请登录后观看 passport</html>'),
          DouyinPageKind.loginWall);
    });

    test('unavailable', () {
      expect(classifyDouyinPage('<html>视频不存在</html>'),
          DouyinPageKind.unavailable);
      expect(classifyDouyinPage('{"item_list":[]}'),
          DouyinPageKind.unavailable);
    });

    test('unknown otherwise', () {
      expect(classifyDouyinPage(''), DouyinPageKind.unknown);
      expect(classifyDouyinPage('<html>something</html>'),
          DouyinPageKind.unknown);
    });
  });
}
