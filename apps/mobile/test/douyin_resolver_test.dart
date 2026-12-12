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
      // 只有带水印地址时：派生无水印变体排前面待验证，
      // 原始带水印地址保留在候选末尾作回退
      expect(v.candidates.first, contains('/play/'));
      expect(v.candidates.last, contains('/playwm/'));
      expect(v.exposedUrls.single, contains('/playwm/'));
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

    test('captcha and app-download landing', () {
      expect(classifyDouyinPage('<html>请完成滑块验证</html>'),
          DouyinPageKind.captcha);
      expect(
          classifyDouyinPage('<html>captcha</html>',
              finalUrl: 'https://www.douyin.com/verify'),
          DouyinPageKind.captcha);
      expect(classifyDouyinPage('<html>打开抖音App观看完整视频</html>'),
          DouyinPageKind.appDownload);
      // 有 play_addr 时不误判为下载引导页
      expect(
          classifyDouyinPage('<html>打开抖音 play_addr</html>'),
          DouyinPageKind.unknown);
    });

    test('404 redirect counts as unavailable', () {
      expect(
          classifyDouyinPage('<html>x</html>',
              finalUrl:
                  'https://www.douyin.com/jingxuan?previous_page=web_video_404_link'),
          DouyinPageKind.unavailable);
    });
  });

  group('candidate ordering and watermark handling', () {
    test('unwatermarked exposed first, download_addr last', () {
      final ordered = orderDouyinCandidates(
        [
          'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a',
          'https://cdn.example.com/clean.mp4',
        ],
        ['https://cdn.example.com/dl.mp4'],
      );
      expect(ordered, [
        'https://cdn.example.com/clean.mp4',
        'https://aweme.snssdk.com/aweme/v1/play/?video_id=a',
        'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a',
        'https://cdn.example.com/dl.mp4',
      ]);
    });

    test('derive only from watermarked urls', () {
      expect(
          deriveUnwatermarkedDouyinUrl(
              'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a'),
          'https://aweme.snssdk.com/aweme/v1/play/?video_id=a');
      expect(deriveUnwatermarkedDouyinUrl('https://cdn.example.com/a.mp4'),
          isNull);
    });

    test('derived candidate used only when reachable', () async {
      final video = DouyinVideo(
        candidates: orderDouyinCandidates(
            ['https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a'],
            const []),
        exposedUrls: {'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a'},
      );
      expect(await selectDouyinCandidate(video, (_) async => true),
          contains('/play/'));
      // 不可达回退原始带水印地址，播放不中断
      expect(await selectDouyinCandidate(video, (_) async => false),
          contains('/playwm/'));
    });

    test('fallback is exposed original when derived chosen', () {
      final video = DouyinVideo(
        candidates: orderDouyinCandidates(
            ['https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a'],
            const []),
        exposedUrls: {'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a'},
      );
      // 首选派生无水印变体时，备选是页面暴露的带水印原地址
      expect(
          douyinFallbackCandidate(
              video, 'https://aweme.snssdk.com/aweme/v1/play/?video_id=a'),
          contains('/playwm/'));
      // 首选已是唯一暴露地址时无备选
      expect(
          douyinFallbackCandidate(
              video, 'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=a'),
          isEmpty);
    });

    test('exposed unwatermarked skips reachability check', () async {
      var checked = false;
      const video = DouyinVideo(
        candidates: ['https://cdn.example.com/clean.mp4'],
        exposedUrls: {'https://cdn.example.com/clean.mp4'},
      );
      final chosen = await selectDouyinCandidate(video, (_) async {
        checked = true;
        return false;
      });
      expect(chosen, 'https://cdn.example.com/clean.mp4');
      expect(checked, isFalse);
    });
  });

  group('broader extraction shapes', () {
    test('aweme_detail wrapper with play_addr_h264 and download_addr', () {
      final data = {
        'aweme_detail': {
          'desc': '包装标题',
          'video': {
            'play_addr_h264': {
              'url_list': ['https://cdn.example.com/h264.mp4']
            },
            'download_addr': {
              'url_list': [
                'https://aweme.snssdk.com/aweme/v1/playwm/?video_id=b'
              ]
            },
          },
        },
      };
      final v = extractDouyinVideoFromPage(DouyinPageData(
        globals: {'_ROUTER_DATA': jsonEncode(data)},
      ));
      expect(v!.url, 'https://cdn.example.com/h264.mp4');
      expect(v.title, '包装标题');
      expect(v.candidates.last, contains('/playwm/'));
    });

    test('og:video meta and video tag fallbacks', () {
      expect(
          extractDouyinVideo(
                  '<meta property="og:video" content="https://cdn.example.com/og.mp4">')!
              .url,
          'https://cdn.example.com/og.mp4');
      expect(
          extractDouyinVideo(
                  '<video src="https://cdn.example.com/tag.mp4"></video>')!
              .url,
          'https://cdn.example.com/tag.mp4');
      expect(extractDouyinVideo('<video src="blob:https://x/1"></video>'),
          isNull);
    });

    test('videoSrc and CDN resources from page data', () {
      expect(
          extractDouyinVideoFromPage(const DouyinPageData(
            videoSrc: 'https://v3-dy.douyinvod.com/abc/video.mp4',
          ))!
              .url,
          contains('douyinvod.com'));
      final fromRes = extractDouyinVideoFromPage(const DouyinPageData(
        resources: [
          'https://p3.douyinpic.com/cover.jpg',
          'https://v95.douyinvod.com/xyz/?mime_type=video_mp4',
        ],
      ));
      expect(fromRes!.url, contains('douyinvod.com'));
      expect(
          pickDouyinResourceUrl(['https://p3.douyinpic.com/a.jpg']), isNull);
    });

    test('regex fallback reaches download_addr last', () {
      const html =
          r'{"video":{"download_addr":{"url_list":["https://cdn.example.com/dl.mp4"]}}}';
      expect(extractDouyinVideo(html)!.url, 'https://cdn.example.com/dl.mp4');
    });

    test('slim shell page yields null (retry, not fake success)', () {
      const html =
          '<script>window._ROUTER_DATA = {"loaderData":{"video_(id)/page":{"videoInfoRes":null}}}</script>';
      expect(extractDouyinVideo(html), isNull);
    });
  });

  group('attempt plan and diagnostics', () {
    test('video id extraction', () {
      expect(
          douyinVideoIdFromUrl('https://www.douyin.com/video/7300000000000000000'),
          '7300000000000000000');
      expect(
          douyinVideoIdFromUrl(
              'https://www.iesdouyin.com/share/video/7300000000000000000/?x=1'),
          '7300000000000000000');
      expect(douyinVideoIdFromUrl('https://v.douyin.com/abc/'), isNull);
    });

    test('plan: mobile, then desktop, then iesdouyin share', () {
      final plan = douyinAttemptPlan(
          'https://v.douyin.com/abc/', '7300000000000000000');
      expect(plan.length, 3);
      expect(plan[0].userAgent, DouyinResolver.mobileUa);
      expect(plan[1].url,
          'https://www.douyin.com/video/7300000000000000000');
      expect(plan[1].userAgent, DouyinResolver.desktopUa);
      expect(plan[2].url,
          'https://www.iesdouyin.com/share/video/7300000000000000000/');
      expect(douyinAttemptPlan('https://v.douyin.com/abc/', null).length, 1);
    });

    test('diagnostics format is compact and screenshot-ready', () {
      final d = DouyinDiagnostics.fromPage(const DouyinPageData(
        html: '<script>window._ROUTER_DATA={"videoInfoRes":null}</script>',
        finalUrl: 'https://www.iesdouyin.com/share/video/7300/?a=b',
        title: '抖音',
      ));
      final text = d.format();
      expect(text, contains('url=www.iesdouyin.com/share/video/7300/'));
      expect(text, contains('ROUTER✓'));
      expect(text, contains('play_addr✗'));
      expect(text, contains('slim✓'));
      expect(text, contains('html='));
    });

    test('page data map parsing tolerates junk', () {
      final page = DouyinPageData.fromMap({
        'html': '<html></html>',
        'finalUrl': 'https://www.douyin.com/video/1',
        'globals': {'_ROUTER_DATA': '{}', 'bad': 42},
        'resources': ['https://v.douyinvod.com/x', 7],
      });
      expect(page.globals.keys, ['_ROUTER_DATA']);
      expect(page.resources.length, 1);
      expect(DouyinPageData.fromMap(null).html, '');
    });
  });
}
